# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

# What an application that takes archives from strangers leans on: the
# result an extraction returns, `unsafe: :raise`, the limits
# `Ziperu.extract` applies unasked, and `Ziperu.audit`. For a zip and for
# a tar archive alike.
class UploadSafetyTest < Minitest::Test
  STAMP = Time.utc(2024, 1, 2, 3, 4, 5).to_i

  def setup
    @tmp = Dir.mktmpdir("ziperu-upload")
    # Two levels down, so that a name that climbs out lands in @tmp.
    @out = File.join(@tmp, "box", "out")
    FileUtils.mkdir_p(@out)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  # ---- archives ----

  def zip(name = "a.zip", entries = { "ok.txt" => "fine", "../escaped.txt" => "evil", "dir/b.txt" => "b" })
    path = File.join(@tmp, name)
    Ziperu::OutputStream.open(path) do |zos|
      entries.each do |entry_name, data|
        zos.put_next_entry(entry_name)
        zos << data
      end
    end
    path
  end

  # One entry of a ustar archive: its header, data and padding.
  def entry(name, data = "", type: "0", link: "")
    fields = [name, "0000644", "0000000", "0000000", format("%011o", data.bytesize),
              format("%011o", STAMP), " " * 8, type, link, "ustar", "00", "", "", "", "", ""]
    header = fields.pack("a100a8a8a8a12a12a8a1a100a6a2a32a32a8a8a155") + ("\0" * 12)
    header[148, 8] = format("%06o\0 ", header.sum)
    header + data.b + ("\0" * (-data.bytesize % 512))
  end

  def tar_bytes(*entries)
    entries.join + ("\0" * 1024)
  end

  def tar(name = "a.tar", *entries)
    entries = [entry("ok.txt", "fine"), entry("../escaped.txt", "evil"), entry("dir/b.txt", "b")] if entries.empty?
    path = File.join(@tmp, name)
    File.binwrite(path, tar_bytes(*entries))
    path
  end

  def hostile_tar
    tar("hostile.tar",
        entry("ok.txt", "fine"),
        entry("../escaped.txt", "evil"),
        entry("up", type: "2", link: "../../elsewhere"),
        entry("within", type: "2", link: "ok.txt"),
        entry("hard", type: "1", link: "not-in-the-archive"),
        entry("tty", type: "3"),
        entry("pipe", type: "6"))
  end

  def piped(bytes)
    reader, writer = IO.pipe
    writer.binmode
    feeder = Thread.new do
      writer.write(bytes)
    rescue Errno::EPIPE, IOError
      nil
    ensure
      writer.close
    end
    yield reader
  ensure
    reader.close
    feeder.join
  end

  def quietly(&block)
    result = nil
    capture_io { result = block.call }
    result
  end

  def extracted
    Dir.glob("**/*", base: File.join(@tmp, "box")).sort
  end

  def reasons(findings)
    findings.map { |finding| [finding.name, finding.reason] }
  end

  # ---- the result ----

  def test_extract_returns_what_it_left_out
    [zip, tar].each do |archive|
      result = quietly { Ziperu.extract(archive, @out, on_exists: :overwrite) }

      assert_kind_of Ziperu::ExtractionResult, result
      assert_equal File.extname(archive).delete(".").to_sym, result.kind
      assert_equal 3, result.entries
      assert_equal [["../escaped.txt", :outside]], reasons(result.skipped)
      refute result.complete?
      refute result.safe?
      assert_equal result.skipped, result.unsafe
      assert_match(/escaped\.txt/, result.skipped.first.detail)
      assert_match(%r{'\.\./escaped\.txt' outside}, result.skipped.first.to_s)
      assert_equal %w[out out/dir out/dir/b.txt out/ok.txt], extracted
    end
  end

  def test_a_clean_archive_is_complete_and_safe
    [zip("clean.zip", "a.txt" => "a"), tar("clean.tar", entry("a.txt", "a"))].each do |archive|
      result = nil
      assert_silent { result = Ziperu.extract(archive, @out, on_exists: :overwrite) }
      assert result.complete?
      assert result.safe?
      assert_empty result.skipped
      assert_equal 1, result.entries
      assert_match(/1 entries, 0 skipped/, result.inspect)
    end
  end

  def test_every_kind_of_thing_a_tar_archive_leaves_out_is_named
    result = quietly { Ziperu::Tar.extract_all(hostile_tar, @out) }

    assert_equal [["../escaped.txt", :outside], ["up", :symlink], ["within", :symlink], ["tty", :device],
                  ["pipe", :device], ["hard", :hardlink_refused]], reasons(result.skipped)
    assert_equal %w[../escaped.txt tty pipe hard], result.unsafe.map(&:name)
    assert_equal 7, result.entries

    # Asked to make the links, it refuses the one that leaves.
    FileUtils.rm_rf(@out)
    result = quietly { Ziperu::Tar.extract_all(hostile_tar, @out, symlinks: :create) }
    by_name = result.skipped.to_h { |finding| [finding.name, finding] }
    assert_equal :symlink_refused, by_name.fetch("up").reason
    assert_match(/outside the destination/, by_name.fetch("up").detail)
    # The other is made, or the system would not: unsafe it is not.
    refute by_name["within"]&.unsafe?
  end

  def test_a_zip_holds_its_last_extraction
    Ziperu::File.open(zip) do |zf|
      assert_nil zf.last_extraction
      assert_same(zf, quietly { zf.extract_all(@out) })
      assert_equal [["../escaped.txt", :outside]], reasons(zf.last_extraction.skipped)
      # The path one entry at a time takes: a block decides about files
      # in the way, so the native extractor is not used.
      quietly { zf.extract_all(@out) { true } }
      assert_equal [["../escaped.txt", :outside]], reasons(zf.last_extraction.skipped)
      assert_equal 3, zf.last_extraction.entries
    end
  end

  def test_a_file_left_alone_by_on_exists_skip_is_not_a_finding
    File.write(File.join(@out, "a.txt"), "mine")
    [zip("clean.zip", "a.txt" => "a"), tar("clean.tar", entry("a.txt", "a"))].each do |archive|
      result = Ziperu.extract(archive, @out, on_exists: :skip)
      assert result.complete?
      assert_equal "mine", File.read(File.join(@out, "a.txt"))
    end
  end

  # ---- unsafe: :raise ----

  def test_unsafe_raise_refuses_the_archive_before_anything_is_written
    [zip, tar].each do |archive|
      error = assert_raises(Ziperu::UnsafeArchiveError) { Ziperu.extract(archive, @out, unsafe: :raise) }

      assert_kind_of Ziperu::Error, error
      assert_equal [["../escaped.txt", :outside]], reasons(error.findings)
      assert_match(%r{unsafe to extract: '\.\./escaped\.txt' outside}, error.message)
      assert_equal %w[out], extracted
    end
  end

  def test_unsafe_raise_lists_every_finding
    error = assert_raises(Ziperu::UnsafeArchiveError) do
      Ziperu::Tar.extract_all(hostile_tar, @out, unsafe: :raise, symlinks: :create)
    end
    assert_equal [["../escaped.txt", :outside], ["tty", :device], ["pipe", :device], ["hard", :hardlink_refused],
                  ["up", :symlink_refused]], reasons(error.findings)
    assert_match(/and 4 more/, error.message)
    assert_equal %w[out], extracted

    # A symlink that is only skipped is no reason to refuse.
    path = tar("links.tar", entry("a.txt", "a"), entry("ln", type: "2", link: "a.txt"))
    result = quietly { Ziperu::Tar.extract_all(path, @out, unsafe: :raise) }
    assert_equal [["ln", :symlink]], reasons(result.skipped)
    assert result.safe?
  end

  def test_unsafe_raise_through_an_io_that_seeks_leaves_it_usable
    File.open(tar, "rb") do |io|
      assert_raises(Ziperu::UnsafeArchiveError) { Ziperu::Tar.extract_all(io, @out, unsafe: :raise) }
      assert_equal %w[out], extracted
      assert_equal 0, io.tell
    end
    io = StringIO.new(tar_bytes(entry("a.txt", "a")))
    assert Ziperu.extract(io, @out, unsafe: :raise).complete?
    assert_equal "a", File.read(File.join(@out, "a.txt"))
  end

  def test_unsafe_raise_from_a_pipe_stops_at_the_entry
    bytes = tar_bytes(entry("first.txt", "1"), entry("../escaped.txt", "evil"), entry("last.txt", "3"))
    piped(bytes) do |io|
      error = assert_raises(Ziperu::UnsafeArchiveError) do
        quietly { Ziperu.extract(io, @out, unsafe: :raise) }
      end
      assert_equal [["../escaped.txt", :outside]], reasons(error.findings)
    end
    # It cannot be read twice: what came first is there, the rest is not.
    assert_equal %w[out out/first.txt], extracted
  end

  def test_unsafe_raise_on_a_zip_from_a_pipe_writes_nothing
    piped(File.binread(zip)) do |io|
      assert_raises(Ziperu::UnsafeArchiveError) { Ziperu.extract(io, @out, unsafe: :raise) }
    end
    assert_equal %w[out], extracted
  end

  def test_unsafe_raise_minds_a_link_already_on_disk
    elsewhere = File.join(@tmp, "elsewhere")
    Dir.mkdir(elsewhere)
    begin
      File.symlink(elsewhere, File.join(@out, "dir"))
    rescue NotImplementedError, Errno::EACCES, Errno::EPERM
      skip "no symlinks here"
    end
    [zip("clean.zip", "dir/b.txt" => "b"), tar("clean.tar", entry("dir/b.txt", "b"))].each do |archive|
      error = assert_raises(Ziperu::UnsafeArchiveError) { Ziperu.extract(archive, @out, unsafe: :raise) }
      assert_equal [["dir/b.txt", :through_link]], reasons(error.findings)
      assert_empty Dir.children(elsewhere)
    end
  end

  def test_unsafe_takes_skip_or_raise
    [zip, tar].each do |archive|
      error = assert_raises(ArgumentError) { Ziperu.extract(archive, @out, unsafe: :ignore) }
      assert_match(/unsafe: takes :skip or :raise/, error.message)
    end
    Ziperu::File.open(zip) { |zf| assert_raises(ArgumentError) { zf.extract_all(@out, unsafe: true) } }
  end

  def test_unsafe_raise_on_an_open_zip
    Ziperu::File.open(zip) do |zf|
      assert_raises(Ziperu::UnsafeArchiveError) { zf.extract_all(@out, unsafe: :raise) }
      assert_raises(Ziperu::UnsafeArchiveError) { zf.extract_all(@out, unsafe: :raise) { true } }
      assert_equal %w[out], extracted
      # Left out by the caller, it is no longer in the way.
      zf.extract_all(@out, unsafe: :raise, exclude: "../*")
      assert zf.last_extraction.complete?
    end
    assert_equal %w[out out/dir out/dir/b.txt out/ok.txt], extracted
  end

  # ---- the limits Ziperu.extract applies ----

  def bomb_zip
    path = File.join(@tmp, "bomb.zip")
    Ziperu::OutputStream.open(path) do |zos|
      zos.put_next_entry("zeros.bin")
      block = "\0" * (1 << 20)
      64.times { zos << block }
    end
    path
  end

  def bomb_tar
    path = File.join(@tmp, "bomb.tar.gz")
    Ziperu::Tar.create(path) { |tar| tar.add_data("zeros.bin", "\0" * (64 << 20)) }
    path
  end

  def test_extract_stops_a_bomb_without_being_asked
    [bomb_zip, bomb_tar].each do |bomb|
      assert_operator File.size(bomb), :<, 100_000
      error = assert_raises(Ziperu::LimitError) { Ziperu.extract(bomb, @out) }
      assert_match(/compression ratio/, error.message)
      refute_path_exists File.join(@out, "zeros.bin")
    end
  end

  def test_the_limits_can_be_changed_or_turned_off
    bomb = bomb_zip
    assert Ziperu.extract(bomb, @out, **Ziperu::Limits::NONE).complete?
    assert_equal 64 << 20, File.size(File.join(@out, "zeros.bin"))

    assert Ziperu.extract(bomb, @out, on_exists: :overwrite, max_compression_ratio: nil).complete?
    assert_raises(Ziperu::LimitError) { Ziperu.extract(bomb, @out, on_exists: :overwrite, max_entry_size: 1000) }
    # The other entry points are as they were: no limit unless one is set.
    Ziperu::File.open(bomb) { |zf| assert_equal 1, zf.size }
  end

  def test_a_limit_set_for_the_process_is_the_one_that_holds
    assert_nil Ziperu.max_compression_ratio
    Ziperu.max_compression_ratio = 10_000_000
    assert Ziperu.extract(bomb_zip, @out).complete?
    assert_equal({ max_entries: 10_000 }, Ziperu::Limits.for_untrusted({}).slice(:max_entries))
    refute Ziperu::Limits.for_untrusted({}).key?(:max_compression_ratio)
    assert_nil Ziperu::Limits.for_untrusted(max_entries: nil)[:max_entries]
  ensure
    Ziperu.max_compression_ratio = nil
  end

  # ---- audit ----

  def test_audit_of_a_clean_archive
    [zip("clean.zip", "a.txt" => "abc", "d/b.txt" => "de"),
     tar("clean.tar", entry("a.txt", "abc"), entry("d/b.txt", "de"))].each do |archive|
      audit = Ziperu.audit(archive)

      assert_kind_of Ziperu::Audit, audit
      assert audit.safe?
      assert_empty audit.findings
      assert_equal 2, audit.entries
      assert_equal 5, audit.total_size
      assert_match(/2 entries, 5 bytes, 0 findings/, audit.inspect)
    end
    assert_equal %w[out], extracted
    assert_equal %w[box clean.tar clean.zip], Dir.children(@tmp).sort
  end

  def test_audit_finds_what_an_extraction_would_refuse
    [zip, tar].each do |archive|
      audit = Ziperu.audit(archive)
      refute audit.safe?
      assert_equal [["../escaped.txt", :outside]], reasons(audit.findings)
      assert_equal audit.findings, audit.unsafe
      assert_nil audit.findings.first.detail
      assert_equal 3, audit.entries
    end

    audit = Ziperu.audit(hostile_tar)
    assert_equal :tar, audit.kind
    assert_equal [["../escaped.txt", :outside], ["tty", :device], ["pipe", :device], ["hard", :hardlink_refused],
                  ["up", :symlink_refused]], reasons(audit.findings)
    assert_equal 7, audit.entries
    assert_equal %w[out], extracted
    assert_empty Dir.glob(".ziperu-audit-*", File::FNM_DOTMATCH)
  end

  def test_audit_is_not_fooled_by_a_name_that_climbs_out_and_back
    # The audit resolves names against a directory that is not there. One
    # with a name an archive could know would let it leave and come back.
    names = ["../.ziperu-audit-nowhere/x", "../#{File.basename(Dir.pwd)}/.ziperu-audit-nowhere/x", "../out/x"]
    [zip("back.zip", names.to_h { |name| [name, "x"] }),
     tar("back.tar", *names.map { |name| entry(name, "x") })].each do |archive|
      audit = Ziperu.audit(archive)
      assert_equal names.map { |name| [name, :outside] }, reasons(audit.findings), archive
      refute_predicate audit, :safe?
    end
    refute_equal Ziperu::Audit.new(:zip).nowhere, Ziperu::Audit.new(:zip).nowhere
  end

  def test_audit_takes_the_limits_and_nothing_else
    error = assert_raises(ArgumentError) { Ziperu.audit(zip, symlinks: :create) }
    assert_match(/the limits and the rules only, not :symlinks/, error.message)
    assert_raises(ArgumentError) { Ziperu.audit(tar, write: true) }
    assert_equal 3, Ziperu.audit(zip, max_entries: 5).entries
  end

  def test_audit_reports_a_broken_limit_as_a_finding
    [bomb_zip, bomb_tar].each do |bomb|
      audit = Ziperu.audit(bomb)
      refute audit.safe?
      assert_equal [[nil, :limit]], reasons(audit.findings)
      assert_match(/compression ratio/, audit.findings.first.detail)
      assert_match(/\Alimit \(archive has/, audit.findings.first.to_s)

      assert Ziperu.audit(bomb, **Ziperu::Limits::NONE).safe?
    end
    audit = Ziperu.audit(zip, max_entries: 2)
    assert_match(/over the limit of 2/, audit.findings.first.detail)
  end

  def test_audit_notes_collisions_and_passwords_without_calling_them_unsafe
    path = File.join(@tmp, "notes.zip")
    Ziperu::OutputStream.open(path, encrypter: Ziperu::AESEncrypter.new("secret")) do |zos|
      zos.put_next_entry("locked.txt")
      zos << "x"
    end
    audit = Ziperu.audit(path)
    assert_equal [["locked.txt", :encrypted]], reasons(audit.findings)
    assert audit.safe?

    return unless Ziperu::RUNNING_ON_WINDOWS

    audit = Ziperu.audit(zip("case.zip", "a.txt" => "1", "A.TXT" => "2"))
    assert_equal [["A.TXT", :collision]], reasons(audit.findings)
    assert_equal "a.txt", audit.findings.first.detail
    assert audit.safe?
  end

  def test_audit_leaves_an_io_where_it_was
    [zip, tar].each do |archive|
      File.open(archive, "rb") do |io|
        io.seek(0)
        refute Ziperu.audit(io).safe?
        assert_equal 0, io.tell
        # And it can be extracted from afterwards.
        quietly { Ziperu.extract(io, @out, on_exists: :overwrite) }
      end
    end
    assert_path_exists File.join(@out, "ok.txt")

    piped(File.binread(tar)) { |io| assert_equal [["../escaped.txt", :outside]], reasons(Ziperu.audit(io).findings) }
    piped(File.binread(zip)) { |io| assert_equal [["../escaped.txt", :outside]], reasons(Ziperu.audit(io).findings) }
  end

  # ---- what a review of the first cut found ----

  def test_extract_returns_the_result_for_a_zip_in_an_io
    bytes = File.binread(zip)
    results = [quietly { File.open(zip, "rb") { |file| Ziperu.extract(file, File.join(@out, "1")) } },
               quietly { Ziperu.extract(StringIO.new(bytes), File.join(@out, "2")) },
               quietly { piped(bytes) { |pipe| Ziperu.extract(pipe, File.join(@out, "3")) } }]
    results.each do |result|
      assert_kind_of Ziperu::ExtractionResult, result
      assert_equal [["../escaped.txt", :outside]], reasons(result.skipped)
    end
  end

  def test_a_zip_in_an_io_that_is_refused_is_left_where_it_was
    io = StringIO.new("junk#{File.binread(zip)}")
    io.seek(4)
    assert_raises(Ziperu::UnsafeArchiveError) { Ziperu.extract(io, @out, unsafe: :raise) }
    assert_equal 4, io.tell
  end

  def test_a_refused_zip_says_why_in_its_last_extraction
    Ziperu::File.open(zip("clean.zip", "ok.txt" => "fine")) do |clean|
      clean.extract_all(@out)
      assert_predicate clean.last_extraction, :complete?
    end
    Ziperu::File.open(zip) do |zf|
      assert_raises(Ziperu::UnsafeArchiveError) { zf.extract_all(File.join(@out, "x"), unsafe: :raise) }
      assert_equal [["../escaped.txt", :outside]], reasons(zf.last_extraction.skipped)
      refute_predicate zf.last_extraction, :safe?
    end
  end

  def test_unsafe_raise_minds_a_link_the_archive_itself_makes
    # `under` is a link the archive makes, and `under/deep` goes through
    # it: found only once the first is on disk, unless it is foreseen.
    archive = tar("nested.tar", entry("real/", type: "5"), entry("ok.txt", "fine"),
                  entry("under", type: "2", link: "real"), entry("under/deep", type: "2", link: "../ok.txt"))
    error = assert_raises(Ziperu::UnsafeArchiveError) do
      Ziperu.extract(archive, @out, unsafe: :raise, symlinks: :create)
    end
    assert_equal [["under/deep", :through_link]], reasons(error.findings)
    assert_empty Dir.children(@out), "refused before anything was written"
  end

  def test_unsafe_raise_minds_a_link_a_zip_itself_makes
    src = File.join(@tmp, "src")
    FileUtils.mkdir_p(File.join(src, "real"))
    begin
      File.symlink("real", File.join(src, "under"))
      File.symlink("../ok.txt", File.join(src, "deep"))
    rescue NotImplementedError, Errno::EACCES, Errno::EPERM
      skip "no symlinks here"
    end
    archive = File.join(@tmp, "nested.zip")
    Ziperu::File.open(archive, create: true) do |zf|
      zf.get_output_stream("ok.txt") { |io| io << "fine" }
      zf.add("under", File.join(src, "under"))
      zf.add("under/deep", File.join(src, "deep"))
    end
    error = assert_raises(Ziperu::UnsafeArchiveError) do
      Ziperu.extract(archive, @out, unsafe: :raise, symlinks: :create)
    end
    assert_equal [["under/deep", :through_link]], reasons(error.findings)
    assert_empty Dir.children(@out)
    # What the run without `unsafe: :raise` then does is the same thing.
    result = quietly { Ziperu.extract(archive, @out, symlinks: :create) }
    assert_equal [["under/deep", :through_link]], reasons(result.skipped)
  end

  def test_a_hard_link_to_an_entry_left_out_on_request_is_not_unsafe
    archive = tar("links.tar", entry("kept.txt", "new"), entry("skipped.log", "log"),
                  entry("to-kept", type: "1", link: "kept.txt"), entry("to-log", type: "1", link: "skipped.log"))
    File.write(File.join(@out, "kept.txt"), "mine")
    how = { on_exists: :skip, exclude: "*.log" }
    # Nothing here is the archive's doing: the run with `unsafe: :raise`
    # goes through, and says the same as the run without.
    [how, how.merge(unsafe: :raise)].each do |options|
      result = quietly { Ziperu.extract(archive, @out, **options) }
      assert_equal [["to-kept", :target_left_out], ["to-log", :target_left_out]], reasons(result.skipped)
      assert_predicate result, :safe?
      refute_predicate result, :complete?
      assert_equal "mine", File.read(File.join(@out, "kept.txt"))
      assert_equal %w[kept.txt], Dir.children(@out)
    end
  end

  def test_entries_counts_the_same_for_a_zip_and_a_tar
    entries = { "a.txt" => "a", "b.log" => "b", "dir/c.txt" => "c", "dir/d.log" => "d" }
    [zip("count.zip", entries), tar("count.tar", *entries.map { |name, data| entry(name, data) })].each do |archive|
      assert_equal 4, quietly { Ziperu.extract(archive, File.join(@out, "all#{File.extname(archive)}")) }.entries
      result = quietly { Ziperu.extract(archive, File.join(@out, "some#{File.extname(archive)}"), exclude: "*.log") }
      assert_equal 2, result.entries, archive
    end
  end

  def test_a_finding_prints_on_one_line_whatever_the_name
    binary = "caf\xE9\nINFO forged line\e[31m".b
    line = Ziperu::Finding.new(binary, :outside, "/tmp/\xFF/x".b).to_s
    assert_equal Encoding::UTF_8, line.encoding
    assert_predicate line, :valid_encoding?
    assert_equal "'caf?\\x0AINFO forged line\\x1B[31m' outside (/tmp/?/x)", line
    long = Ziperu::Finding.new("n" * 5000, :symlink).to_s
    assert_operator long.length, :<, 250
    assert_equal "'ok.txt' symlink refused (it points outside the destination)",
                 Ziperu::Finding.new("ok.txt", :symlink_refused, "it points outside the destination").to_s
    # And so the error that quotes one can always be logged.
    error = Ziperu::UnsafeArchiveError.new([Ziperu::Finding.new(binary, :outside)])
    assert_predicate error.message, :valid_encoding?
    refute_includes error.message, "\n"
  end

  def test_the_error_can_be_raised_like_any_other
    error = assert_raises(Ziperu::UnsafeArchiveError) { raise Ziperu::UnsafeArchiveError }
    assert_empty error.findings
    assert_equal "archive is unsafe to extract", Ziperu::UnsafeArchiveError.new([]).message
    error = assert_raises(Ziperu::UnsafeArchiveError) { raise Ziperu::UnsafeArchiveError, "no thanks" }
    assert_equal "no thanks", error.message
    assert_empty error.findings
    findings = [Ziperu::Finding.new("a", :device), Ziperu::Finding.new("b", :outside)]
    assert_equal "archive is unsafe to extract: 'a' device (and 1 more)", Ziperu::UnsafeArchiveError.new(findings).message
  end

  def test_a_name_that_is_not_text_under_a_destination_that_is_not_ascii
    out = File.join(@tmp, "résumé")
    Dir.mkdir(out)
    name = "caf\xE9.txt".b
    archive = zip("latin1.zip", name => "x")
    Ziperu::File.open(archive) do |zf|
      # Planned, and extracted or refused by the system: never an
      # encoding error from joining the two.
      assert_equal 1, zf.extraction_plan(out).size
      begin
        quietly { zf.extract_all(out) }
        assert_equal 1, Dir.children(out).size
      rescue SystemCallError, ArgumentError
        assert_empty Dir.children(out)
      end
    end
  end

  def test_windows_device_names_are_not_files
    names = ["NUL", "sub/con.txt", "ok.txt"]
    archives = [zip("dev.zip", names.to_h { |name| [name, "x"] }),
                tar("dev.tar", *names.map { |name| entry(name, "x") })]
    archives.each do |archive|
      result = quietly { Ziperu.extract(archive, File.join(@out, File.extname(archive))) }
      if Ziperu::RUNNING_ON_WINDOWS
        assert_equal [["NUL", :outside], ["sub/con.txt", :outside]], reasons(result.skipped), archive
        refute_predicate Ziperu.audit(archive), :safe?
      else
        assert_predicate result, :complete?
      end
    end
    refute Ziperu::IOExtras.windows_device_name?("null/con1/COM0/xNUL/a.nul")
    assert Ziperu::IOExtras.windows_device_name?("a/Lpt1 .x")
  end

  def test_audit_of_what_is_not_an_archive_raises
    path = File.join(@tmp, "notes.txt")
    File.write(path, "not an archive at all, only some text" * 20)
    assert_raises(Ziperu::Error) { Ziperu.audit(path) }
  end

  def test_an_absolute_name_and_a_colon
    audit = Ziperu.audit(tar("abs.tar", entry("/etc/passwd", "x"), entry("a:b.txt", "y")))
    # A tar archive's leading slash is dropped, as tar does: the name
    # then lands inside. The colon is a stream or a drive on Windows.
    expected = Ziperu::RUNNING_ON_WINDOWS ? [["a:b.txt", :outside]] : []
    assert_equal expected, reasons(audit.findings)
  end
end
