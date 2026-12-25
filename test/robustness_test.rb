# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"
require "stringio"

# What a review of the whole library found: an interrupt that crashed the
# process, edits that lost an entry, limits a stream got round, and a few
# smaller things. One test, at least, for each.
class RobustnessTest < Minitest::Test
  # Under GC stress every allocation collects, and the scale tests would
  # run for hours: they keep their shape and lose their size.
  STRESSED = ENV["GC_STRESS"] == "true"

  def setup
    @tmp = Dir.mktmpdir("ziperu-robust")
    @zip = File.join(@tmp, "a.zip")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def write_zip(path = @zip, entries = { "a.txt" => "A", "b.txt" => "B" })
    Ziperu::OutputStream.open(path) do |zos|
      entries.each do |name, data|
        zos.put_next_entry(name)
        zos << data
      end
    end
    path
  end

  def names(path = @zip)
    Ziperu::File.open(path) { |zf| zf.entries.map(&:name) }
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

  # ---- interrupts ----

  class Poke < StandardError
  end

  # An exception from another thread (a Timeout is one) that arrived as
  # the native code asked Ruby what was waiting was kept where the GC
  # could not see it, and raised later: by then it could be a freed
  # object, and the process crashed. It could also never be raised at all.
  def test_an_exception_from_another_thread_during_a_commit_is_raised_and_nothing_else
    count = STRESSED ? 200 : 12_000
    Ziperu::OutputStream.open(@zip) do |zos|
      count.times do |i|
        zos.put_next_entry("e/#{i}", nil, nil, Ziperu::Entry::STORED)
        zos << "x"
      end
    end
    rng = Random.new(7)
    outcomes = Hash.new(0)
    (STRESSED ? 3 : 20).times do |round|
      main = Thread.current
      zf = Ziperu::File.open(@zip)
      zf.comment = "round #{round}"
      sent = finished = false
      poker = Thread.new do
        sleep(rng.rand * 0.08)
        next if finished

        sent = true
        main.raise(Poke, "poke")
      end
      begin
        zf.commit
        finished = true
        poker.join
        # One sent as the commit ended is raised at the next chance.
        sleep 0.05 if sent
        outcomes[sent ? :lost : :not_sent] += 1
      rescue Poke
        outcomes[:raised] += 1
      ensure
        poker.join
        begin
          zf.close
        rescue Poke, StandardError
          nil
        end
      end
    end
    assert_equal 0, outcomes[:lost], outcomes.inspect
    # And the archive is whole, whichever commits went through.
    assert_equal count, Ziperu::File.open(@zip, &:size)
  end

  # ---- edits that lost an entry ----

  def test_add_over_an_entry_keeps_it_when_the_source_is_no_good
    write_zip
    Ziperu::File.open(@zip) do |zf|
      assert_raises(SystemCallError) { zf.add("a.txt", File.join(@tmp, "missing")) { true } }
      assert_equal "A", zf.read("a.txt")
      refute_predicate zf, :commit_required?
    end
    assert_equal %w[a.txt b.txt], names
  end

  def test_replace_keeps_the_entry_when_the_source_is_no_good
    write_zip
    Ziperu::File.open(@zip) do |zf|
      assert_raises(SystemCallError) { zf.replace("a.txt", File.join(@tmp, "missing")) }
      assert_raises(Errno::ENOENT) { zf.replace("nope.txt", @zip) }
      assert_equal "A", zf.read("a.txt")
    end
    assert_equal %w[a.txt b.txt], names
  end

  def test_add_over_an_entry_still_replaces_it
    write_zip
    File.write(File.join(@tmp, "new"), "NEW")
    Ziperu::File.open(@zip) do |zf|
      assert_raises(Ziperu::EntryExistsError) { zf.add("a.txt", File.join(@tmp, "new")) }
      zf.add("a.txt", File.join(@tmp, "new")) { true }
      zf.replace("b.txt", File.join(@tmp, "new"))
    end
    Ziperu::File.open(@zip) do |zf|
      assert_equal %w[a.txt b.txt], zf.entries.map(&:name)
      assert_equal %w[NEW NEW], [zf.read("a.txt"), zf.read("b.txt")]
    end
  end

  def test_a_stream_over_an_entry_added_from_disk_wins_on_every_thread_count
    File.write(File.join(@tmp, "d1"), "DISK ONE")
    File.write(File.join(@tmp, "d2"), "DISK TWO")
    [1, 4].each do |threads|
      path = File.join(@tmp, "t#{threads}.zip")
      Ziperu::File.open(path, create: true, threads: threads) do |zf|
        first = zf.add("d1.txt", File.join(@tmp, "d1"))
        zf.add("d2.txt", File.join(@tmp, "d2"))
        zf.get_output_stream(first) { |io| io.write("STREAMED") }
      end
      Ziperu::File.open(path) do |zf|
        assert_equal "STREAMED", zf.read("d1.txt"), "threads: #{threads}"
        assert_equal "DISK TWO", zf.read("d2.txt")
      end
    end
  end

  def test_compression_method_set_on_an_entry_read_from_the_archive_is_written
    write_zip(@zip, "a.txt" => "compress me " * 500)
    Ziperu::File.open(@zip) do |zf|
      assert_equal Ziperu::Entry::DEFLATED, zf.get_entry("a.txt").compression_method
      zf.get_entry("a.txt").compression_method = Ziperu::Entry::STORED
    end
    Ziperu::File.open(@zip) do |zf|
      entry = zf.get_entry("a.txt")
      assert_equal Ziperu::Entry::STORED, entry.compression_method
      assert_equal entry.size, entry.compressed_size
      assert_equal "compress me " * 500, zf.read("a.txt")
    end
  end

  # ---- the output stream ----

  def test_an_entry_that_cannot_be_begun_ends_the_one_before
    sink = StringIO.new
    Ziperu::OutputStream.write_buffer(sink) do |zos|
      zos.put_next_entry("first.txt")
      zos << "first"
      assert_raises(Ziperu::EntryNameError) { zos.put_next_entry("/absolute") }
      # What comes now was meant for the entry that never was.
      assert_raises(IOError) { zos << "stray" }
      assert_raises(Ziperu::EntryExistsError) { zos.put_next_entry("first.txt") }
      assert_raises(IOError) { zos << "stray" }
      zos.put_next_entry("second.txt")
      zos << "second"
    end
    Ziperu::File.open_buffer(StringIO.new(sink.string)) do |zf|
      assert_equal %w[first.txt second.txt], zf.entries.map(&:name)
      assert_equal %w[first second], [zf.read("first.txt"), zf.read("second.txt")]
    end
  end

  def test_a_name_is_measured_in_bytes
    long = "é" * 40_000 # 80,000 bytes, where a name may have 65,535
    assert_raises(Ziperu::EntryNameError) { Ziperu::Entry.new("", long) }
    write_zip
    Ziperu::File.open(@zip) do |zf|
      assert_raises(Ziperu::EntryNameError) { zf.rename("a.txt", long) }
      assert_equal "A", zf.read("a.txt")
    end
    assert_equal ("é" * 30_000), Ziperu::Entry.new("", "é" * 30_000).name
  end

  # ---- the entry set ----

  def test_entries_keep_their_place_through_replacing_and_removing
    set = Ziperu::EntrySet.new
    entries = %w[a b c d e].map { |name| Ziperu::Entry.new("", name) }
    entries.each { |entry| set << entry }
    again = Ziperu::Entry.new("", "c")
    set << again
    assert_equal %w[a b c d e], set.entries.map(&:name)
    assert_same again, set.entries[2]
    set.delete(entries[1])
    set.delete(entries[3])
    assert_equal 3, set.size
    assert_equal %w[a c e], set.entries.map(&:name)
    late = Ziperu::Entry.new("", "b")
    set << late
    first = Ziperu::Entry.new("", "a")
    set << first
    assert_equal %w[a c e b], set.entries.map(&:name)
    assert_same first, set.entries[0]
    assert_equal %w[a c e b], set.dup.entries.map(&:name)
    set.delete(late)
    set.delete(again)
    assert_equal %w[a e], set.map(&:name)
    assert_nil set.find_entry("c")
  end

  def test_replacing_and_removing_many_entries_is_not_quadratic
    count = STRESSED ? 500 : 30_000
    set = Ziperu::EntrySet.new
    entries = Array.new(count) { |i| Ziperu::Entry.new("", "e/#{i}") }
    entries.each { |entry| set << entry }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # From the far end, where a search of the list from its front cost the
    # most: this took most of a minute.
    entries.reverse_each { |entry| set << Ziperu::Entry.new("", entry.name) }
    assert_equal entries.map(&:name), set.entries.map(&:name)
    set.entries.reverse_each { |entry| set.delete(entry) }
    assert_equal 0, set.size
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator took, :<, 10, "#{count} entries replaced and removed in #{took.round(1)}s" unless STRESSED
  end

  # ---- a zip read from a pipe ----

  # Anything but Stored and Deflated is decoded whole inside the native
  # reader before the caller sees it: a kilobyte of bzip2 came to
  # gigabytes in memory before a limit was looked at.
  def test_a_streamed_entry_decoded_whole_is_held_to_the_limits_first
    path = File.join(@tmp, "bz.zip")
    block = "\0" * (1 << 20)
    Ziperu::OutputStream.open(path) do |zos|
      zos.put_next_entry("zeros", nil, nil, Ziperu::Entry::BZIP2)
      (STRESSED ? 4 : 48).times { zos << block }
    end
    bytes = File.binread(path)
    assert_operator bytes.bytesize, :<, 4096
    read = lambda do |**limits|
      piped(bytes) do |pipe|
        Ziperu::InputStream.open(pipe, streaming: true, **limits) do |is|
          is.get_next_entry
          is.read(10)
        end
      end
    end
    assert_equal "\0" * 10, read.call
    error = assert_raises(Ziperu::LimitError) { read.call(max_entry_size: 1 << 20) }
    assert_match(/an entry with a size of \d+, over the limit of 1048576/, error.message)
    error = assert_raises(Ziperu::LimitError) { read.call(max_compression_ratio: 100) }
    assert_match(/compression ratio/, error.message)
    assert_equal "\0" * 10, read.call(max_entry_size: 64 << 20, max_compression_ratio: 10_000_000)
  end

  # An IO read forward only, which counts what was asked of it.
  class Counting
    attr_reader :taken

    def initialize(bytes)
      @io = StringIO.new(bytes)
      @taken = 0
    end

    def read(length = nil, buffer = nil)
      data = buffer ? @io.read(length, buffer) : @io.read(length)
      @taken += data.bytesize if data
      data
    end
  end

  METHODS = { bzip2: Ziperu::Entry::BZIP2, zstd: Ziperu::Entry::ZSTD, xz: Ziperu::Entry::XZ }.freeze

  def streamed(entries, method)
    path = File.join(@tmp, "streamed-#{method}.zip")
    Ziperu::OutputStream.open(path) do |zos|
      entries.each do |name, data|
        zos.put_next_entry(name, nil, nil, method)
        zos << data
      end
    end
    File.binread(path)
  end

  def test_streamed_bzip2_zstd_and_xz_entries_are_decoded_as_they_are_read
    noise = Random.new(7).bytes(STRESSED ? 300_000 : 6_000_000)
    entries = { "noise.bin" => noise, "empty" => "", "text.txt" => "some text\n" * 5000, "last" => "the end" }
    METHODS.each do |label, method|
      bytes = streamed(entries, method)
      io = Counting.new(bytes)
      seen = {}
      Ziperu::InputStream.open(io, streaming: true) do |is|
        entry = is.get_next_entry
        assert_equal "noise.bin", entry.name
        assert_equal noise.byteslice(0, 100), is.read(100)
        # The entry cannot be compressed, so a decoder that had read it
        # whole would have taken all of it from the IO by now. Not asked
        # of the small entry a stressed run has: that is one bzip2 block,
        # which is read whole before any of it can be given.
        assert_operator io.taken, :<, noise.bytesize / 2, "#{label} is read as it is needed" unless STRESSED
        rest = +"".b
        while (chunk = is.read(65_536))
          rest << chunk
        end
        assert_equal noise.byteslice(100..), rest, label
        while (entry = is.get_next_entry)
          seen[entry.name] = is.read
        end
      end
      assert_equal entries.except("noise.bin"), seen, label
    end
  end

  def test_a_streamed_entry_left_unread_is_passed_by
    entries = { "one" => Random.new(1).bytes(200_000), "two" => "second", "three" => "x" * 100_000, "four" => "last" }
    METHODS.each do |label, method|
      bytes = streamed(entries, method)
      names = []
      got = nil
      piped(bytes) do |pipe|
        Ziperu::InputStream.open(pipe, streaming: true) do |is|
          while (entry = is.get_next_entry)
            names << entry.name
            is.read(3) if entry.name == "three"
            got = is.read if entry.name == "four"
          end
        end
      end
      assert_equal entries.keys, names, label
      assert_equal "last", got, label
    end
  end

  def test_a_streamed_entry_that_is_damaged_or_cut_short_is_an_error
    data = Random.new(2).bytes(100_000)
    METHODS.each do |label, method|
      bytes = streamed({ "data.bin" => data, "after" => "after" }, method)
      read = lambda do |archive|
        piped(archive) do |pipe|
          Ziperu::InputStream.open(pipe, streaming: true) do |is|
            is.get_next_entry
            is.read
          end
        end
      end
      assert_equal data, read.call(bytes), label
      damaged = bytes.dup
      damaged.setbyte(50_000, damaged.getbyte(50_000) ^ 0xff)
      assert_raises(Ziperu::Error, label.to_s) { read.call(damaged) }
      assert_raises(Ziperu::Error, label.to_s) { read.call(bytes.byteslice(0, 60_000)) }
    end
  end

  def test_a_streamed_entry_decoded_as_it_is_read_is_held_to_the_limits
    block = "\0" * (1 << 20)
    METHODS.each do |label, method|
      path = File.join(@tmp, "bomb-#{label}.zip")
      Ziperu::OutputStream.open(path) do |zos|
        zos.put_next_entry("zeros", nil, nil, method)
        (STRESSED ? 4 : 32).times { zos << block }
      end
      bytes = File.binread(path)
      read = lambda do |**limits|
        piped(bytes) do |pipe|
          Ziperu::InputStream.open(pipe, streaming: true, **limits) do |is|
            is.get_next_entry
            total = 0
            while (chunk = is.read(1 << 16))
              total += chunk.bytesize
            end
            total
          end
        end
      end
      assert_equal (STRESSED ? 4 : 32) << 20, read.call, label
      assert_raises(Ziperu::LimitError, label.to_s) { read.call(max_entry_size: 1 << 20) }
      assert_raises(Ziperu::LimitError, label.to_s) { read.call(max_compression_ratio: 100) }
    end
  end

  def test_reading_every_entry_of_an_archive_with_duplicate_names_is_not_quadratic
    count = STRESSED ? 300 : 6000
    sink = StringIO.new
    Ziperu::OutputStream.write_buffer(sink) do |zos|
      count.times do |i|
        zos.put_next_entry(format("n%05d.txt", i))
        zos << "entry #{i}"
      end
    end
    path = File.join(@tmp, "dup.zip")
    # The writer refuses a name twice, so the names are made one afterwards.
    File.binwrite(path, sink.string.b.gsub(/n\d{5}\.txt/n, "same00.txt"))
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Ziperu::File.open(path) do |zf|
      assert_equal count, zf.entries.size
      zf.entries.each_with_index do |entry, i|
        assert_equal "entry #{i}", entry.get_input_stream(&:read)
      end
    end
    # Reading the listing again for each entry took minutes here.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, STRESSED ? 120 : 20
  end

  def test_a_streamed_entry_longer_than_its_descriptor_says_is_refused
    data = "streamed data, with its sizes after it. " * 200
    sink = StringIO.new
    Ziperu::OutputStream.write_buffer(NoSeek.new(sink)) do |zos|
      zos.put_next_entry("a.txt")
      zos << data
    end
    # Bytes, whatever encoding the StringIO gave its string (UTF-8 on
    # Ruby 3.1, where an index would count characters).
    bytes = sink.string.b
    at = bytes.rindex("PK\x07\x08".b)
    refute_nil at, "the entry has a data descriptor"
    # Signature, CRC, then the two sizes: eight bytes each for a zip64
    # entry, four each otherwise, with the central directory after them.
    wide = bytes[at + 16, 4] != "PK\x01\x02".b
    place, width, packing = wide ? [at + 16, 8, "Q<"] : [at + 12, 4, "V"]
    assert_equal data.bytesize, bytes[place, width].unpack1(packing)
    read = lambda do |archive|
      piped(archive) do |pipe|
        Ziperu::InputStream.open(pipe, streaming: true) do |is|
          is.get_next_entry
          is.read
        end
      end
    end
    assert_equal data, read.call(bytes)
    forged = bytes.dup
    forged[place, width] = [10].pack(packing)
    assert_raises(Ziperu::Error) { read.call(forged) }
  end

  # An IO that can only be written to, front to back.
  class NoSeek
    def initialize(io)
      @io = io
    end

    def write(data)
      @io.write(data)
    end

    def <<(data)
      @io << data
      self
    end

    def flush; end
  end
end
