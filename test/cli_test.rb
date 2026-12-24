# frozen_string_literal: true

require_relative "test_helper"
require "ziperu/cli"
require "tmpdir"
require "fileutils"
require "stringio"
require "json"
require "rbconfig"

# The `ziperu` command: what it prints and what it exits with.
class CLITest < Minitest::Test
  FILES = { "a.csv" => "1,2", "img.png" => "P", "../escaped.csv" => "evil" }.freeze

  def setup
    @tmp = Dir.mktmpdir("ziperu-cli")
    @out = File.join(@tmp, "box", "out")
    FileUtils.mkdir_p(File.dirname(@out))
    @hostile = zip("hostile.zip", FILES)
    @clean = zip("clean.zip", FILES.first(2).to_h)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def zip(name, entries)
    path = File.join(@tmp, name)
    Ziperu::OutputStream.open(path) do |zos|
      entries.each do |entry_name, data|
        zos.put_next_entry(entry_name)
        zos << data
      end
    end
    path
  end

  # `[exit status, standard output, standard error]`.
  def ziperu(*args, input: StringIO.new)
    out = StringIO.new
    err = StringIO.new
    status = Ziperu::CLI.run(args, out: out, err: err, input: input)
    [status, out.string, err.string]
  end

  def test_audit_says_what_is_unsafe_and_exits_with_it
    status, out, err = ziperu("audit", @hostile)
    assert_equal 1, status
    assert_equal "UNSAFE  '../escaped.csv' outside\nzip: 3 entries, 8 bytes: 1 unsafe\n", out
    assert_empty err
    assert_equal [0, "zip: 2 entries, 4 bytes: safe\n", ""], ziperu("audit", @clean)
  end

  def test_audit_takes_the_rules_and_prints_json
    status, out, = ziperu("audit", @clean, "--json", "--allow", ".csv,.txt", "--max-depth", "3", "--no-nested")
    assert_equal 1, status
    report = JSON.parse(out)
    assert_equal({ "kind" => "zip", "entries" => 2, "safe" => false, "total_size" => 4 }, report.except("findings"))
    assert_equal [{ "name" => "img.png", "reason" => "not_allowed", "detail" => ".png", "unsafe" => true }],
                 report["findings"]
    status, out, = ziperu("audit", @clean, "--json")
    assert_equal 0, status
    assert JSON.parse(out)["safe"]
  end

  def test_audit_reads_standard_input
    File.open(@hostile, "rb") do |file|
      assert_equal [1, "UNSAFE  '../escaped.csv' outside\nzip: 3 entries, 8 bytes: 1 unsafe\n", ""],
                   ziperu("audit", "-", input: file)
    end
    assert_equal 1, ziperu("audit", "-", input: StringIO.new(File.binread(@hostile))).first
  end

  def test_extract_writes_what_is_safe
    status, out, err = ziperu("extract", @hostile, @out)
    assert_equal 1, status
    assert_match(%r{\AUNSAFE  '\.\./escaped\.csv' outside \(.*\)\nzip: 3 entries into .*out: 1 unsafe\n\z}, out)
    assert_empty err, "the library's warnings are not printed twice"
    assert_equal %w[a.csv img.png], Dir.children(@out).sort
    assert_equal %w[out], Dir.children(File.dirname(@out))
    assert_equal 0, ziperu("extract", @clean, File.join(@tmp, "c")).first
  end

  def test_extract_strict_refuses_and_writes_nothing
    status, out, err = ziperu("extract", @hostile, @out, "--strict")
    assert_equal 1, status
    assert_empty out
    assert_match(%r{\Aziperu: archive is unsafe to extract: '\.\./escaped\.csv' outside}, err)
    refute_path_exists @out
  end

  def test_extract_takes_its_options
    assert_equal 0, ziperu("extract", @clean, @out).first
    assert_equal 2, ziperu("extract", @clean, @out).first, "a file is already there"
    assert_equal 0, ziperu("extract", @clean, @out, "--skip-existing").first
    assert_equal 0, ziperu("extract", @clean, @out, "--overwrite", "--exclude", "*.png", "--timeout", "30").first
    status, out, = ziperu("extract", @clean, File.join(@tmp, "d"), "--allow", ".csv", "--json")
    assert_equal 1, status
    assert_equal(["img.png"], JSON.parse(out)["findings"].map { |finding| finding["name"] })
    assert_equal %w[a.csv], Dir.children(File.join(@tmp, "d"))
  end

  def test_list_prints_the_files
    status, out, = ziperu("list", @hostile)
    assert_equal 1, status
    assert_equal "           3  a.csv\n           1  img.png\nUNSAFE  '../escaped.csv' outside\nzip: 3 entries: 1 unsafe\n", out
    status, out, = ziperu("list", @clean, "--json")
    assert_equal 0, status
    assert_equal [{ "name" => "a.csv", "size" => 3 }, { "name" => "img.png", "size" => 1 }], JSON.parse(out)["files"]
  end

  def test_a_bomb_is_unsafe_and_the_limits_can_be_chosen
    bomb = zip("bomb.zip", { "zeros.bin" => "\0" * (4 << 20) })
    status, out, = ziperu("audit", bomb)
    assert_equal 1, status
    assert_match(/UNSAFE  limit \(.*compression ratio/, out)
    assert_equal 0, ziperu("audit", bomb, "--limits", "none").first
    status, _, err = ziperu("extract", bomb, @out)
    assert_equal 1, status
    assert_match(/compression ratio/, err)
  end

  def test_what_cannot_be_done_exits_with_two
    status, out, err = ziperu("audit", File.join(@tmp, "missing.zip"))
    assert_equal [2, ""], [status, out]
    assert_match(/\Aziperu: No such file/, err)
    File.write(File.join(@tmp, "notes.txt"), "only some text, and not an archive" * 20)
    assert_equal 2, ziperu("audit", File.join(@tmp, "notes.txt")).first
    [["frob"], ["audit"], ["audit", @clean, "extra"], ["audit", @clean, "--limits", "bogus"],
     ["audit", @clean, "--max-depth", "0"], ["list", @clean, "--strict"]].each do |args|
      status, _, err = ziperu(*args)
      assert_equal 2, status, args.inspect
      assert_match(/\Aziperu: .*\nUsage: ziperu audit/m, err)
    end
    status, out, = ziperu("audit", File.join(@tmp, "missing.zip"), "--json")
    assert_equal 2, status
    assert_equal "Errno::ENOENT", JSON.parse(out)["error"]
  end

  def test_help_and_version
    assert_equal [0, "#{Ziperu::VERSION}\n", ""], ziperu("--version")
    status, out, = ziperu("--help")
    assert_equal 0, status
    assert_match(/Usage: ziperu audit ARCHIVE/, out)
    assert_match(/--allow LIST/, out)
    assert_equal 0, ziperu.first
  end

  def test_the_command_itself_runs
    exe = File.expand_path("../exe/ziperu", __dir__)
    out = IO.popen([RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", exe, "audit", @hostile], &:read)
    assert_equal 1, $?.exitstatus
    assert_equal "UNSAFE  '../escaped.csv' outside\nzip: 3 entries, 8 bytes: 1 unsafe\n", out.delete("\r")
    gemspec = Gem::Specification.load(File.expand_path("../ziperu.gemspec", __dir__))
    assert_equal ["ziperu"], gemspec.executables
    assert_includes gemspec.files, "exe/ziperu"
    assert_includes gemspec.files, "lib/ziperu/cli.rb"
  end
end
