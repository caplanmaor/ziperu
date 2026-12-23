# frozen_string_literal: true

require_relative "test_helper"
require "open3"

# The native types know their Ruby classes from the moment the extension
# is loaded. Finding one later is a call into Ruby, which an exception
# raised from another thread can land in; the native side does not expect
# that call to fail, and the process would abort.
class NativeClassesTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)

  def test_no_class_is_looked_up_after_the_extension_has_loaded
    # In a Ruby of its own, where nothing has made a native object yet.
    # A lookup from here on fails, as one that was interrupted would.
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", <<~RUBY)
      require "ziperu"
      require "stringio"
      require "tmpdir"

      class << Object
        def const_get(*args)
          raise "a class was looked up late: \#{args.first}" if equal?(Object)

          super
        end
      end

      Dir.mktmpdir do |dir|
        zip = File.join(dir, "a.zip")
        Ziperu::OutputStream.open(zip) do |zos|
          zos.put_next_entry("a.txt")
          zos << "zip"
        end
        seen = [Ziperu::File.open(zip) { |zf| zf.get_input_stream("a.txt", &:read) }]

        pipe_r, pipe_w = IO.pipe
        pipe_w.binmode.write(File.binread(zip))
        pipe_w.close
        Ziperu::InputStream.open(pipe_r) do |zis|
          zis.get_next_entry
          seen << zis.read
        end

        tar = File.join(dir, "a.tar")
        Ziperu::Tar.create(tar) { |t| t.add_data("a.txt", "tar") }
        Ziperu::Tar.foreach(tar) { |entry| seen << entry.read }
        print seen.inspect
      end
    RUBY
    assert status.success?, err
    assert_equal %w[zip zip tar].inspect, out
  end
end
