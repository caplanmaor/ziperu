# frozen_string_literal: true

module Ziperu
  # What an application will take from an archive, beyond what is safe to
  # extract: the keywords `allow:`, `max_depth:`, `max_name_length:` and
  # `nested_archives:` of `Ziperu.extract`, `Ziperu.audit`,
  # `Ziperu.each_entry` and the `extract_all`s.
  class Rules # :nodoc:
    OPTIONS = %i[allow max_depth max_name_length nested_archives].freeze

    # What an archive inside an archive is called. Told by the name alone:
    # nothing is read to find out.
    ARCHIVES = %w[.zip .jar .war .ear .apk .ipa .tar .tgz .gz .bz2 .tbz .tbz2 .xz .txz .zst .tzst .lz .lzma
                  .7z .rar .cab .iso .z].freeze

    MESSAGES = {
      not_allowed:    'its kind of file is not allowed',
      too_deep:       'it is too many directories down',
      name_too_long:  'its name is too long',
      nested_archive: 'it is an archive itself'
    }.freeze

    # The rules among `options`, taken out of it; nil when there are none.
    def self.take!(options)
      given = OPTIONS.select { |name| options.key?(name) }
      return nil if given.empty?

      rules = new(**given.to_h { |name| [name, options.delete(name)] })
      rules.any? ? rules : nil
    end

    def initialize(allow: nil, max_depth: nil, max_name_length: nil, nested_archives: true)
      @allow = allow.nil? ? nil : Array(allow)
      @max_depth = count(:max_depth, max_depth)
      @max_name_length = count(:max_name_length, max_name_length)
      unless [true, false].include?(nested_archives)
        raise ArgumentError, "nested_archives: takes true or false, not #{nested_archives.inspect}"
      end

      @nested_archives = nested_archives
      @allow&.each do |pattern|
        next if pattern.kind_of?(::Regexp) || (pattern.kind_of?(::String) && !pattern.empty?)

        raise ArgumentError, "allow: takes extensions, globs and Regexps, not #{pattern.inspect}"
      end
    end

    def any?
      !@allow.nil? || !@max_depth.nil? || !@max_name_length.nil? || !@nested_archives
    end

    # `[reason, detail]` for an entry called `name` that the rules turn
    # away, or nil. A directory answers only for its depth and its name's
    # length: what kind of file it is does not arise.
    def violation(name, directory)
      name = name.to_s
      parts = name.b.split('/').reject { |part| part.empty? || part == '.' }
      if @max_depth && parts.size > @max_depth
        return [:too_deep, "#{parts.size} levels, where #{@max_depth} are allowed"]
      end
      if @max_name_length && name.bytesize > @max_name_length
        return [:name_too_long, "#{name.bytesize} bytes, where #{@max_name_length} are allowed"]
      end
      return nil if directory

      extension = ::File.extname(parts.last.to_s).downcase
      return [:nested_archive, extension] if !@nested_archives && ARCHIVES.include?(extension)
      return [:not_allowed, extension.empty? ? 'no extension' : extension] if @allow && !allowed?(name, extension)

      nil
    end

    # What to say of an entry turned away for `reason`.
    def self.message(name, reason)
      "skipped '#{Finding.printable(name)}': #{MESSAGES.fetch(reason)}."
    end

    private

    def count(option, value)
      return nil if value.nil?
      return value if value.kind_of?(::Integer) && value.positive?

      raise ArgumentError, "#{option}: takes a count above zero, not #{value.inspect}"
    end

    # An extension (".csv", in any case), a glob over the whole name (as
    # `exclude:` has it) or a Regexp.
    def allowed?(name, extension)
      @allow.any? do |pattern|
        if pattern.kind_of?(::Regexp)
          pattern.match?(name)
        elsif pattern.match?(%r{\A\.[^*?\[\]{}/]+\z})
          extension == pattern.downcase
        else
          ::File.fnmatch?(pattern, name, ::File::FNM_EXTGLOB | ::File::FNM_DOTMATCH)
        end
      rescue ::Encoding::CompatibilityError, ::ArgumentError
        false
      end
    end
  end
end
