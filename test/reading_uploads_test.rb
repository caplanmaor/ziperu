# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "digest"

# `Ziperu.each_entry`, the rules for what an application will take
# (`allow:`, `max_depth:`, `max_name_length:`, `nested_archives:`) and
# `timeout:`, for a zip and for a tar archive alike.
class ReadingUploadsTest < Minitest::Test
  STAMP = Time.utc(2024, 1, 2, 3, 4, 5).to_i
  FILES = { "a.csv" => "1,2\n3,4\n", "docs/readme.txt" => "read me", "docs/deep/er/b.csv" => "5,6",
            "img.PNG" => "\x89PNG".b, "inner.zip" => "PK", "../escaped.csv" => "evil" }.freeze

  def setup
    @tmp = Dir.mktmpdir("ziperu-read")
    @out = File.join(@tmp, "box", "out")
    FileUtils.mkdir_p(@out)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def zip(name = "a.zip", entries = FILES, **options)
    path = File.join(@tmp, name)
    Ziperu::OutputStream.open(path, **options) do |zos|
      entries.each do |entry_name, data|
        zos.put_next_entry(entry_name)
        zos << data unless entry_name.end_with?("/")
      end
    end
    path
  end

  def entry(name, data = "", type: "0", link: "")
    fields = [name, "0000644", "0000000", "0000000", format("%011o", data.bytesize),
              format("%011o", STAMP), " " * 8, type, link, "ustar", "00", "", "", "", "", ""]
    header = fields.pack("a100a8a8a8a12a12a8a1a100a6a2a32a32a8a8a155") + ("\0" * 12)
    header[148, 8] = format("%06o\0 ", header.sum)
    header + data.b + ("\0" * (-data.bytesize % 512))
  end

  def tar(name = "a.tar", entries = FILES.map { |entry_name, data| entry(entry_name, data) })
    path = File.join(@tmp, name)
    File.binwrite(path, entries.join + ("\0" * 1024))
    path
  end

  def both
    [zip, tar]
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

  def reasons(findings)
    findings.map { |finding| [finding.name, finding.reason] }
  end

  def read_all(archive, **options)
    seen = {}
    result = Ziperu.each_entry(archive, **options) { |file| seen[file.name] = file.read }
    [seen, result]
  end

  GOOD = FILES.reject { |name, _| name.start_with?("..") }.transform_values(&:b).freeze

  # ---- each_entry ----

  def test_each_entry_yields_the_files_and_says_what_it_passed_over
    both.each do |archive|
      seen, result = read_all(archive)
      assert_equal GOOD, seen, archive
      assert_kind_of Ziperu::ExtractionResult, result
      assert_equal File.extname(archive).delete(".").to_sym, result.kind
      assert_equal [["../escaped.csv", :outside]], reasons(result.skipped)
      assert_nil result.skipped.first.detail
      assert_equal 6, result.entries
      refute_predicate result, :safe?
    end
    assert_equal %w[out], Dir.children(File.join(@tmp, "box")), "nothing was extracted"
  end

  def test_each_entry_from_an_io_and_from_a_pipe
    both.each do |archive|
      bytes = File.binread(archive)
      assert_equal GOOD, read_all(StringIO.new(bytes)).first
      assert_equal GOOD, piped(bytes) { |pipe| read_all(pipe) }.first
      File.open(archive, "rb") { |file| assert_equal GOOD, read_all(file).first }
    end
  end

  def test_each_entry_reads_a_compressed_tar
    path = File.join(@tmp, "a.tar.gz")
    Zlib::GzipWriter.open(path) { |gz| gz.write(File.binread(tar)) }
    assert_equal GOOD, read_all(path).first
  end

  def test_an_entry_is_read_in_pieces_and_only_within_its_block
    data = Random.new(3).bytes(300_000)
    [zip("big.zip", { "big.bin" => data }), tar("big.tar", [entry("big.bin", data)])].each do |archive|
      kept = nil
      Ziperu.each_entry(archive) do |file|
        kept = file
        assert_equal "big.bin", file.name
        assert_equal Encoding::UTF_8, file.name.encoding
        assert_equal data.bytesize, file.size
        assert_kind_of Time, file.mtime
        assert_equal data.byteslice(0, 10), file.read(10)
        digest = Digest::SHA256.new
        digest << data.byteslice(0, 10)
        pieces = file.each_chunk(4096).to_a
        assert_operator pieces.size, :>, 10
        pieces.each { |piece| digest << piece }
        assert_equal Digest::SHA256.hexdigest(data), digest.hexdigest
        assert_nil file.read(10)
        assert_equal "", file.read
      end
      assert_raises(IOError) { kept.read }
    end
  end

  def test_an_entry_not_read_is_passed_by
    both.each do |archive|
      names = []
      Ziperu.each_entry(archive) { |file| names << file.name }
      assert_equal GOOD.keys, names
    end
  end

  def test_each_entry_passes_over_links_devices_and_directories
    archive = tar("odd.tar", [entry("dir/", type: "5"), entry("dir/ok.txt", "fine"),
                              entry("link", type: "2", link: "dir/ok.txt"), entry("hard", type: "1", link: "dir/ok.txt"),
                              entry("tty", type: "3"), entry("pipe", type: "6")])
    seen, result = read_all(archive)
    assert_equal({ "dir/ok.txt" => "fine" }, seen)
    assert_equal [["link", :symlink], ["hard", :hardlink], ["tty", :device], ["pipe", :device]],
                 reasons(result.skipped)
    assert_equal [["tty", :device], ["pipe", :device]], reasons(result.unsafe)
    assert_equal 6, result.entries
  end

  def test_each_entry_and_an_encrypted_zip
    archive = zip("secret.zip", { "plain.txt" => "plain" })
    path = File.join(@tmp, "enc.zip")
    Ziperu::OutputStream.open(path, encrypter: Ziperu::AESEncrypter.new("secret")) do |zos|
      zos.put_next_entry("locked.txt")
      zos << "locked"
    end
    seen, result = read_all(path)
    assert_empty seen
    assert_equal [["locked.txt", :encrypted]], reasons(result.skipped)
    assert_predicate result, :safe?
    assert_equal({ "locked.txt" => "locked" }, read_all(path, password: "secret").first)
    assert_equal({ "plain.txt" => "plain" }, read_all(archive, password: "unused").first)
    assert_raises(ArgumentError) { read_all(tar, password: "secret") }
  end

  def test_each_entry_applies_the_upload_limits
    bomb = zip("bomb.zip", { "zeros.bin" => "\0" * (4 << 20) })
    assert_raises(Ziperu::LimitError) { read_all(bomb) }
    assert_equal 4 << 20, read_all(bomb, **Ziperu::Limits::NONE).first["zeros.bin"].bytesize
    assert_raises(Ziperu::LimitError) { read_all(zip, max_entries: 2) }
    assert_raises(Ziperu::LimitError) { read_all(tar, max_entries: 2) }
  end

  def test_each_entry_with_unsafe_raise_refuses_before_the_first_entry
    both.each do |archive|
      [archive, StringIO.new(File.binread(archive))].each do |input|
        seen = []
        error = assert_raises(Ziperu::UnsafeArchiveError) do
          Ziperu.each_entry(input, unsafe: :raise) { |file| seen << file.name }
        end
        assert_equal [["../escaped.csv", :outside]], reasons(error.findings)
        assert_empty seen, "refused before anything was yielded"
      end
    end
    # A tar archive from a pipe cannot be read twice: refused at the entry.
    seen = []
    piped(File.binread(tar)) do |pipe|
      assert_raises(Ziperu::UnsafeArchiveError) { Ziperu.each_entry(pipe, unsafe: :raise) { |file| seen << file.name } }
    end
    assert_equal GOOD.keys, seen
  end

  def test_each_entry_is_given_a_block_and_an_archive
    assert_raises(ArgumentError) { Ziperu.each_entry(zip) }
    assert_raises(ArgumentError) { Ziperu.each_entry(zip, unsafe: :maybe) { nil } }
    path = File.join(@tmp, "notes.txt")
    File.write(path, "not an archive at all, only some text" * 20)
    assert_raises(Ziperu::Error) { Ziperu.each_entry(path) { nil } }
  end

  # ---- the rules ----

  RULED_OUT = [["docs/readme.txt", :not_allowed], ["docs/deep/er/b.csv", :too_deep], ["inner.zip", :nested_archive],
               ["../escaped.csv", :outside]].freeze

  def rules
    { allow: [".csv", "*.png"], max_depth: 3, nested_archives: false }
  end

  def test_the_rules_hold_for_each_entry
    both.each do |archive|
      seen, result = read_all(archive, **rules)
      # An extension is matched in any case; a glob as it is written.
      assert_equal %w[a.csv], seen.keys, archive
      expected = RULED_OUT + [["img.PNG", :not_allowed]]
      assert_equal expected.sort, reasons(result.skipped).sort
      assert_equal result.skipped, result.unsafe
      assert_equal "4 levels, where 3 are allowed", result.skipped.find { |f| f.reason == :too_deep }.detail
      assert_equal ".txt", result.skipped.find { |f| f.name == "docs/readme.txt" }.detail
    end
  end

  def test_the_rules_hold_for_extract_and_audit
    both.each do |archive|
      out = File.join(@out, File.extname(archive))
      result = quietly { Ziperu.extract(archive, out, allow: [".csv", ".png"], max_depth: 3, nested_archives: false) }
      assert_equal RULED_OUT.sort, reasons(result.skipped).sort, archive
      assert_equal %w[a.csv img.PNG], Dir.glob("**/*", base: out).reject { |f| File.directory?(File.join(out, f)) }.sort
      audit = Ziperu.audit(archive, allow: [".csv", ".png"], max_depth: 3, nested_archives: false)
      assert_equal RULED_OUT.sort, reasons(audit.findings).sort
      refute_predicate audit, :safe?
    end
  end

  def test_an_entry_the_rules_turn_away_makes_the_archive_unsafe
    clean = GOOD.except("inner.zip")
    [zip("clean.zip", clean), tar("clean.tar", clean.map { |name, data| entry(name, data) })].each do |archive|
      assert_predicate Ziperu.audit(archive), :safe?
      out = File.join(@out, File.extname(archive))
      error = assert_raises(Ziperu::UnsafeArchiveError) do
        Ziperu.extract(archive, out, allow: %w[.csv .txt], unsafe: :raise)
      end
      assert_equal [["img.PNG", :not_allowed]], reasons(error.findings)
      refute_path_exists File.join(out, "a.csv"), "refused before anything was written"
      assert_predicate quietly { Ziperu.extract(archive, out, allow: %w[.csv .txt .png], unsafe: :raise) }, :complete?
    end
  end

  def test_the_rules_through_the_archive_classes
    Ziperu::File.open(zip) do |zf|
      plan = zf.extraction_plan(@out, max_name_length: 8)
      assert_equal(%w[docs/readme.txt docs/deep/er/b.csv inner.zip ../escaped.csv],
                   plan.reject(&:extract?).map { |item| item.entry.name })
      assert_equal :name_too_long, plan.find { |item| item.entry.name == "docs/readme.txt" }.status
      quietly { zf.extract_all(@out, max_name_length: 8) }
      assert_equal [["docs/readme.txt", :name_too_long], ["docs/deep/er/b.csv", :name_too_long],
                    ["inner.zip", :name_too_long], ["../escaped.csv", :name_too_long]].sort,
                   reasons(zf.last_extraction.skipped).sort
      assert_raises(ArgumentError) { zf.extract_all(@out, max_width: 3) }
      assert_raises(ArgumentError) { zf.extraction_plan(@out, allowed: %w[.csv]) }
    end
    result = quietly { Ziperu::Tar.extract_all(tar, File.join(@out, "t"), max_name_length: 8) }
    assert_equal [["docs/readme.txt", :name_too_long], ["docs/deep/er/b.csv", :name_too_long],
                  ["inner.zip", :name_too_long], ["../escaped.csv", :name_too_long]].sort,
                 reasons(result.skipped).sort
  end

  def test_what_the_rules_take
    rules = Ziperu::Rules.new(allow: [".csv", "reports/**/*.txt", /\Anotes\b/], max_depth: 4)
    assert_nil rules.violation("a.CSV", false)
    assert_nil rules.violation("reports/2024/q1/summary.txt", false)
    assert_nil rules.violation("notes", false)
    assert_equal [:not_allowed, ".txt"], rules.violation("summary.txt", false)
    assert_equal [:not_allowed, "no extension"], rules.violation("Makefile", false)
    assert_equal :too_deep, rules.violation("a/b/c/d/e.csv", false).first
    # A directory answers for how deep it is, not for what kind of file.
    assert_nil rules.violation("pictures/", true)
    assert_equal :too_deep, rules.violation("a/b/c/d/e/", true).first
    nested = Ziperu::Rules.new(nested_archives: false)
    %w[a.zip b.TAR.GZ c.tgz d.7z e.jar].each { |name| assert_equal :nested_archive, nested.violation(name, false).first }
    assert_nil nested.violation("zip.txt", false)
    assert_nil Ziperu::Rules.take!({ max_entries: 3 })
    assert_nil Ziperu::Rules.take!({ nested_archives: true })
    assert_raises(ArgumentError) { Ziperu::Rules.new(max_depth: 0) }
    assert_raises(ArgumentError) { Ziperu::Rules.new(allow: [:csv]) }
    assert_raises(ArgumentError) { Ziperu::Rules.new(nested_archives: :no) }
  end

  # ---- timeout ----

  def test_a_timeout_stops_the_work
    both.each do |archive|
      error = assert_raises(Ziperu::TimeoutError) { Ziperu.each_entry(archive, timeout: 0.05) { sleep 0.5 } }
      assert_match(/longer than the 0.05 seconds allowed/, error.message)
      assert_kind_of Ziperu::Error, error
      assert_equal GOOD, read_all(archive, timeout: 30).first
      assert_equal 6, Ziperu.audit(archive, timeout: 30).entries
      assert_kind_of(Ziperu::ExtractionResult,
                     quietly { Ziperu.extract(archive, File.join(@out, File.extname(archive)), timeout: 30) })
    end
    assert_raises(ArgumentError) { Ziperu.audit(zip, timeout: 0) }
    assert_raises(ArgumentError) { Ziperu.extract(zip, @out, timeout: "soon") }
  end

  def test_a_timeout_stops_a_long_extraction
    block = "\0" * (1 << 20)
    path = File.join(@tmp, "long.zip")
    Ziperu::OutputStream.open(path) do |zos|
      400.times do |i|
        zos.put_next_entry("f#{i}.bin", nil, nil, Ziperu::Entry::STORED)
        zos << block
      end
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Ziperu::TimeoutError) { Ziperu.extract(path, @out, timeout: 0.02) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    assert_operator Dir.children(@out).size, :<, 400
  end
end
