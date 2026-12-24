# frozen_string_literal: true

module Ziperu # rubocop:disable Style/Documentation -- documented in ziperu.rb
  module Tar # rubocop:disable Style/Documentation -- documented in tar.rb
    # Extracts every entry of the tar archive at `path_or_io` (a path, or
    # an IO with `read`, which may be a pipe) into `destination_directory`:
    #
    #   Ziperu::Tar.extract_all(upload, 'out', **Ziperu::Limits::UPLOAD)
    #   Ziperu::Tar.extract_all('release.tar.gz', 'src', strip_components: 1)
    #
    # The rules are the ones a zip is extracted by. An entry whose name
    # resolves outside the destination is skipped with a warning, and
    # nothing is written through a link already on disk. Times and
    # permission bits are restored (never setuid or setgid); owners are
    # not.
    #
    # - `symlinks:` is `:skip` (the default, with a warning per link) or
    #   `:create`, which creates the links whose target stays inside the
    #   destination.
    # - A hard link is created when its target is a file this extraction
    #   wrote; any other is skipped with a warning.
    # - Devices and fifos are skipped with a warning.
    # - `on_exists:` is `:raise` (the default), `:overwrite` or `:skip`
    #   for a path taken before the extraction began. Within one archive
    #   the last entry of a name wins, as `tar` has it.
    # - `exclude:` lists globs or Regexps of entry names to leave out.
    # - `strip_components: n` drops the first `n` directories of every
    #   name (`tar --strip-components`); entries with no more than that
    #   are left out.
    # - `sanitize: :windows` rewrites names Windows refuses.
    # - `progress:` is called with `(entry, done, nil)` after each entry;
    #   a tar archive does not say how many it holds.
    #
    # - `allow:`, `max_depth:`, `max_name_length:` and `nested_archives:`
    #   say what the caller will take, as for `Ziperu.extract`.
    # - `unsafe:` says what to do about an entry that cannot be extracted
    #   safely: `:skip` (the default) leaves it out with a warning;
    #   `:raise` refuses the archive with `Ziperu::UnsafeArchiveError`.
    #   An archive at a path, or in an IO that can seek, is read through
    #   once first, so that it is refused before anything is written; one
    #   from a pipe is refused at the entry, with what came before it
    #   extracted.
    #
    # The other keywords are the limit settings, as for `foreach`.
    # Links are created last, after every file. Returns a
    # Ziperu::ExtractionResult, which lists what was left out.
    # Not in rubyzip.
    def self.extract_all(path_or_io, destination_directory = '.', symlinks: :skip, on_exists: nil, exclude: nil,
                         sanitize: nil, strip_components: 0, progress: nil, unsafe: :skip, **limits)
      strict = ::Ziperu::File::ExtractionPlan.strict?(unsafe)
      how = { symlinks: symlinks, on_exists: on_exists, exclude: exclude, sanitize: sanitize,
              strip_components: strip_components, rules: Rules.take!(limits) }
      result = ExtractionResult.new(:tar, strict: strict)
      if strict
        found = rehearse(path_or_io, destination_directory, how, limits)
        result.refuse(found) unless found.nil? || found.empty?
      end
      Reader.open(path_or_io, **limits) do |reader|
        Extraction.new(reader, destination_directory, progress: progress, result: result, **how).run
      end
      result
    end

    # The unsafe findings an extraction of `path_or_io` would make, from
    # reading it through without writing anything; nil when it cannot be
    # read twice (a pipe).
    def self.rehearse(path_or_io, destination_directory, how, limits) # :nodoc:
      io = !path_or_io.kind_of?(::Pathname) && path_or_io.respond_to?(:read)
      return nil if io && !IOExtras.seekable?(path_or_io)

      start = path_or_io.tell if io
      trial = ExtractionResult.new(:tar)
      begin
        Reader.open(path_or_io, **limits) do |reader|
          Extraction.new(reader, destination_directory, progress: nil, result: trial, dry: true, **how).run
        end
      ensure
        path_or_io.seek(start) if io
      end
      trial.unsafe
    end

    # What is in the tar archive `input`, for `Ziperu.audit`.
    def self.audit_into(audit, input, limits, rules = nil) # :nodoc:
      count = proc { |entry, _, _| audit.count(1, entry.file? ? entry.size : 0) }
      Reader.open(input, **limits) do |reader|
        Extraction.new(reader, audit.nowhere, symlinks: :create, on_exists: :overwrite, exclude: nil,
                                              sanitize: nil, strip_components: 0, progress: count,
                                              result: audit, dry: true, rules: rules).run
      end
    end

    # The first bytes of gzip, zstd and xz data.
    COMPRESSED_MAGIC = ["\x1f\x8b".b, "\x28\xb5\x2f\xfd".b, "\xfd7zXZ\x00".b].freeze # :nodoc:
    BZIP2_MAGIC = /\ABZh[1-9](?:1AY&SY|\x17\x72\x45\x38\x50\x90)/n # :nodoc:

    # Whether `head`, the first 512 bytes of some input, begins a tar
    # archive: compressed data (which a zip never starts with), a tar
    # header whose checksum holds, or the zeros an empty archive is.
    def self.head?(head) # :nodoc:
      return true if COMPRESSED_MAGIC.any? { |magic| head.start_with?(magic) } || head.match?(BZIP2_MAGIC)
      return false unless head.bytesize == 512
      return true if head.count("\0") == 512

      stored = head[148, 8][/[0-7]+/]&.to_i(8) or return false
      bytes = head.bytes
      bytes[148, 8] = [32] * 8
      stored == bytes.sum || stored == bytes.sum { |byte| byte > 127 ? byte - 256 : byte }
    end

    # One run of `Tar.extract_all`.
    class Extraction # :nodoc:
      include LinkSafety

      SKIPPED_TYPES = {
        character_device: 'a character device',
        block_device:     'a block device',
        fifo:             'a fifo'
      }.freeze

      # `result` takes what is left out. With `dry`, nothing is written
      # and nothing is said: the run only finds out what would be.
      def initialize(reader, destination_directory, symlinks:, on_exists:, exclude:, sanitize:, strip_components:,
                     progress:, result:, dry: false, rules: nil)
        raise ArgumentError, "symlinks: takes :skip or :create, not #{symlinks.inspect}" \
          unless %i[skip create].include?(symlinks)
        raise ArgumentError, "sanitize: takes :windows, not #{sanitize.inspect}" \
          unless [nil, false, :windows].include?(sanitize)
        raise ArgumentError, "strip_components: takes a count, not #{strip_components.inspect}" \
          unless strip_components.kind_of?(::Integer) && strip_components >= 0

        @reader = reader
        @native = reader.native
        @dest = ::File.absolute_path(destination_directory || '.')
        @policy = on_exists || (reader.settings.on_exists_proc ? :overwrite : :raise)
        @code = ::Ziperu::Entry.on_exists_code(@policy)
        @symlinks = symlinks
        @exclude = exclude
        @sanitize = sanitize
        @strip = strip_components
        @progress = progress
        @result = result
        @dry = dry
        @rules = rules
        # The files this run wrote, by path: one of them may be replaced
        # by a later entry of the same name, or be a hard link's target.
        @written = {}
        # The links to create once the files are in, by path, so that a
        # later entry of the same name takes a link's place.
        @links = {}
        # The paths of entries the run was told to leave out (`exclude:`,
        # or a file kept by `on_exists: :skip`): a hard link to one of
        # them has no target, which is not the archive's doing.
        @passed_over = {}
        # In a rehearsal, the symlinks the run would have made, by path.
        @made_links = {}
      end

      def run
        return rehearse if @dry

        @native.extract_begin(@dest, @code)
        done = 0
        finished = false
        begin
          @reader.each do |entry|
            @result.count unless extract(entry) == :excluded
            done += 1
            @progress&.call(entry, done, nil)
          end
          create_links
          finished = true
        ensure
          # The directories get their times and modes whatever happened,
          # as far as that goes; a failure here matters only when nothing
          # failed before it.
          begin
            @native.extract_finish
          rescue StandardError
            raise if finished
          end
        end
      end

      private

      # The run without the writing.
      def rehearse
        done = 0
        @reader.each do |entry|
          extract(entry)
          done += 1
          @progress&.call(entry, done, nil)
        end
        create_links
      end

      # Says that `entry` is left out, and why, and puts it on record.
      def left_out(entry, reason, message, detail = nil)
        warn "WARNING: #{message}" unless @dry
        @result.skip(entry.name, reason, detail)
      end

      def extract(entry)
        unless IOExtras.native_text?(entry.name)
          left_out(entry, :invalid_name, "skipped '#{entry.name.inspect[1..-2]}': its name is not valid UTF-8.")
          return
        end
        if @exclude && ::Ziperu::File::ExtractionPlan.excluded?(@exclude, entry.name)
          name = target_for(entry.name)
          @passed_over[key_of(path_of(name))] = true if name
          return :excluded
        end

        if @rules && (broken = @rules.violation(entry.name, entry.directory?))
          left_out(entry, broken[0], Rules.message(entry.name, broken[0]), broken[1])
          return
        end

        name = target_for(entry.name) or return
        case entry.type
        when :file, :other then place(entry, name, false)
        when :directory then place(entry, name, true)
        when :hardlink then defer(entry, name)
        when :symlink
          if @symlinks == :create
            defer(entry, name)
          else
            left_out(entry, :symlink, "skipped symlink '#{entry.name}' during extract_all.")
          end
        else
          kind = SKIPPED_TYPES.fetch(entry.type)
          left_out(entry, :device, "skipped '#{entry.name}': #{kind} is not extracted.", kind)
        end
      end

      # The path under the destination a name in the archive goes to, or
      # nil when nothing is left of it: the archive's own root (`./`), or
      # a name `strip_components:` uses up.
      def target_for(name)
        parts = name.split('/').reject { |part| part.empty? || part == '.' }
        return nil if parts.size <= @strip

        name = parts.drop(@strip).join('/')
        @sanitize == :windows ? ::Ziperu::File.sanitize_windows_name(name) : name
      end

      def path_of(name)
        ::File.absolute_path(IOExtras.join_below(@dest, name))
      end

      # What a path is known by: Windows takes names in any case.
      def key_of(path)
        ::Ziperu::RUNNING_ON_WINDOWS ? path.downcase : path
      end

      def inside?(path)
        path.start_with?(@dest + ::File::SEPARATOR) || @dest == ::File::SEPARATOR
      end

      def place(entry, name, directory)
        key = key_of(path_of(name))
        mtime = entry.mtime
        mode = entry.mode & ::Ziperu::Entry::SAFE_PERMISSION_BITS
        outcome = if @dry
                    placed(name, directory, key)
                  else
                    @native.extract_entry([name, mtime.to_i, mtime.nsec, mode, directory, @written.key?(key)])
                  end
        case outcome
        when ::Array
          warn_left_out(entry, *outcome)
        when ::Integer
          @written[key] = true
          @links.delete(key)
          @passed_over.delete(key)
        else
          # A directory stands there now, or `on_exists: :skip` kept
          # what was at the path.
          if directory
            @links.delete(key)
            @written.delete(key)
          else
            @passed_over[key] = true
          end
        end
      end

      # What the native extractor would answer for the entry, as far as
      # the name alone says: where it would refuse, 0 for a file it would
      # write, nil for a directory or for a file `on_exists: :skip` keeps.
      def placed(name, directory, key)
        path = path_of(name)
        return [:unsafe, path] unless inside?(path) && !IOExtras.windows_stream_name?(name)

        link = link_on_the_way(@dest, path)
        return [:link, link] if link
        return nil if directory || kept?(path, key)

        0
      end

      def warn_left_out(entry, kind, path)
        if kind == :unsafe
          left_out(entry, :outside, "skipped extracting '#{entry.name}' to '#{path}' as unsafe.", path)
        else
          left_out(entry, :through_link, "skipped extracting '#{entry.name}' through the link '#{path}'.", path)
        end
      end

      def defer(entry, name)
        path = path_of(name)
        key = key_of(path)
        @links.delete(key)
        @links[key] = [entry, path]
      end

      # Hard links first, so that none is made through a symlink of this
      # archive's.
      def create_links
        hard, soft = @links.partition { |_, (entry, _)| entry.hardlink? }
        hard.each { |key, (entry, path)| create_hardlink(entry, path, key) }
        soft.each { |key, (entry, path)| create_symlink(entry, path, key) }
      end

      def create_symlink(entry, path, key)
        return if kept?(path, key)
        return unless link_site?(entry, path)

        target = entry.link_target
        if (why = symlink_refusal(target, path, @dest))
          left_out(entry, :symlink_refused, "skipped symlink '#{entry.name}' to '#{target}' as #{why}.", why)
          return
        end
        if @dry
          @made_links[key] = path
          return
        end
        return unless clear_way(path, key)

        ::File.symlink(target, path)
      rescue NotImplementedError, Errno::EACCES, Errno::EPERM => e
        left_out(entry, :link_failed, "could not create symlink '#{path}': #{e.message}", e.message)
      end

      def create_hardlink(entry, path, key)
        return if kept?(path, key)

        target_name = target_for(entry.link_target)
        target = target_name && path_of(target_name)
        if target && !@written.key?(key_of(target)) && @passed_over.key?(key_of(target))
          left_out(entry, :target_left_out,
                   "skipped hard link '#{entry.name}' to '#{entry.link_target}': " \
                   'its target was left out of this extraction.', entry.link_target)
          return
        end
        unless target && @written.key?(key_of(target)) && real_file?(target)
          left_out(entry, :hardlink_refused,
                   "skipped hard link '#{entry.name}' to '#{entry.link_target}': " \
                   'its target is not a file this extraction wrote.', entry.link_target)
          return
        end
        return if key_of(target) == key
        return unless link_site?(entry, path)

        unless @dry
          return unless clear_way(path, key)

          ::File.link(target, path)
        end
        @written[key] = true
      rescue NotImplementedError, Errno::EACCES, Errno::EPERM, Errno::EXDEV, Errno::EMLINK => e
        left_out(entry, :link_failed, "could not create hard link '#{path}': #{e.message}", e.message)
      end

      # Whether `on_exists: :skip` leaves what is at `path` alone: there
      # is then nothing to say about the link that would have gone there.
      def kept?(path, key)
        @policy == :skip && !@written.key?(key) && inside?(path) &&
          (::File.symlink?(path) || ::File.exist?(path))
      end

      def real_file?(path)
        # In a rehearsal the file is not there: that the run would have
        # written it is what there is to go by.
        return true if @dry

        !link_on_the_way(@dest, path) && ::File.lstat(path).file?
      rescue SystemCallError
        false
      end

      # Whether a link may stand at `path`: inside the destination, with
      # no link on disk on the way there.
      def link_site?(entry, path)
        unless inside?(path) && !IOExtras.windows_stream_name?(path.delete_prefix(@dest))
          warn_left_out(entry, :unsafe, path)
          return false
        end
        if (link = link_on_the_way(@dest, path, leaf: false) || made_link_above(path))
          warn_left_out(entry, :link, link)
          return false
        end
        true
      end

      # In a rehearsal: the symlink the run would have made by now that
      # is a directory above `path`, which the real run finds on disk.
      def made_link_above(path)
        return nil if @made_links.empty? || !path.valid_encoding?

        key = key_of(path)
        at = key.length
        while (at = key.rindex('/', at - 1)) && at > @dest.length
          link = @made_links[key[0, at]] and return link
        end
        nil
      end

      # Makes the directories down to `path` and removes what stands
      # there, if the policy allows; false when the link is to be left out.
      def clear_way(path, key)
        ::FileUtils.mkdir_p(::File.dirname(path))
        return true unless ::File.symlink?(path) || ::File.exist?(path)

        unless @written.key?(key)
          return false if @policy == :skip
          raise DestinationExistsError, path if @policy == :raise
        end
        raise DestinationExistsError, path if ::File.directory?(path) && !::File.symlink?(path)

        ::File.unlink(path)
        @written.delete(key)
        true
      end
    end
  end

  # Extracts the archive at `path_or_io` into `destination_directory`,
  # whichever kind it is: a zip, or a tar archive (plain, or compressed
  # with gzip, zstd, xz or bzip2). Which is told from its first bytes.
  #
  #   result = Ziperu.extract(upload, 'out')
  #   result.complete?                              # nothing was left out
  #   Ziperu.extract(upload, 'out', unsafe: :raise) # or refuse it whole
  #
  # What it is given is taken to be untrusted, so the limits of
  # `Ziperu::Limits::UPLOAD` apply unless others are given as keywords or
  # set as `Ziperu.*` globals: an archive over them raises
  # `Ziperu::LimitError`. `**Ziperu::Limits::NONE` as keywords turns them
  # off (a global left at nil is a limit not set, and does not).
  #
  # The keywords are those of `Ziperu::File.extract_all` for a zip and of
  # `Ziperu::Tar.extract_all` for a tar archive. `symlinks:`, `on_exists:`,
  # `exclude:`, `sanitize:`, `progress:`, `unsafe:` and the limits are
  # common to both; one that the archive's kind does not take is an
  # ArgumentError. Returns a Ziperu::ExtractionResult.
  #
  # What the caller will take can be narrowed further, for either kind.
  # An entry these turn away is left out and counts as unsafe, so
  # `unsafe: :raise` refuses an archive that has one:
  #
  # - `allow:` lists the files wanted: extensions (`".csv"`, in any
  #   case), globs over the whole name, or Regexps. Anything else is
  #   `:not_allowed`.
  # - `max_depth: n`: no entry more than `n` names deep (`a/b/c.txt` is
  #   three). `max_name_length: n`: no name of more than `n` bytes.
  # - `nested_archives: false`: no entry that is an archive itself, going
  #   by its name (`.zip`, `.tar.gz`, `.7z` and the like).
  #
  # `timeout: seconds` raises `Ziperu::TimeoutError` when the extraction
  # takes longer; what was extracted by then stays.
  #
  # A zip has to be sought in, so one that comes from a pipe or socket is
  # read into memory first (`max_archive_size:` bounds that); a tar
  # archive never is.
  # Not in rubyzip.
  def self.extract(path_or_io, destination_directory = '.', timeout: nil, **options)
    options = Limits.for_untrusted(options)
    within(timeout) { extract_sniffed(path_or_io, destination_directory, options) }
  end

  def self.extract_sniffed(path_or_io, destination_directory, options) # :nodoc:
    input, head = Tar::Sniffed.of(path_or_io)
    return Tar.extract_all(input, destination_directory, **options) if Tar.head?(head)

    how, open_options = options.partition { |name, _| ::Ziperu::File::EXTRACT_ALL_OPTIONS.include?(name) }.map(&:to_h)
    # An IO that can seek is put back where it was when the archive is
    # refused, as a tar's is: the caller may want to keep the upload.
    start = input.tell if !IOExtras.path_like?(input) && !input.kind_of?(Tar::Sniffed::Replay)
    result = nil
    begin
      open_zip(input, open_options) do |zip|
        zip.extract_all(destination_directory, **how)
      ensure
        result = zip.last_extraction
      end
    rescue UnsafeArchiveError
      input.seek(start) if start
      raise
    end
    result
  end
  private_class_method :extract_sniffed

  # Looks through the archive at `path_or_io`, a zip or a tar archive,
  # and says what is in it that an extraction would refuse, without
  # writing anything:
  #
  #   audit = Ziperu.audit(upload)
  #   audit.safe?                     # false for an archive to turn away
  #   audit.unsafe.each { |finding| logger.warn(finding.to_s) }
  #
  # It finds names that leave the destination, symlinks that point
  # outside it, hard links to what the archive did not bring, devices,
  # and an archive over the limits (those of `Ziperu::Limits::UPLOAD`
  # unless others are given as keywords or set as `Ziperu.*` globals),
  # which is a finding here where an extraction raises. It also notes
  # entries that collide and entries that need a password.
  #
  # It answers for the archive and not for one extraction of it, so it
  # is the stricter of the two: a symlink that points outside is a
  # finding, though an extraction only makes links with
  # `symlinks: :create`, and so is a name that climbs out with `..`,
  # whatever the destination is called. The keywords are the limits, the
  # rules for what is wanted (`allow:`, `max_depth:`, `max_name_length:`,
  # `nested_archives:`, as for `Ziperu.extract`), and `timeout:`.
  #
  # The answer is for this machine: a name with a colon or a backslash
  # is unsafe on Windows and a plain name elsewhere. A tar archive is
  # read to its end, decompressing as it goes. An IO that can seek is
  # left where it was; one that cannot (a pipe) is used up.
  # Returns a Ziperu::Audit. Not in rubyzip.
  def self.audit(path_or_io, timeout: nil, **limits)
    rules = Rules.take!(limits)
    unknown = limits.keys - Limits::NONE.keys
    unless unknown.empty?
      raise ArgumentError, "audit takes the limits and the rules only, not #{unknown.map(&:inspect).join(', ')}"
    end

    limits = Limits.for_untrusted(limits)
    within(timeout) { audit_sniffed(path_or_io, limits, rules) }
  end

  def self.audit_sniffed(path_or_io, limits, rules) # :nodoc:
    input, head = Tar::Sniffed.of(path_or_io)
    seekable = !input.kind_of?(Tar::Sniffed::Replay) && !IOExtras.path_like?(input)
    start = input.tell if seekable
    tar = Tar.head?(head)
    audit = Audit.new(tar ? :tar : :zip)
    begin
      if tar
        Tar.audit_into(audit, input, limits, rules)
      else
        open_zip(input, limits) { |zip| audit.take_zip(zip, rules) }
      end
    rescue LimitError => e
      audit.skip(nil, :limit, e.message)
    ensure
      input.seek(start) if seekable
    end
    audit
  end
  private_class_method :audit_sniffed

  # Opens the zip at `input` (a path, an IO, or the replay of a pipe,
  # which is read into memory first) for reading, and yields it.
  def self.open_zip(input, open_options, &block) # :nodoc:
    # Read only, whatever the options say: nothing here writes to it.
    return ::Ziperu::File.open(input, **open_options, write: false, &block) if IOExtras.path_like?(input)

    # An IO that seeks but cannot say how long it is (standard input
    # redirected from a file) is read into memory as a pipe is.
    sized = input.kind_of?(Tar::Sniffed::Replay) || input.respond_to?(:size)
    input = Tar::Sniffed::Replay.new(''.b, input) unless sized
    input = input.whole(Settings.take!(open_options.dup).max_archive_size) if input.kind_of?(Tar::Sniffed::Replay)
    ::Ziperu::File.open_buffer(input, **open_options, write: false, &block)
  end
  private_class_method :open_zip

  module Tar
    # The first block of an input, and the input to read it all from
    # afterwards.
    module Sniffed # :nodoc:
      HEAD = 512

      # `[input, head]`: for a path or an IO that can seek, the input as
      # it was; for one that cannot, a reader that gives the head again
      # before the rest.
      def self.of(path_or_io)
        if path_or_io.kind_of?(::Pathname) || !path_or_io.respond_to?(:read)
          [path_or_io, ::File.binread(::File.path(path_or_io), HEAD) || ''.b]
        elsif IOExtras.seekable?(path_or_io)
          start = path_or_io.tell
          head = path_or_io.read(HEAD) || ''.b
          path_or_io.seek(start)
          [path_or_io, head.b]
        else
          head = read_head(path_or_io)
          [Replay.new(head, path_or_io), head]
        end
      end

      def self.read_head(io)
        head = ''.b
        while head.bytesize < HEAD
          chunk = io.read(HEAD - head.bytesize) or break
          break if chunk.empty?

          head << chunk
        end
        head
      end

      # Reads `head`, then what `io` has left.
      class Replay # :nodoc:
        def initialize(head, io)
          @head = head.dup
          @io = io
        end

        def read(length = nil, buffer = nil)
          chunk =
            if @head.empty?
              @io.read(length)
            elsif length.nil?
              head = @head
              @head = ''.b
              head + (@io.read || '')
            else
              @head.slice!(0, length)
            end
          return chunk if buffer.nil? || chunk.nil?

          buffer.replace(chunk)
        end

        # Everything, in memory, as long as it is no more than `limit`
        # bytes (nil for any amount).
        def whole(limit)
          data = ''.b
          while (chunk = read(1 << 20)) && !chunk.empty?
            data << chunk
            raise LimitError.new('an archive size', data.bytesize, limit) if limit && data.bytesize > limit
          end
          ::StringIO.new(data)
        end
      end
    end
  end
end
