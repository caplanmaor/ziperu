# frozen_string_literal: true

module Ziperu
  # One thing an extraction left out, or an audit found:
  #
  # - `name`: the entry's name in the archive (nil for a finding about the
  #   archive as a whole);
  # - `reason`: one of the Symbols below;
  # - `detail`: the path, link or message that goes with it, or nil.
  #
  # The reasons an entry is refused for safety (`unsafe?`):
  #
  # - `:outside`: the name resolves outside the destination: by `..`, or
  #   on Windows by a drive letter, a colon or the name of a device (an
  #   absolute name is not one of these: its leading slash is dropped and
  #   it is extracted inside);
  # - `:through_link`: a link is on the way to its path, one already on
  #   disk or one the archive itself brings;
  # - `:symlink_refused`: a symlink whose target leaves the destination;
  # - `:hardlink_refused`: a hard link to something the archive did not
  #   itself put there;
  # - `:device`: a character device, block device or fifo;
  # - `:not_allowed`, `:too_deep`, `:name_too_long`, `:nested_archive`:
  #   the entry breaks a rule the caller set (`allow:`, `max_depth:`,
  #   `max_name_length:`, `nested_archives: false`);
  # - `:limit`: the archive breaks one of the limits (an audit only: an
  #   extraction raises `Ziperu::LimitError`).
  #
  # And those that do not:
  #
  # - `:symlink`: a symlink, left out because `symlinks: :create` was not
  #   asked for;
  # - `:link_failed`: the system refused to make a link;
  # - `:hardlink`: a hard link, which has no data of its own to read
  #   (`Ziperu.each_entry` only);
  # - `:target_left_out`: a hard link to an entry the extraction was told
  #   to leave out (`exclude:`, or a path kept by `on_exists: :skip`);
  # - `:invalid_name`: a name that is not valid UTF-8;
  # - `:oversize`: an entry longer than it declares, cut short there;
  # - `:collision`: two entries go to the same path (an audit only);
  # - `:encrypted`: an entry that needs a password (an audit only).
  #
  # Not in rubyzip.
  Finding = Struct.new(:name, :reason, :detail) do
    def unsafe?
      Finding::UNSAFE.include?(reason)
    end

    # One line, fit for a log whatever the archive put in the name: valid
    # UTF-8, control characters escaped, and no longer than a line.
    def to_s
      [name && "'#{Finding.printable(name)}'", reason.to_s.tr('_', ' '),
       detail && "(#{Finding.printable(detail)})"].compact.join(' ')
    end

    def self.printable(text) # :nodoc:
      text = text.to_s
      text = text.dup.force_encoding(::Encoding::UTF_8) unless text.encoding == ::Encoding::UTF_8
      text = text.scrub('?').gsub(/[\p{Cntrl}\u2028\u2029]/) { |c| format('\\x%02X', c.ord) }
      text.length > Finding::PRINTED_LENGTH ? "#{text[0, Finding::PRINTED_LENGTH]}..." : text
    end
  end

  Finding::PRINTED_LENGTH = 200 # :nodoc:

  Finding::UNSAFE = %i[outside through_link symlink_refused hardlink_refused device limit
                       not_allowed too_deep name_too_long nested_archive].freeze

  # Raised by an extraction with `unsafe: :raise` for an archive that has
  # something in it an extraction would refuse: `findings` lists every one
  # that was seen (all of them, where the archive could be looked through
  # before anything was written).
  # Not in rubyzip.
  class UnsafeArchiveError < Error
    attr_reader :findings

    # Takes the findings, or a message as any exception does (`raise
    # Ziperu::UnsafeArchiveError, "..."` in a test or a stub).
    def initialize(findings = [])
      if findings.kind_of?(::Array)
        @findings = findings.dup.freeze
        more = findings.size > 1 ? " (and #{findings.size - 1} more)" : ''
        what = findings.empty? ? '' : ": #{findings.first}#{more}"
        super("archive is unsafe to extract#{what}")
      else
        @findings = [].freeze
        super
      end
    end
  end

  # What `Ziperu.extract` and `Ziperu::Tar.extract_all` return, and
  # `Ziperu::File#last_extraction` holds after an `extract_all`:
  #
  # - `kind`: `:zip` or `:tar`;
  # - `entries`: how many entries the extraction went through, which
  #   leaves out those `exclude:` matched;
  # - `skipped`: a Finding for each entry it left out, in the order met.
  #
  #   result = Ziperu.extract(upload, "out")
  #   result.complete?   # nothing was left out
  #   result.safe?       # nothing was left out for being unsafe
  #   result.unsafe      # the Findings that were
  #
  # An entry left alone by `on_exists: :skip` is not a finding: that is
  # what was asked for. Not in rubyzip.
  class ExtractionResult
    attr_reader :kind, :entries, :skipped

    def initialize(kind, strict: false) # :nodoc:
      @kind = kind
      @strict = strict
      @entries = 0
      @skipped = []
    end

    # True when every entry was extracted.
    def complete?
      @skipped.empty?
    end

    # True when no entry was left out for being unsafe.
    def safe?
      @skipped.none?(&:unsafe?)
    end

    # The findings that make the archive unsafe.
    def unsafe
      @skipped.select(&:unsafe?)
    end

    def skip(name, reason, detail = nil) # :nodoc:
      finding = Finding.new(name, reason, detail)
      @skipped << finding
      raise UnsafeArchiveError, [finding] if @strict && finding.unsafe?

      finding
    end

    # Puts `findings` on record and refuses the archive for them.
    def refuse(findings) # :nodoc:
      @skipped.concat(findings)
      raise UnsafeArchiveError, findings
    end

    def count(by = 1) # :nodoc:
      @entries += by
    end

    def to_s
      "#{@kind}: #{@entries} entries, #{@skipped.size} skipped (#{unsafe.size} unsafe)"
    end

    def inspect
      "#<#{self.class.name} #{self}>"
    end
  end

  # What `Ziperu.audit` found in an archive, without extracting it:
  #
  # - `kind`: `:zip` or `:tar`;
  # - `entries`: how many entries it lists, and `total_size`, the bytes
  #   they declare between them;
  # - `findings`: a Finding for everything an extraction would refuse or
  #   that is worth knowing first.
  #
  #   audit = Ziperu.audit(upload)
  #   audit.safe?     # nothing an extraction would refuse, within the limits
  #   audit.unsafe    # the Findings that say otherwise
  #
  # It answers for the archive, wherever it might be extracted: a name
  # that climbs out with `..` is a finding even if some destination's own
  # name would bring it back in, and so is a symlink that points outside,
  # which an extraction only makes with `symlinks: :create`.
  # Not in rubyzip.
  class Audit
    attr_reader :kind, :entries, :total_size, :findings

    def initialize(kind) # :nodoc:
      @kind = kind
      @entries = 0
      @total_size = 0
      @findings = []
    end

    # True when the archive has nothing in it that is unsafe to extract.
    def safe?
      @findings.none?(&:unsafe?)
    end

    # The findings that make the archive unsafe.
    def unsafe
      @findings.select(&:unsafe?)
    end

    # A destination that is not there, to resolve names against. Its name
    # is made up afresh for each audit: one an archive could know would
    # let it climb out and name its way back in ("../<the name>/x"),
    # unseen.
    def nowhere # :nodoc:
      @nowhere ||= ::File.join(::File.absolute_path(::Dir.pwd), ".ziperu-audit-#{::SecureRandom.hex(16)}")
    end

    def skip(name, reason, detail = nil) # :nodoc:
      # Where under a destination that does not exist says nothing.
      detail = nil if reason == :outside
      @findings << Finding.new(name, reason, detail)
    end

    # What is in `zip`, an open Ziperu::File.
    def take_zip(zip, rules = nil) # :nodoc:
      zip.plan_for(nowhere, symlinks: :create, rules: rules).each do |item|
        entry = item.entry
        count(1, item.declared_size)
        reason = ::Ziperu::File::ExtractionPlan::UNSAFE_STATUSES[item.status]
        skip(entry.name, reason, item.reason) if reason
        skip(entry.name, :collision, item.collides_with.name) if item.collides_with
        skip(entry.name, :encrypted) if entry.encrypted?
      end
    end

    def count(by = 1, size = 0) # :nodoc:
      @entries += by
      @total_size += size
    end

    def to_s
      "#{@kind}: #{@entries} entries, #{@total_size} bytes, #{@findings.size} findings (#{unsafe.size} unsafe)"
    end

    def inspect
      "#<#{self.class.name} #{self}>"
    end
  end
end
