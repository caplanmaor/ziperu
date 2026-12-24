# frozen_string_literal: true

module Ziperu
  # Extraction: `extract`, `extract_all`, and the native fast path that
  # `extract_all` hands most entries to.
  class File
    # Entries handed to the native extractor per call, so an interrupt is
    # noticed between calls rather than after the whole archive.
    NATIVE_EXTRACT_BATCH = 256
    private_constant :NATIVE_EXTRACT_BATCH

    # Extracts `entry` to a file at `entry_path`, with
    # `destination_directory` as the base. The block (or Ziperu.on_exists_proc)
    # decides whether an existing file is overwritten.
    def extract(entry, entry_path = nil, destination_directory: '.', symlinks: :skip, on_exists: nil,
                &block)
      found_entry = get_entry(entry)
      entry_path ||= found_entry.name
      found_entry.extract(entry_path, destination_directory: destination_directory,
                                      symlinks: symlinks, on_exists: on_exists, &block)
    end

    # Extracts every entry in the archive into `destination_directory`,
    # preserving the archive's directory structure. Symlink entries are
    # skipped with a warning; see `Entry#extract` for the path-safety checks
    # applied to every other entry.
    #
    # `symlinks:` is `:skip` (the default, with a warning per link, as in
    # rubyzip 3) or `:create`, which creates links whose target stays inside
    # `destination_directory`. `progress:` is called with
    # `(entry, done, total)` after each entry.
    # `threads: n` extracts the files on that many threads (the archive is
    # read through one handle per thread); a file or String archive only,
    # since an IO is driven from Ruby. Directories are made first, links
    # last, as before. An error is raised for the first entry (in archive
    # order) that failed, once every thread has stopped.
    #
    # The policies `unzip` has: `on_exists:` is `:raise` (the default),
    # `:overwrite` (`unzip -o`) or `:skip` (`unzip -n`) for a path already
    # taken, where rubyzip only offers a block; `exclude:` lists globs (or
    # Regexps) of entry names to leave out (`unzip -x`), matched against
    # the whole name, so `"*.log"` matches at any depth; `junk_paths: true`
    # drops the directories and puts every file in `destination_directory`
    # itself (`unzip -j`); `sanitize: :windows` rewrites names that Windows
    # refuses (`<>:"|?*`, control characters, a trailing dot or space,
    # `CON`, `NUL` and the like) so the archive extracts there at all.
    #
    # `unsafe:` says what to do about an entry that cannot be extracted
    # safely (a name that leaves the destination, a link on the way, a
    # symlink that points outside): `:skip` (the default) leaves it out
    # with a warning and goes on; `:raise` refuses the whole archive with
    # `Ziperu::UnsafeArchiveError` before anything is written. What was
    # left out either way is in `last_extraction`.
    #
    # `allow:`, `max_depth:`, `max_name_length:` and `nested_archives:`
    # say what the caller will take, as for `Ziperu.extract`: an entry
    # they turn away is left out, and counts as unsafe.
    EXTRACT_ALL_OPTIONS = (%i[symlinks progress threads on_exists exclude junk_paths sanitize unsafe] +
                           Rules::OPTIONS).freeze # :nodoc:

    def extract_all(destination_directory = '.', symlinks: :skip, progress: nil, threads: 1,
                    on_exists: nil, exclude: nil, junk_paths: false, sanitize: nil, unsafe: :skip, **rules, &block)
      strict = ExtractionPlan.strict?(unsafe)
      rules = ExtractionPlan.rules_from(rules)
      plan = ExtractionPlan.new(@cdir.writable_entries, exclude: exclude, junk_paths: junk_paths, sanitize: sanitize,
                                                        rules: rules)
      targets = plan.targets
      result = @last_extraction = ExtractionResult.new(:zip, strict: strict)
      result.count(targets.size)
      if strict
        found = plan.unsafe_findings(destination_directory, symlinks: symlinks)
        result.refuse(found) unless found.empty?
      end
      targets = turn_away(targets, rules, result) if rules
      report = progress_reporter(progress, targets.size)

      # With no block to consult about paths already taken (the policy
      # says, or Ziperu.on_exists_proc), the native core extracts every
      # qualifying entry in one call; the rest take the per-entry path.
      policy = on_exists || (@settings.on_exists_proc ? :overwrite : :raise)
      slow = if block.nil? && !@restore_ownership
               extract_all_native(targets, destination_directory, report, threads, policy, result)
             else
               targets
             end

      slow.each do |entry, target|
        if entry.symlink? && symlinks != :create
          warn "WARNING: skipped symlink '#{entry.name}' during extract_all."
          result.skip(entry.name, :symlink)
        else
          entry.extract_recording(result, target, destination_directory:     destination_directory,
                                                  create_parent_directories: true,
                                                  symlinks:                  symlinks,
                                                  on_exists:                 on_exists, &block)
        end
        report.call(entry)
      end

      self
    end

    # What the last `extract_all` on this archive left out, as a
    # Ziperu::ExtractionResult; nil before the first. After one that
    # `unsafe: :raise` refused, it holds what the archive was refused for.
    # Not in rubyzip.
    attr_reader :last_extraction

    # What `extract_all(destination_directory, **options)` would do, entry
    # by entry, without writing anything: one ExtractionPlan::Item per
    # entry, in the order they would be extracted. Takes the options
    # `extract_all` takes that change the outcome (`symlinks:`,
    # `exclude:`, `junk_paths:`, `sanitize:`):
    #
    #   plan = zf.extraction_plan("out", sanitize: :windows)
    #   plan.reject(&:extract?).each { |item| puts "#{item.entry.name}: #{item.status}" }
    #   plan.select(&:collides_with).map(&:path)   # names that clash once sanitized
    #   plan.sum(&:declared_size)                  # declared bytes to be written
    #
    # The disk is only looked at: whether something is already at each
    # path, and whether a link is on the way. Not in rubyzip.
    def extraction_plan(destination_directory = '.', symlinks: :skip, exclude: nil, junk_paths: false,
                        sanitize: nil, **rules)
      plan_for(destination_directory, symlinks: symlinks, exclude: exclude, junk_paths: junk_paths,
                                      sanitize: sanitize, rules: ExtractionPlan.rules_from(rules))
    end

    # `extraction_plan`, given the rules as a Rules.
    def plan_for(destination_directory, symlinks: :skip, exclude: nil, junk_paths: false, sanitize: nil, # :nodoc:
                 rules: nil)
      ExtractionPlan.new(@cdir.writable_entries, exclude: exclude, junk_paths: junk_paths, sanitize: sanitize,
                                                 rules: rules)
                    .preview(destination_directory, symlinks: symlinks)
    end

    # Which entries an `extract_all` writes, in what order, and to which
    # name under the destination: decided from the archive and the options
    # alone, before anything touches the disk.
    class ExtractionPlan # :nodoc:
      # One entry of `File#extraction_plan`:
      #
      # - `entry`, and `name`, the path under the destination it goes to
      #   (after `junk_paths:` and `sanitize:`); `path`, the absolute one;
      # - `kind`: `:file`, `:directory` or `:symlink`; `declared_size`:
      #   the bytes the entry says it holds (0 for a directory or link);
      # - `status`: `:extract`, `:unsafe` (it resolves outside the
      #   destination), `:through_link` (a link on disk is on the way, at
      #   `link`), `:symlink_skipped` (without `symlinks: :create`) or
      #   `:symlink_refused` (its target is not allowed, `reason` says why);
      # - `exists`: something is already at `path` (`on_exists:` decides);
      # - `collides_with`: an earlier entry that goes to the same path (on
      #   Windows, the same path in any case), or nil.
      Item = Struct.new(:entry, :name, :path, :kind, :declared_size, :status, :exists, :collides_with, :link, :reason,
                        keyword_init: true) do
        def extract?
          status == :extract
        end
      end

      # The statuses that make an archive unsafe, and the Finding reason
      # each goes by.
      UNSAFE_STATUSES = { unsafe: :outside, through_link: :through_link, symlink_refused: :symlink_refused }
                        .merge(Rules::MESSAGES.keys.to_h { |reason| [reason, reason] }).freeze

      # The Rules that the keywords left over in `options` make, or nil;
      # anything else among them is not a keyword at all.
      def self.rules_from(options)
        unknown = options.keys - Rules::OPTIONS
        raise ArgumentError, "unknown keyword: #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?

        Rules.take!(options.dup)
      end

      # Whether `unsafe:` asks for the archive to be refused.
      def self.strict?(unsafe)
        return unsafe == :raise if %i[skip raise].include?(unsafe)

        raise ArgumentError, "unsafe: takes :skip or :raise, not #{unsafe.inspect}"
      end

      # Whether `name` matches one of `patterns` (what `exclude:` was given).
      def self.excluded?(patterns, name)
        Array(patterns).any? do |pattern|
          case pattern
          when ::Regexp then pattern.match?(name)
          else ::File.fnmatch?(pattern.to_s, name, ::File::FNM_EXTGLOB | ::File::FNM_DOTMATCH)
          end
        end
      end

      # `entries` are the archive's writable entries (of several records
      # under one name only the last, the one rubyzip would know).
      def initialize(entries, exclude: nil, junk_paths: false, sanitize: nil, rules: nil)
        unless [nil, false, :windows].include?(sanitize)
          raise ArgumentError, "sanitize: takes :windows, not #{sanitize.inspect}"
        end

        @entries = entries
        @exclude = exclude
        @junk_paths = junk_paths
        @sanitize = sanitize
        @rules = rules
      end

      # `[entry, target]` pairs. Directories first, so files have
      # somewhere to go; links last, so nothing is written through one.
      def targets
        dirs, rest = @entries.partition(&:directory?)
        links, others = rest.partition(&:symlink?)
        ordered = dirs + others + links
        ordered = ordered.reject { |e| excluded?(e.name) } if @exclude
        ordered = ordered.reject(&:directory?) if @junk_paths
        ordered.map { |e| [e, target_for(e.name)] }
      end

      # The Items for extracting under `destination_directory`.
      def preview(destination_directory, symlinks: :skip)
        dest = ::File.absolute_path(destination_directory || '.')
        seen = {}
        # The links the extraction will have made by the time it comes to
        # each entry, by path: nothing goes through one of those either.
        links = {}
        targets.map do |entry, name|
          path = ::File.absolute_path(IOExtras.join_below(dest, name))
          kind = kind_of(entry)
          item = Item.new(entry: entry, name: name, path: path, kind: kind,
                          declared_size: kind == :file ? entry.size.to_i : 0)
          item.status = status_of(item, dest, symlinks)
          key = ::Ziperu::RUNNING_ON_WINDOWS && path.valid_encoding? ? path.downcase : path
          if item.extract? && (link = link_above(links, dest, key))
            item.status = :through_link
            item.link = link
          end
          links[key] = path if item.extract? && kind == :symlink
          item.exists = ::File.symlink?(path) || ::File.exist?(path)
          item.collides_with = seen[key]&.entry unless kind == :directory && seen[key]&.kind == :directory
          seen[key] ||= item
          item
        end
      end

      # A Finding for each entry that `extract_all` would refuse.
      def unsafe_findings(destination_directory, symlinks: :skip)
        preview(destination_directory, symlinks: symlinks).filter_map do |item|
          reason = UNSAFE_STATUSES[item.status] or next
          ::Ziperu::Finding.new(item.entry.name, reason, item.link || item.reason || item.path)
        end
      end

      private

      # The link among `links` that is a directory above `key`, if any.
      def link_above(links, dest, key)
        return nil if links.empty? || !key.valid_encoding?

        floor = dest.length
        at = key.length
        while (at = key.rindex('/', at - 1)) && at > floor
          link = links[key[0, at]] and return link
        end
        nil
      end

      def kind_of(entry)
        if entry.directory? then :directory
        elsif entry.symlink? then :symlink
        else :file
        end
      end

      # What `extract_all` would do with the item; fills in `link` or
      # `reason` where they apply.
      def status_of(item, dest, symlinks)
        entry = item.entry
        # The caller's rules first, as the extraction applies them.
        if @rules && (broken = @rules.violation(entry.name, item.kind == :directory))
          item.reason = broken[1]
          return broken[0]
        end
        inside = item.path.start_with?(dest + ::File::SEPARATOR) || dest == ::File::SEPARATOR
        return :unsafe unless inside && !IOExtras.windows_stream_name?(item.name)

        return :through_link if (item.link = entry.link_on_the_way(dest, item.path, leaf: item.kind != :symlink))
        return :extract unless item.kind == :symlink
        return :symlink_skipped unless symlinks == :create

        item.reason = entry.symlink_refusal(entry.symlink_target, item.path, dest)
        item.reason ? :symlink_refused : :extract
      end

      # Whether `name` matches one of the `exclude:` patterns: a glob
      # (`File.fnmatch` with `*` crossing `/`, as `unzip -x` has it) or a
      # Regexp.
      def excluded?(name)
        self.class.excluded?(@exclude, name)
      end

      # The path under the destination an entry goes to.
      def target_for(name)
        name = ::File.basename(name) if @junk_paths
        @sanitize == :windows ? ::Ziperu::File.sanitize_windows_name(name) : name
      end
    end

    WINDOWS_RESERVED_NAMES = /\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|\z)/i # :nodoc:

    # `name` as Windows will take it: in each component the characters it
    # refuses (`<>:"|?*` and controls) become `_`, a trailing dot or space
    # goes, and a reserved device name gets a leading `_`.
    # Not in rubyzip.
    def self.sanitize_windows_name(name)
      trailing = name.end_with?('/') ? '/' : ''
      parts = name.split('/').map do |part|
        part = part.gsub(/[<>:"|?*\x00-\x1f]/, '_').sub(/[. ]+\z/, '')
        part = "_#{part}" if part.match?(WINDOWS_RESERVED_NAMES)
        part.empty? ? '_' : part
      end
      parts.join('/') + trailing
    end

    private

    # `targets` without the entries `rules` turn away, each of which is
    # warned about and put on `result`.
    def turn_away(targets, rules, result)
      targets.reject do |entry, _|
        reason, detail = rules.violation(entry.name, entry.directory?)
        next false unless reason

        warn "WARNING: #{Rules.message(entry.name, reason)}"
        result.skip(entry.name, reason, detail)
        true
      end
    end

    # Entries the native core cannot take are returned for the Ruby loop:
    # symlinks (skipped there with a warning), encrypted entries, entries
    # not read from this archive, and names it cannot represent.
    def extract_all_native(targets, destination_directory, report, threads, on_exists, result)
      native = native_archive
      dest = ::File.absolute_path(destination_directory || '.')
      code = Entry.on_exists_code(on_exists)
      slow = []
      specs = []
      by_index = {}
      targets.each do |entry, target|
        if native_extractable?(entry, native)
          specs << native_extract_spec(entry, target)
          by_index[entry.index] = entry
        else
          slow << [entry, target]
        end
      end

      specs.each_slice(NATIVE_EXTRACT_BATCH) do |batch|
        native.extract_entries(dest, batch, @settings.validate_entry_sizes, threads, code).each do |index, kind, path|
          entry = by_index[index]
          case kind
          when :unsafe
            warn "WARNING: skipped extracting '#{entry.name}' to '#{path}' as unsafe."
            result.skip(entry.name, :outside, path)
          when :link
            warn "WARNING: skipped extracting '#{entry.name}' through the link '#{path}'."
            result.skip(entry.name, :through_link, path)
          when :oversize
            warn "WARNING: #{EntrySizeError.new(entry).message}"
            result.skip(entry.name, :oversize)
          end
        end
        batch.each { |spec| report.call(spec[0]) }
      end

      slow
    end

    def native_extractable?(entry, native)
      return false unless entry.instance_of?(::Ziperu::Entry) && entry.index && entry.backed_by?(native)
      # An encrypted entry goes through the Ruby path, which has the password.
      return false if entry.encrypted?
      # So does one in a method that cannot be read, for the error rubyzip
      # raises (CompressionMethodError).
      return false unless READABLE_COMPRESSION_METHODS.include?(entry.compression_method)
      return false unless entry.file? || entry.directory?

      IOExtras.native_text?(entry.name)
    end

    # What `Entry#extract` would do for the entry, as plain values:
    # [entry, index, name, mtime seconds, mtime nanoseconds, unix mode, directory?].
    def native_extract_spec(entry, target)
      mtime = entry.time if @restore_times
      if @restore_permissions && entry.fstype == FSTYPE_UNIX && entry.unix_perms
        mode = entry.unix_perms & Entry::SAFE_PERMISSION_BITS
      end
      [entry, entry.index, target, mtime&.to_i, mtime&.nsec, mode, entry.directory?]
    end
  end
end
