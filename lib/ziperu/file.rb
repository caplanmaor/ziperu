# frozen_string_literal: true

module Ziperu
  # Ziperu::File is modeled after java.util.zip.ZipFile from the Java SDK, with
  # rubyzip's API. The most important methods are those for accessing
  # information about the entries in the archive and `get_input_stream` /
  # `get_output_stream` for reading from and writing entries to it, plus the
  # conveniences `extract`, `extract_all`, `add_recursive`, `remove`,
  # `replace`, `rename` and `mkdir`.
  #
  # Modifications are not committed until `commit` or `close` is called.
  # `open` accepts a block following the pattern of ::File.open, closing the
  # archive when the block returns:
  #
  #   Ziperu::File.open('my.zip', create: true) do |zipfile|
  #     zipfile.get_output_stream('first.txt') { |f| f.puts 'Hello from Ziperu::File' }
  #     zipfile.mkdir('a_dir')
  #   end
  #
  # On commit, entries read from the archive are copied byte for byte
  # without recompression; only added or replaced entries are compressed.
  class File
    include Enumerable
    extend Forwardable

    IO_METHODS = %i[tell seek read eof close].freeze # :nodoc:

    # The name of this zip archive.
    attr_reader :name

    attr_accessor :restore_ownership, :restore_permissions, :restore_times

    # The archive comment.
    attr_reader :comment

    def_delegators :@cdir, :each, :entries, :glob, :size

    # rubyzip 2.x's `Zip::File.open(path, Zip::File::CREATE)`. Libraries
    # that branch on `Zip::VERSION >= "3"` (sablon, selenium-webdriver) see
    # ziperu's own version and take their 2.x path, so both forms work.
    CREATE = true

    # Opens a zip archive. Pass create: true to create a new archive if it
    # doesn't exist already.
    def initialize(path_or_io, *legacy, create: false, buffer: false,
                   restore_ownership: DEFAULT_RESTORE_OPTIONS[:restore_ownership],
                   restore_permissions: DEFAULT_RESTORE_OPTIONS[:restore_permissions],
                   restore_times: DEFAULT_RESTORE_OPTIONS[:restore_times],
                   compression_level: nil,
                   suppress_extra_fields: false, password: nil, decrypter: nil,
                   write: true, threads: 1, metadata_encoding: nil, **settings)
      super()

      # Any `Ziperu.*` setting, by its name, for this archive alone: the
      # limits, `validate_entry_sizes:`, `sort_entries:`,
      # `write_zip64_support:` and the rest (see Ziperu::Settings).
      @settings = Settings.take!(settings)
      raise ArgumentError, "unknown keyword: #{settings.keys.map(&:inspect).join(', ')}" unless settings.empty?

      # The encoding of names and comments stored without the language
      # encoding flag (an archive made on Windows in Japan, say:
      # "Shift_JIS"); they are transcoded to UTF-8. Without it such names
      # are binary Strings, as in rubyzip.
      Entry.check_metadata_encoding!(metadata_encoding)
      @metadata_encoding = metadata_encoding

      # On commit, runs of files added from disk are compressed on this
      # many threads (see OutputStream#add_files).
      @threads = threads

      # Where changes go on commit. `true`: back into the archive opened,
      # as rubyzip does. `false`: nowhere; the archive is read-only and
      # any change raises. A path: a new archive is written there with the
      # changes, and the one opened is left as it was.
      @write_to = write.kind_of?(::String) || write.respond_to?(:to_path) ? IOExtras.path_of(write) : nil
      @read_only = write == false
      raise ArgumentError, 'create: true and write: false contradict each other' if @read_only && create
      raise ArgumentError, 'write: takes true, false or a path' unless write == true || @read_only || @write_to

      # One password for the archive: `read`, `get_input_stream`,
      # `extract`, `extract_all` and `verify` decrypt with it (AES or
      # ZipCrypto, whichever each entry uses). rubyzip only takes a
      # decrypter on `InputStream`; `decrypter:` is accepted here too.
      @password = password || decrypter&.password

      unless path_or_io.kind_of?(::String) || path_or_io.respond_to?(:to_path) ||
             path_or_io.respond_to?(:read) || path_or_io.respond_to?(:write)
        raise TypeError, "no implicit conversion of #{path_or_io.inspect} into String"
      end

      @name = if IOExtras.path_like?(path_or_io)
                IOExtras.path_of(path_or_io)
              elsif path_or_io.respond_to?(:path)
                path_or_io.path
              else
                path_or_io
              end
      # rubyzip 2.x's positional form: `new(path, create, buffer, options)`,
      # the options being the restore_* and compression_level keywords.
      given = Compat.positional(legacy, %i[create buffer options], create: create, buffer: buffer)
      create = given[:create]
      buffer = given[:buffer]
      if (options = given[:options])
        restore_ownership   = options.fetch(:restore_ownership, restore_ownership)
        restore_permissions = options.fetch(:restore_permissions, restore_permissions)
        restore_times       = options.fetch(:restore_times, restore_times)
        compression_level   = options.fetch(:compression_level, compression_level)
      end
      @create = create ? true : false # allow any truthy value to mean true

      initialize_cdir(path_or_io, buffer: buffer)

      @restore_ownership     = restore_ownership
      @restore_permissions   = restore_permissions
      @restore_times         = restore_times
      @compression_level     = compression_level || @settings.default_compression
      @suppress_extra_fields = suppress_extra_fields
    end

    # Threads a commit compresses files added from disk on.
    # Not in rubyzip.
    attr_accessor :threads

    # The settings this archive consults: its own where given as keywords
    # to `new` / `open`, the `Ziperu.*` globals otherwise.
    # Not in rubyzip.
    attr_reader :settings

    # Opened with `write: false`: nothing can be changed.
    # Not in rubyzip.
    def read_only?
      @read_only
    end

    # The path changes are written to on commit (`write: path`), or nil
    # when they go back into the archive opened. After the first commit
    # it is nil and `name` is that path: the object then works on the new
    # archive, and the original stays as it was.
    # Not in rubyzip.
    attr_reader :write_to

    class << self
      include FileSplit

      # Same as ::new (same keywords: `create:`, `restore_ownership:`,
      # `restore_permissions:`, `restore_times:`, `compression_level:`,
      # `suppress_extra_fields:`, `password:`, `decrypter:`). If a block is
      # passed the Ziperu::File object is passed to the block and is
      # automatically closed afterwards.
      def open(file_name, *legacy, **options)
        # rubyzip 2.x's `open(path, create, options)`.
        legacy.insert(1, nil) if legacy.size == 2 # no positional `buffer` here
        zf = ::Ziperu::File.new(file_name, *legacy, **options)

        return zf unless block_given?

        begin
          yield zf
        ensure
          zf.close
        end
      end

      # rubyzip 2.x's way to build an archive in memory (3.x dropped it):
      # yields a new archive over a StringIO and returns that StringIO,
      # written, when the block is done. `open_buffer(create: true)` is
      # the current form.
      def add_buffer
        io = ::StringIO.new
        zf = ::Ziperu::File.new(io, create: true, buffer: true)
        yield zf
        zf.write_buffer(io)
      end

      # Like #open (same keywords), but reads zip archive contents from a
      # String or open IO stream, and outputs data to a buffer.
      def open_buffer(io = ::StringIO.new, **options)
        if options[:write].kind_of?(::String) || options[:write].respond_to?(:to_path)
          raise ArgumentError, 'open_buffer takes write: true or false, not a path'
        end
        unless IO_METHODS.all? { |method| io.respond_to?(method) } || io.kind_of?(String)
          raise 'Ziperu::File.open_buffer expects a String or IO-like argument' \
                "(responds to #{IO_METHODS.join(', ')}). Found: #{io.class}"
        end

        io = ::StringIO.new(io) if io.kind_of?(::String)
        # A pipe or socket answers to seek but cannot: reading the central
        # directory would block forever. `InputStream` reads those.
        unless io.kind_of?(::StringIO) || IOExtras.seekable?(io)
          raise ArgumentError, 'Ziperu::File.open_buffer needs a seekable IO; ' \
                               'use Ziperu::InputStream for a pipe or socket'
        end

        zf = ::Ziperu::File.new(io, buffer: true, **options)

        return zf unless block_given?

        yield zf
        return io if zf.read_only?

        begin
          zf.write_buffer(io)
        rescue IOError => e
          raise unless e.message == 'not opened for writing'
        end
      end

      # Yields each entry of the archive at `path_or_io`, in order, without
      # building the whole listing first: the way to walk an archive with
      # hundreds of thousands of entries, or to stop at the first match.
      # Each entry can be read (`get_input_stream`, `extract`) while the
      # block runs; the archive is closed when `foreach` returns. An entry
      # of an archive at a path can still be read afterwards, as rubyzip
      # allows: the archive is reopened for it. `password:` is the one the
      # entries are read with, as with `open`. Without a block, returns an
      # Enumerator.
      def foreach(path_or_io, metadata_encoding: nil, password: nil, **settings, &block)
        unless block
          return enum_for(:foreach, path_or_io, metadata_encoding: metadata_encoding, password: password, **settings)
        end

        Entry.check_metadata_encoding!(metadata_encoding)
        unknown = settings.dup
        settings = Settings.take!(unknown)
        raise ArgumentError, "unknown keyword: #{unknown.keys.map(&:inspect).join(', ')}" unless unknown.empty?

        native = InputStream.open_archive(path_or_io, settings)
        owner = Entry::Source::Reopener.new((path_or_io if InputStream.path_like?(path_or_io)), settings, password)
        begin
          native.each_entry_row do |row|
            yield Entry.from_row(native, row, nil, metadata_encoding: metadata_encoding, settings: settings,
                                                   owner: owner)
          end
        ensure
          native.close
        end
        nil
      end

      # Count the entries in a zip archive without building entry objects.
      def count_entries(path_or_io)
        CentralDirectory.count_entries(path_or_io)
      end

      # Recursively adds the contents of `src_dir` to the new archive
      # `zip_file_name`, nested under `prefix` if given.
      def add_recursive(zip_file_name, src_dir, prefix: '', max_depth: 16, threads: 1, symlinks: :skip,
                        &continue_on_exists_proc)
        Ziperu::File.open(zip_file_name, create: true, threads: threads) do |zf|
          zf.add_recursive(src_dir, prefix: prefix, max_depth: max_depth, symlinks: symlinks,
                           &continue_on_exists_proc)
        end
      end

      # Extracts every entry of the archive at `zip_file_name` into
      # `destination_directory`. Takes the options of `#extract_all`; any
      # other is for opening the archive (`password:`, the limits and the
      # rest of what `open` takes).
      def extract_all(zip_file_name, destination_directory = '.', **options, &block)
        how, open_options = options.partition { |name, _| EXTRACT_ALL_OPTIONS.include?(name) }.map(&:to_h)
        Ziperu::File.open(zip_file_name, **open_options) do |zf|
          zf.extract_all(destination_directory, **how, &block)
        end
      end
    end

    def comment=(comment)
      check_writable!
      @dirty = true
      @comment_changed = true
      @comment = comment
    end

    # Returns an input stream to the specified entry. If a block is passed
    # the stream object is passed to the block and closed afterwards.
    def get_input_stream(entry, &a_proc)
      get_entry(entry).get_input_stream(&a_proc)
    end

    # Returns an output stream to the specified entry. If entry is not an
    # instance of Ziperu::Entry, a new Ziperu::Entry will be initialized using the
    # arguments specified. If a block is passed the stream object is passed
    # to the block and closed afterwards.
    def get_output_stream(entry, *legacy, permissions: nil, compression_level: nil, **entry_opts,
                          &a_proc)
      check_writable!
      # rubyzip 2.x's positional form, `(name, 0o644)` mostly.
      given = Compat.positional(
        legacy, %i[permissions comment extra compressed_size crc compression_method size time],
        entry_opts.merge(permissions: permissions)
      )
      permissions = given.delete(:permissions)
      new_entry =
        if entry.kind_of?(Entry)
          entry
        else
          Entry.new(@name, entry.to_s, compression_level: compression_level, settings: @settings, **given)
        end
      if new_entry.directory?
        raise ArgumentError,
              "cannot open stream to directory entry - '#{new_entry}'"
      end
      new_entry.unix_perms = permissions
      zip_streamable_entry = StreamableStream.new(new_entry, @spool_budget ||= SpoolIO::Budget.new)
      @cdir << zip_streamable_entry
      @dirty = true
      zip_streamable_entry.get_output_stream(&a_proc)
    end

    # Returns the name of the zip archive
    def to_s
      @name
    end

    # Short, where the default lists every entry: half a megabyte for an
    # archive of 5,000, in irb, a log line or an error message.
    def inspect
      state = [('read-only' if @read_only), ('uncommitted changes' if @dirty)].compact
      "#<#{self.class.name}:#{@name} entries=#{@cdir.size}#{state.map { |s| " (#{s})" }.join}>"
    end

    # Returns a string containing the contents of the specified entry
    def read(entry)
      get_entry(entry).read_all
    end

    # Convenience method for adding the contents of a file to the archive
    def add(entry, src_path, &continue_on_exists_proc)
      check_writable!
      # An entry of that name goes only once the new one is known to be
      # good: a source that is missing must not cost the archive the
      # entry it has.
      in_the_way = entry_in_the_way(entry, continue_on_exists_proc, 'add')
      new_entry = if entry.kind_of?(::Ziperu::Entry)
                    entry
                  else
                    ::Ziperu::Entry.new(
                      @name, entry.to_s,
                      compression_level: @compression_level, settings: @settings
                    )
                  end
      if src_path.respond_to?(:read) && !IOExtras.path_like?(src_path)
        # An IO (File, StringIO, Tempfile, a socket): streamed at commit.
        # A Pathname has `read` too, but names a file.
        new_entry.gather_fileinfo_from_io(src_path)
      else
        new_entry.gather_fileinfo_from_srcpath(src_path)
      end
      remove(in_the_way) if in_the_way
      @cdir << new_entry
      @dirty = true
      new_entry
    end

    # Convenience method for adding the contents of a file to the archive
    # in Stored format (uncompressed)
    def add_stored(entry, src_path, &continue_on_exists_proc)
      entry = ::Ziperu::Entry.new(
        @name, entry.to_s, compression_method: ::Ziperu::Entry::STORED, settings: @settings
      )
      add(entry, src_path, &continue_on_exists_proc)
    end

    # Recursively adds the contents of `src_dir` to the archive, nested
    # under `prefix` if given. Symlinks are skipped with a warning;
    # `max_depth` limits how many directory levels are walked.
    #
    # `progress:` is called with `(entry, done, nil)` after each file or
    # directory is added; the total is not known up front.
    # `symlinks:` is `:skip` (the default, with a warning per link, as
    # rubyzip has it) or `:store`, which adds each link as a symlink
    # entry (its target as the content, `S_IFLNK` in the attributes), as
    # `zip -y` does; the tree behind a link is never descended into.
    def add_recursive(src_dir, prefix: '', max_depth: 16, progress: nil, symlinks: :skip,
                      &continue_on_exists_proc)
      raise Errno::ENOENT, src_dir unless ::File.directory?(src_dir)
      raise ArgumentError, 'max_depth must be at least 1' if max_depth < 1
      unless %i[skip store].include?(symlinks)
        raise ArgumentError, "symlinks: takes :skip or :store, not #{symlinks.inspect}"
      end

      prefix = prefix.to_s
      prefix += '/' unless prefix.empty? || prefix.end_with?('/')

      report = progress_reporter(progress)
      add_recursive_dir(prefix, src_dir, 1, max_depth, continue_on_exists_proc, report, symlinks)
      self
    end

    # Removes the specified entry.
    def remove(entry)
      check_writable!
      found_entry = get_entry(entry)
      @dirty = true
      @cdir.delete(found_entry)
    end

    # Renames the specified entry.
    def rename(entry, new_name, &continue_on_exists_proc)
      check_writable!
      found_entry = get_entry(entry)
      new_name = new_name.to_path if new_name.respond_to?(:to_path)
      # Before anything is removed: a name the entry cannot take must
      # leave it, and an entry of that name, where they were.
      Entry.check_name(new_name.to_s)
      check_entry_exists(new_name, continue_on_exists_proc, 'rename')
      @cdir.delete(found_entry)
      found_entry.name = new_name
      @cdir << found_entry
      @dirty = true
      found_entry
    end

    # Replaces the specified entry with the contents of src_path (from
    # the file system).
    def replace(entry, src_path)
      check_writable!
      check_file(src_path)
      get_entry(entry)
      # `add` takes the old entry out once the new one is ready.
      add(entry, src_path) { true }
    end

    # Inflates every entry (without writing anything) so that the CRC of
    # each is checked. Returns a Hash of the entries that failed to the
    # exception raised for them; empty when the archive is sound. Encrypted
    # entries are checked when a `decrypter` is given and skipped otherwise.
    #
    # With `report: true` it returns a Ziperu::VerifyReport instead, which
    # also says which entries were checked and which were skipped and why,
    # so that an archive with nothing checked does not pass for a sound one:
    #
    #   report = zf.verify(report: true)
    #   report.ok?        # => false when anything failed or was skipped
    #   report.skipped    # => { entry => :encrypted }
    #
    # Not in rubyzip.
    def verify(decrypter: nil, report: false)
      native = native_archive
      password = (decrypter&.password || @password)&.b
      result = VerifyReport.new
      entries.each do |entry|
        # A directory has no data to check.
        next if entry.directory?
        # An entry added or replaced from disk has nothing in the archive
        # to check yet.
        next result.add_skipped(entry, :not_written) unless entry.backed_by?(native)
        next result.add_skipped(entry, :encrypted) if entry.encrypted? && password.nil?

        begin
          if entry.index
            native.verify_entry(entry.index, password)
          else
            native.verify_entry_at(entry.local_header_offset, entry.size, entry.compressed_size,
                                   entry.crc, password)
          end
          result.add_verified(entry)
        rescue Error, IOError => e
          result.add_failed(entry, e)
        end
      end
      report ? result.freeze : result.failed
    end

    # Closes the zip file committing any changes that has been made.
    def close
      commit
      # A buffer stays readable after close (it is the caller's IO); a file
      # handle is released and reopened on demand by `native_archive`.
      release_native unless @buffer
    end

    # The open native archive behind this file, reopening it after `close`
    # so entries can still be read, as rubyzip allows.
    def native_archive # :nodoc:
      @native = InputStream.open_archive(@name, @settings) if @native.nil? || @native.closed?
      @native
    end

    # The archive's password, if one was given to `open`.
    # Not in rubyzip.
    attr_reader :password

    # Raises when the archive was opened with `write: false`.
    def check_writable!
      raise Error, "#{name} was opened read-only (write: false)" if @read_only
    end
    private :check_writable!

    # Searches for entry with the specified name. Returns nil if no entry is
    # found. See also get_entry
    def find_entry(entry_name)
      selected_entry = @cdir.find_entry(entry_name)
      return if selected_entry.nil?

      selected_entry.restore_ownership   = @restore_ownership
      selected_entry.restore_permissions = @restore_permissions
      selected_entry.restore_times       = @restore_times
      selected_entry
    end

    # Searches for an entry just as find_entry, but throws Errno::ENOENT
    # if no entry is found.
    def get_entry(entry)
      selected_entry = find_entry(entry)
      raise Errno::ENOENT, entry if selected_entry.nil?

      selected_entry
    end

    # Creates a directory
    def mkdir(entry_name, permission = 0o755)
      check_writable!
      raise Errno::EEXIST, "File exists - #{entry_name}" if find_entry(entry_name)

      entry_name = entry_name.dup.to_s
      entry_name << '/' unless entry_name.end_with?('/')
      new_entry = ::Ziperu::StreamableDirectory.new(@name, entry_name, nil, permission)
      @cdir << new_entry
      @dirty = true
      new_entry
    end

    private

    # Counts entries as they are done and tells `progress`, if there is one.
    def progress_reporter(progress, total = nil)
      done = 0
      lambda do |entry|
        done += 1
        progress&.call(entry, done, total)
      end
    end

    def add_recursive_dir(entry_prefix, src_dir, depth, max_depth, continue_on_exists_proc, report, symlinks)
      ::Dir.children(src_dir).sort.each do |child|
        src_path = ::File.join(src_dir, child)

        if ::File.symlink?(src_path)
          if symlinks == :store
            report.call(add("#{entry_prefix}#{child}", src_path, &continue_on_exists_proc))
          else
            warn "WARNING: skipped symlink '#{src_path}' while adding directory contents."
          end
        elsif ::File.directory?(src_path)
          entry_name = "#{entry_prefix}#{child}/"
          report.call(add(entry_name, src_path, &continue_on_exists_proc))

          if depth < max_depth
            add_recursive_dir(entry_name, src_path, depth + 1, max_depth, continue_on_exists_proc, report,
                              symlinks)
          else
            warn "WARNING: max_depth (#{max_depth}) reached, not descending into '#{src_path}'."
          end
        elsif ::File.file?(src_path)
          report.call(add("#{entry_prefix}#{child}", src_path, &continue_on_exists_proc))
        else
          warn "WARNING: skipped '#{src_path}' - not a regular file or directory."
        end
      end
    end

    # (Re)reads the central directory, or starts an empty one for a new
    # archive.
    def initialize_cdir(path_or_io, buffer: false)
      release_native
      @buffer = buffer
      @io = (path_or_io if buffer)
      @cdir = ::Ziperu::EntrySet.new([], @settings)
      @comment = ''
      @dirty = false
      @comment_changed = false

      if ::File.size?(@name.to_s)
        # There is a file, which exists, that is associated with this zip.
        @create = false
        @file_permissions = ::File.stat(@name).mode
        read_archive(buffer ? path_or_io : @name)
      elsif buffer && path_or_io.size > 0 # rubocop:disable Style/ZeroLengthPredicate -- a StringIO has no empty?
        # This zip is probably a non-empty StringIO.
        @create = false
        read_archive(path_or_io)
      elsif buffer && !@create
        raise Error, 'The buffer is empty. Did you mean to pass the create flag?'
      elsif !@create && ::File.empty?(@name)
        raise Error, "File #{@name} has zero size. Did you mean to pass the create flag?"
      elsif !@create
        raise Error, "File #{@name} not found"
      end
    end

    def read_archive(path_or_io)
      IOExtras.binmode(path_or_io)
      @native = InputStream.open_archive(path_or_io, @settings)
      @comment = @native.comment # the stored bytes, as rubyzip reads them
      @native.each_entry_row do |row|
        @cdir.push_record(Entry.from_row(@native, row, self, metadata_encoding: @metadata_encoding,
                                                             settings:          @settings))
      end
    end

    def release_native
      @native&.close
      @native = nil
    end

    def check_entry_exists(entry_name, continue_on_exists_proc, proc_name)
      in_the_way = entry_in_the_way(entry_name, continue_on_exists_proc, proc_name)
      remove(in_the_way) if in_the_way
    end

    # The entry already under `entry_name`, which the caller is to remove
    # to go on, or nil. Raises when there is one and it is to stay.
    def entry_in_the_way(entry_name, continue_on_exists_proc, proc_name)
      return unless @cdir.include?(entry_name)

      continue_on_exists_proc ||= proc { @settings.continue_on_exists_proc }
      raise ::Ziperu::EntryExistsError.new proc_name, entry_name unless continue_on_exists_proc.call

      get_entry(entry_name)
    end

    def check_file(path)
      raise Errno::ENOENT, path unless ::File.readable?(path)
    end
  end
end

require_relative 'file/commit'
require_relative 'file/extraction'
