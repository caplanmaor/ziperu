# frozen_string_literal: true

module Ziperu # rubocop:disable Style/Documentation -- documented in ziperu.rb
  # A file in an archive, as `Ziperu.each_entry` yields it: its `name`,
  # `size` in bytes, `mtime`, and its data, which is read from the archive
  # as it is asked for and only while the block runs.
  #
  #   entry.read            # all of it, a binary String
  #   entry.read(4096)      # up to that much, nil at the end
  #   entry.each_chunk { |bytes| digest << bytes }
  #
  # Not in rubyzip.
  class ReadableEntry
    # The name as the archive has it, as UTF-8 where it is valid UTF-8 and
    # as bytes where it is not. It was checked to stay inside any
    # directory it might be joined to, but it is still a stranger's: do
    # not make a path of it without need.
    attr_reader :name

    # The bytes the entry declares; reading stops there.
    attr_reader :size

    attr_reader :mtime

    CHUNK = 1 << 16 # :nodoc:

    def initialize(name, size, mtime, &open) # :nodoc:
      # Text where it can be: a zip keeps its names as bytes.
      text = name.dup.force_encoding(::Encoding::UTF_8)
      @name = text.valid_encoding? ? text : name
      @size = size
      @mtime = mtime
      @open = open
      @io = nil
      @closed = false
    end

    # As IO#read: with no `length`, the rest of the data (an empty String
    # at the end); with one, up to that many bytes, or nil at the end.
    def read(length = nil)
      raise IOError, "entry '#{@name}' can no longer be read: its block has ended" if @closed

      @io ||= @open.call
      data = @io.read(length)
      length.nil? ? (data || +'').b : data
    end

    # Yields the rest of the data in pieces of at most `size` bytes.
    def each_chunk(size = CHUNK)
      return enum_for(:each_chunk, size) unless block_given?

      while (chunk = read(size))
        yield chunk
      end
      self
    end

    def close # :nodoc:
      @closed = true
      @io.close if @io.respond_to?(:close)
      @io = nil
    end

    def inspect
      "#<#{self.class.name} #{@name.inspect} size=#{@size}>"
    end
  end

  # Yields each file in the archive at `path_or_io`, a zip or a tar
  # archive (plain, or compressed with gzip, zstd, xz or bzip2), without
  # extracting anything: for an upload whose contents are read, not kept.
  #
  #   result = Ziperu.each_entry(upload, allow: %w[.csv]) do |entry|
  #     import(entry.name, entry.read)
  #   end
  #   result.complete?   # false if anything was passed over
  #
  # It is the reading twin of `Ziperu.extract`, and trusts the archive as
  # little. Only regular files are yielded, as a Ziperu::ReadableEntry.
  # Directories are passed by; links, devices, entries that need a
  # password not given, and entries whose name would leave a directory it
  # was joined to are passed over, and listed in the result. The limits
  # of `Ziperu::Limits::UPLOAD` apply unless others are given as keywords
  # or set as `Ziperu.*` globals, and no entry gives more data than it
  # declares.
  #
  # - `allow:`, `max_depth:`, `max_name_length:`, `nested_archives:`: what
  #   the caller will take, as for `Ziperu.extract`.
  # - `unsafe: :raise` refuses the archive with
  #   `Ziperu::UnsafeArchiveError` for anything unsafe in it: before the
  #   first entry is yielded for a zip, and for a tar archive that can be
  #   read twice (a path, an IO that seeks); a tar archive from a pipe is
  #   refused at the entry.
  # - `password:` reads the encrypted entries of a zip.
  # - `timeout:` raises `Ziperu::TimeoutError` after that many seconds,
  #   the block's own time included.
  #
  # A zip has to be sought in, so one from a pipe is read into memory
  # first (`max_archive_size:` bounds that); a tar archive is read as it
  # comes. Returns a Ziperu::ExtractionResult. Not in rubyzip.
  def self.each_entry(path_or_io, unsafe: :skip, password: nil, timeout: nil, **options, &block)
    raise ArgumentError, 'each_entry is given a block' unless block

    strict = ::Ziperu::File::ExtractionPlan.strict?(unsafe)
    rules = Rules.take!(options)
    limits = Limits.for_untrusted(options)
    within(timeout) do
      input, head = Tar::Sniffed.of(path_or_io)
      if Tar.head?(head)
        raise ArgumentError, 'password: is for a zip; a tar archive has none' if password

        EntryWalk.tar(input, limits, rules, strict, &block)
      else
        EntryWalk.zip(input, limits, rules, strict, password, &block)
      end
    end
  end

  # Runs the block, for no longer than `seconds` (nil for any time).
  def self.within(seconds, &block) # :nodoc:
    return yield if seconds.nil?
    raise ArgumentError, "timeout: takes a number of seconds above zero, not #{seconds.inspect}" \
      unless seconds.kind_of?(::Numeric) && seconds.positive?

    require 'timeout'
    ::Timeout.timeout(seconds, TimeoutError, seconds, &block)
  end

  # `Ziperu.each_entry`, for each kind of archive.
  module EntryWalk # :nodoc:
    extend LinkSafety

    # A directory that is not there, to resolve names against.
    def self.nowhere
      Audit.new(:zip).nowhere
    end

    def self.zip(input, limits, rules, strict, password, &block)
      result = ExtractionResult.new(:zip, strict: strict)
      decrypter = password && TraditionalDecrypter.new(password)
      ::Ziperu.__send__(:open_zip, input, limits) do |zip|
        plan = zip.plan_for(nowhere, rules: rules)
        result.count(plan.size)
        passed_over = plan.filter_map { |item| zip_finding(item, decrypter) }
        unsafe = passed_over.select(&:unsafe?)
        result.refuse(unsafe) if strict && !unsafe.empty?
        left_out = passed_over.to_h { |finding| [finding.name, finding] }
        plan.each do |item|
          finding = left_out[item.entry.name]
          next result.skipped << finding if finding
          next unless item.kind == :file

          entry = item.entry
          readable = ReadableEntry.new(entry.name, entry.size, entry.time) do
            entry.get_input_stream(decrypter: decrypter)
          end
          yield_entry(readable, &block)
        end
      end
      result
    end

    def self.zip_finding(item, decrypter)
      entry = item.entry
      reason = ::Ziperu::File::ExtractionPlan::UNSAFE_STATUSES[item.status]
      # Where under a directory that is not there says nothing.
      return Finding.new(entry.name, reason, reason == :outside ? nil : item.reason || item.link) if reason
      return Finding.new(entry.name, :symlink, nil) if item.kind == :symlink
      return Finding.new(entry.name, :encrypted, nil) if item.kind == :file && entry.encrypted? && decrypter.nil?

      nil
    end

    def self.yield_entry(readable)
      yield readable
    ensure
      readable.close
    end

    def self.tar(input, limits, rules, strict, &block)
      result = ExtractionResult.new(:tar, strict: strict)
      io = !IOExtras.path_like?(input)
      if strict && (!io || (!input.kind_of?(Tar::Sniffed::Replay) && IOExtras.seekable?(input)))
        # Read through once without yielding, so that the archive is
        # refused before the block has seen any of it.
        start = input.tell if io
        trial = ExtractionResult.new(:tar)
        begin
          tar_walk(input, limits, rules, trial) { nil }
        ensure
          input.seek(start) if io
        end
        result.refuse(trial.unsafe) unless trial.safe?
      end
      tar_walk(input, limits, rules, result, &block)
      result
    end

    def self.tar_walk(input, limits, rules, result, &block)
      dest = nowhere
      Tar::Reader.open(input, **limits) do |reader|
        reader.each do |entry|
          result.count
          reason, detail = tar_refusal(entry, rules, dest)
          next result.skip(entry.name, reason, detail) if reason
          next unless entry.file? || entry.type == :other

          yield_entry(ReadableEntry.new(entry.name, entry.size, entry.mtime) { entry }, &block)
        end
      end
    end

    # Why a tar entry is passed over, as `[reason, detail]`, or nil.
    def self.tar_refusal(entry, rules, dest)
      name = entry.name
      return [:invalid_name, nil] unless IOExtras.native_text?(name)

      broken = rules&.violation(name, entry.directory?)
      return broken if broken

      parts = name.split('/').reject { |part| part.empty? || part == '.' }
      path = ::File.absolute_path(IOExtras.join_below(dest, parts.join('/')))
      inside = path.start_with?(dest + ::File::SEPARATOR) || parts.empty?
      return [:outside, nil] unless inside && !IOExtras.windows_stream_name?(name)

      case entry.type
      when :file, :other, :directory then nil
      when :symlink then [:symlink, entry.link_target]
      when :hardlink then [:hardlink, entry.link_target]
      else [:device, Tar::Extraction::SKIPPED_TYPES.fetch(entry.type)]
      end
    end
  end
end
