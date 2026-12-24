# frozen_string_literal: true

# For $INPUT_RECORD_SEPARATOR, the line-separator default in gets and friends.
require 'English'

require_relative 'ioextras/fake_io'
require_relative 'ioextras/abstract_input_stream'
require_relative 'ioextras/abstract_output_stream'

module Ziperu
  # IO-like conveniences shared by the stream classes. Ported from rubyzip so
  # that `gets`, `readline`, `each_line` and friends behave identically.
  module IOExtras # :nodoc:
    CHUNK_SIZE = 32_768

    class << self
      # Whether `io` can be positioned: it answers `seek` and `tell` and a
      # no-op seek succeeds (a pipe or socket raises).
      def seekable?(io)
        return false unless io.respond_to?(:seek) && io.respond_to?(:tell)

        io.seek(0, ::IO::SEEK_CUR)
        true
      rescue SystemCallError, IOError, NotImplementedError
        false
      end

      # A path (a String, a Pathname, anything with `to_path` that is not
      # an IO), as opposed to an IO-like object.
      def path_like?(obj)
        obj.kind_of?(::String) ||
          (obj.respond_to?(:to_path) && !obj.respond_to?(:seek)) ||
          !obj.respond_to?(:read)
      end

      # The path a path-like object names.
      def path_of(obj)
        obj.respond_to?(:to_path) ? obj.to_path : obj.to_s
      end

      # Whether Windows would take `name`, a path below a destination,
      # for something other than a file there: with a colon it is a
      # stream of a file ("a.txt:x" writes into `a.txt`) or a drive.
      def windows_stream_name?(name)
        return false unless ::Ziperu::RUNNING_ON_WINDOWS

        name = name.to_s
        name.include?(':') || windows_device_name?(name)
      end

      WINDOWS_DEVICE = /\A(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9]|LPT[1-9]) *\z/in
      private_constant :WINDOWS_DEVICE

      # Whether a part of `name` is one of the names Windows keeps for
      # devices, in any directory and with any extension: opening
      # "NUL.txt" or "sub/con" there opens the device, not a file.
      def windows_device_name?(name)
        name.b.split(%r{[/\\]}n).any? { |part| WINDOWS_DEVICE.match?(part[/\A[^.]*/n]) }
      end

      # `name` below the directory `dest`. An entry name that is not
      # text (bytes in some other encoding) cannot be joined to a
      # directory with anything but ASCII in its own name: the bytes are
      # joined as they are, as the system will take them.
      def join_below(dest, name)
        ::File.join(dest, name)
      rescue ::Encoding::CompatibilityError
        ::File.join(dest.b, name.b).force_encoding(dest.encoding)
      end

      # A hidden name beside `path` for the file that will replace it, in
      # the same directory so that the rename is one step. `tag` tells
      # one from another. The name says which file it is for as far as
      # the 255 bytes a name may have allow.
      def staging_path(path, tag)
        dir, base = ::File.split(path)
        tail = ".ziperu-#{::Process.pid}-#{tag}"
        kept = base.byteslice(0, 254 - tail.bytesize).scrub('')
        ::File.join(dir, ".#{kept}#{tail}")
      end

      # Whether the native core can take `str` as a name or path: it wants
      # valid UTF-8.
      def native_text?(str)
        str.ascii_only? || (str.encoding == ::Encoding::UTF_8 && str.valid_encoding?)
      end

      # Puts an IO in binary mode when it has one (a StringIO does not).
      def binmode(io)
        io.binmode if io.respond_to?(:binmode)
        io
      end

      def copy_stream(ostream, istream)
        ostream.write(istream.read(CHUNK_SIZE, +'')) until istream.eof?
      end
    end
  end
end
