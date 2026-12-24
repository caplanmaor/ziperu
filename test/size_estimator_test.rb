# frozen_string_literal: true

require_relative "test_helper"
require "stringio"
require "ziperu/rails_streaming"

# OutputStream.estimated_size against what the stream writer really emits,
# and the Rails streaming helper.
class SizeEstimatorTest < Minitest::Test
  include TestHelper

  class Sink
    attr_reader :bytes

    def initialize
      @bytes = 0
    end

    def write(d)
      @bytes += d.bytesize
    end
  end

  def stream(&block)
    sink = Sink.new
    Ziperu::OutputStream.write_buffer(sink, &block)
    sink.bytes
  end

  def stored(zos, name, data)
    zos.put_next_entry(Ziperu::Entry.new("", name, size: data.bytesize, compression_method: Ziperu::Entry::STORED))
    zos.write(data)
  end

  def test_stored_entries_directories_and_a_comment_to_the_byte
    data = { "a.txt" => "alpha" * 100, "dir/ünï.bin" => Random.new(1).bytes(70_000), "empty" => "" }
    estimate = Ziperu::OutputStream.estimated_size do |e|
      data.each { |n, d| e.add_stored(n, d.bytesize) }
      e.add_directory("dir/")
      e.comment("made by ziperu")
    end
    actual = stream do |zos|
      data.each { |n, d| stored(zos, n, d) }
      zos.put_next_entry("dir/")
      zos.comment = "made by ziperu"
    end
    assert_equal actual, estimate
  end

  def test_deflated_entries_with_a_known_compressed_size
    data = "compress me " * 1000
    # The compressed size from one run is what the estimate needs.
    once = Ziperu::OutputStream.write_buffer do |z|
      z.put_next_entry("d.txt")
      z.write(data)
    end.string
    csize = Ziperu::File.open_buffer(once).get_entry("d.txt").compressed_size
    estimate = Ziperu::OutputStream.estimated_size { |e| e.add_deflated("d.txt", compressed_size: csize, size: data.bytesize) }
    actual = stream do |zos|
      zos.put_next_entry(Ziperu::Entry.new("", "d.txt", size: data.bytesize))
      zos.write(data)
    end
    assert_equal actual, estimate
  end

  def test_more_than_65535_entries_need_the_zip64_end_records
    n = 70_000
    estimate = Ziperu::OutputStream.estimated_size { |e| n.times { |i| e.add_stored("f#{i}", 1) } }
    actual = stream { |zos| n.times { |i| stored(zos, "f#{i}", "x") } }
    assert_equal actual, estimate
  end

  def test_a_4_gib_entry_to_the_byte
    size = (1 << 32) + 5
    chunk = "\0" * (1 << 20)
    estimate = Ziperu::OutputStream.estimated_size do |e|
      e.add_stored("big.bin", size)
      e.add_directory("after/")
      e.add_stored("after.txt", 3)
    end
    actual = stream do |zos|
      zos.put_next_entry(Ziperu::Entry.new("", "big.bin", size: size, compression_method: Ziperu::Entry::STORED))
      left = size
      while left.positive?
        zos.write(left >= chunk.bytesize ? chunk : chunk.byteslice(0, left))
        left -= chunk.bytesize
      end
      # A directory past 4 GiB has a zip64 offset in its record too.
      zos.put_next_entry("after/")
      stored(zos, "after.txt", "abc")
    end
    assert_equal actual, estimate
  end

  def test_a_download_name_cannot_start_a_header_of_its_own
    header = Ziperu::RailsStreaming.send(:content_disposition, "a\r\nSet-Cookie: x=1\n\"q\".zip")
    refute_match(/[\r\n]/, header)
    assert_equal %(attachment; filename="a__Set-Cookie: x=1_q.zip"; ) +
                 "filename*=UTF-8''a%0D%0ASet-Cookie%3A%20x%3D1%0A%22q%22.zip", header
    # RFC 5987's attr-char goes as it is; everything else is encoded.
    plain = 'a!#$&+-.^_`|~b'
    assert_equal %(attachment; filename="#{plain}"; filename*=UTF-8''#{plain}),
                 Ziperu::RailsStreaming.send(:content_disposition, plain)
    assert_includes Ziperu::RailsStreaming.send(:content_disposition, "é (1).zip"), "filename*=UTF-8''%C3%A9%20%281%29.zip"
  end

  def test_bytes_written_counts_a_stream
    sink = Sink.new
    seen = []
    Ziperu::OutputStream.write_buffer(sink) do |zos|
      seen << zos.bytes_written
      stored(zos, "a", "x" * 1000)
      zos.put_next_entry("b")
      zos.write("y" * 100_000)
      seen << zos.bytes_written
    end
    assert_equal 0, seen.first
    assert_operator seen.last, :>, 1000
    assert_nil(Ziperu::OutputStream.write_buffer(StringIO.new) { |zos| @w = zos.bytes_written }.then { @w })
  end

  def test_rails_streaming_sets_headers_and_the_body
    controller = Class.new do
      include Ziperu::RailsStreaming

      attr_reader :response, :response_body

      def initialize
        @response = Struct.new(:headers).new({})
      end

      attr_writer :response_body
    end.new
    size = Ziperu::OutputStream.estimated_size { |e| e.add_stored("a.txt", 5) }
    controller.zip_stream("ré port.zip", size: size) { |zos| stored(zos, "a.txt", "hello") }
    h = controller.response.headers
    assert_equal "application/zip", h["content-type"]
    assert_equal size.to_s, h["content-length"]
    assert_equal "no", h["x-accel-buffering"]
    assert_equal %(attachment; filename="r_ port.zip"; filename*=UTF-8''r%C3%A9%20port.zip), h["content-disposition"]
    bytes = controller.response_body.to_a.join
    assert_equal size, bytes.bytesize
    Ziperu::File.open_buffer(bytes) { |zf| assert_equal "hello", zf.read("a.txt") }
    rack = Ziperu::RailsStreaming.headers("x.zip")
    refute rack.key?("content-length")
  end

  def test_zip64_always_is_counted_as_it_is_written
    data = { "a" => "x", "dir/b.bin" => Random.new(2).bytes(5000), "empty" => "" }
    [{ write_zip64_support: :always }, { write_zip64_support: :always, write_extended_timestamps: false },
     { write_zip64_support: false }, {}].each do |settings|
      estimate = Ziperu::OutputStream.estimated_size(**settings) do |e|
        data.each { |n, d| e.add_stored(n, d.bytesize) }
        e.add_directory("dir/")
      end
      sink = Sink.new
      Ziperu::OutputStream.write_buffer(sink, **settings) do |zos|
        data.each { |n, d| stored(zos, n, d) }
        zos.put_next_entry("dir/")
      end
      assert_equal sink.bytes, estimate, settings.inspect
    end
  end

  def test_zip64_always_with_a_deflated_entry
    data = "compress me " * 1000
    once = Ziperu::OutputStream.write_buffer do |z|
      z.put_next_entry("d.txt")
      z.write(data)
    end.string
    csize = Ziperu::File.open_buffer(once).get_entry("d.txt").compressed_size
    estimate = Ziperu::OutputStream.estimated_size(write_zip64_support: :always) do |e|
      e.add_deflated("d.txt", compressed_size: csize, size: data.bytesize)
    end
    sink = Sink.new
    Ziperu::OutputStream.write_buffer(sink, write_zip64_support: :always) do |zos|
      zos.put_next_entry(Ziperu::Entry.new("", "d.txt", size: data.bytesize))
      zos.write(data)
    end
    assert_equal sink.bytes, estimate
  end
end
