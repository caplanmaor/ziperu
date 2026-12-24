# frozen_string_literal: true

require 'optparse'
require 'json'

module Ziperu
  # The `ziperu` command: `audit`, `extract` and `list`, over
  # `Ziperu.audit`, `Ziperu.extract` and `Ziperu.each_entry`.
  #
  # It exits 0 when the archive is safe (and, for `extract`, when nothing
  # was left out for being unsafe), 1 when it is not, and 2 when it could
  # not be read or the command was not understood.
  class CLI # :nodoc:
    SAFE = 0
    UNSAFE = 1
    FAILED = 2

    USAGE = <<~TEXT
      Usage: ziperu audit ARCHIVE [options]         say what is unsafe in it, extracting nothing
             ziperu extract ARCHIVE [DIR] [options] extract it into DIR (default: .)
             ziperu list ARCHIVE [options]          list the files in it

      ARCHIVE is a zip or a tar archive (plain, gzip, zstd, xz or bzip2), or - for standard input.
      Exits 0 when the archive is safe, 1 when something in it is not, 2 on an error.
    TEXT

    LIMITS = { 'upload' => Limits::UPLOAD, 'strict' => Limits::STRICT, 'none' => Limits::NONE }.freeze

    def self.run(argv, out: $stdout, err: $stderr, input: $stdin)
      new(out, err, input).run(argv.dup)
    end

    def initialize(out, err, input)
      @out = out
      @err = err
      @input = input
      @options = {}
      @json = false
    end

    def run(argv)
      command = argv.shift
      case command
      when 'audit', 'extract', 'list' then run_command(command, argv)
      when '--version', '-v', 'version' then say(VERSION)
      when nil, '--help', '-h', 'help' then say(parser(nil).help)
      else usage_error("unknown command '#{command}'")
      end
    rescue OptionParser::ParseError, ::ArgumentError => e
      usage_error(e.message)
    rescue Error, SystemCallError, IOError => e
      failed(e)
    end

    private

    def say(text)
      @out.puts(text)
      SAFE
    end

    def usage_error(message)
      @err.puts("ziperu: #{message}")
      @err.puts(USAGE)
      FAILED
    end

    def failed(error)
      if @json
        @out.puts(JSON.generate(error: error.class.name, message: Finding.printable(error.message)))
      else
        @err.puts("ziperu: #{Finding.printable(error.message)}")
      end
      error.kind_of?(UnsafeArchiveError) || error.kind_of?(LimitError) ? UNSAFE : FAILED
    end

    def run_command(command, argv)
      rest = parser(command).parse(argv)
      archive = rest.shift or return usage_error("#{command} needs an archive")
      destination = rest.shift if command == 'extract'
      return usage_error("unexpected argument '#{rest.first}'") unless rest.empty?

      source = archive == '-' ? @input.binmode : archive
      __send__(command, source, *destination)
    end

    def parser(command)
      OptionParser.new do |o|
        o.banner = USAGE
        o.separator ''
        o.separator 'Options:'
        o.on('--allow LIST', Array, 'only these files: extensions (.csv,.png) or globs') { |v| @options[:allow] = v }
        o.on('--max-depth N', Integer, 'no entry more than N names deep') { |v| @options[:max_depth] = v }
        o.on('--max-name-length N', Integer, 'no name of more than N bytes') { |v| @options[:max_name_length] = v }
        o.on('--no-nested', 'no archives inside the archive') { @options[:nested_archives] = false }
        o.on('--limits NAME', LIMITS.keys, 'upload (the default), strict or none') { |v| @options.merge!(LIMITS[v]) }
        o.on('--timeout SECONDS', Float, 'give up after this long') { |v| @options[:timeout] = v }
        o.on('--json', 'print the result as JSON') { @json = true }
        extract_options(o) if command == 'extract'
        list_options(o) if command == 'list'
      end
    end

    def list_options(opts)
      opts.on('--password PASSWORD', 'for the encrypted entries of a zip') { |v| @options[:password] = v }
    end

    def extract_options(opts)
      opts.on('--strict', 'refuse the archive whole if anything in it is unsafe') { @options[:unsafe] = :raise }
      opts.on('--symlinks', 'create the symlinks that stay inside DIR') { @options[:symlinks] = :create }
      opts.on('--overwrite', 'replace files already there') { @options[:on_exists] = :overwrite }
      opts.on('--skip-existing', 'leave files already there alone') { @options[:on_exists] = :skip }
      opts.on('--exclude LIST', Array, 'leave out entries matching these globs') { |v| @options[:exclude] = v }
    end

    def audit(source)
      audit = Ziperu.audit(source, **@options)
      report(audit.kind, audit.entries, audit.findings, total_size: audit.total_size)
      audit.safe? ? SAFE : UNSAFE
    end

    def extract(source, destination = '.')
      result = quietly { Ziperu.extract(source, destination, **@options) }
      report(result.kind, result.entries, result.skipped, destination: destination)
      result.safe? ? SAFE : UNSAFE
    end

    def list(source)
      files = []
      result = Ziperu.each_entry(source, **@options) { |entry| files << [entry.name, entry.size] }
      if @json
        listed = files.map { |name, size| { name: name, size: size } }
        report(result.kind, result.entries, result.skipped, files: listed)
      else
        files.each { |name, size| @out.puts(format('%12d  %s', size, Finding.printable(name))) }
        report(result.kind, result.entries, result.skipped)
      end
      result.safe? ? SAFE : UNSAFE
    end

    # The library warns about each entry it leaves out; here the report
    # says the same, once.
    def quietly
      stderr = $stderr
      $stderr = ::StringIO.new
      yield
    ensure
      $stderr = stderr
    end

    def report(kind, entries, findings, **more)
      unsafe = findings.count(&:unsafe?)
      if @json
        @out.puts(JSON.generate({ kind: kind, entries: entries, safe: unsafe.zero?, **more,
                                  findings: findings.map { |finding| json_of(finding) } }))
        return
      end
      findings.each { |finding| @out.puts("#{finding.unsafe? ? 'UNSAFE' : 'note  '}  #{finding}") }
      verdict = unsafe.zero? ? 'safe' : "#{unsafe} unsafe"
      size = more[:total_size] ? ", #{more[:total_size]} bytes" : ''
      where = more[:destination] ? " into #{more[:destination]}" : ''
      @out.puts("#{kind}: #{entries} entries#{size}#{where}: #{verdict}")
    end

    def json_of(finding)
      { name: finding.name && Finding.printable(finding.name), reason: finding.reason,
        detail: finding.detail && Finding.printable(finding.detail), unsafe: finding.unsafe? }
    end
  end
end
