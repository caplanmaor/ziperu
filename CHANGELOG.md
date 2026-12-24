# Changelog

## 0.5.0 (2026-12-24)

Changed:

- `Ziperu.extract` applies the limits of `Ziperu::Limits::UPLOAD` when
  none are given: 10,000 entries, 2 GiB in all, 1 GiB an entry, a
  compression ratio of 1,000. An archive over them raises
  `Ziperu::LimitError`, where before it was extracted. What it is given
  is taken to be untrusted, and the limits were off unless asked for. A
  limit passed as a keyword or set as a `Ziperu.*` global takes its
  place, and `**Ziperu::Limits::NONE` turns them off. `Ziperu::File`,
  `Ziperu::Tar.extract_all` and the rest are as they were.
- `Ziperu.extract` and `Ziperu::Tar.extract_all` return a
  `Ziperu::ExtractionResult` where they returned nil.
- `Ziperu.extract` opens a zip at a path read-only.

Added:

- An extraction says what it left out. The result has `skipped`, a
  `Ziperu::Finding` (`name`, `reason`, `detail`) for each entry not
  extracted, with `complete?`, `safe?` and `unsafe` to ask about them.
  The reasons are `:outside`, `:through_link`, `:symlink_refused`,
  `:hardlink_refused` and `:device`, which are unsafe, and `:symlink`,
  `:link_failed`, `:target_left_out`, `:invalid_name` and `:oversize`,
  which are not.
  `Ziperu::File#last_extraction` holds it after an `extract_all`. The
  warnings are printed as before.
- `unsafe: :raise` on `Ziperu.extract`, `File#extract_all` and
  `Tar.extract_all` refuses an archive with an unsafe entry in it,
  raising `Ziperu::UnsafeArchiveError` (`findings` lists them). A zip,
  and a tar archive at a path or in an IO that seeks, is refused before
  anything is written; a tar archive from a pipe at the entry.
- `Ziperu.audit(path_or_io)` looks through a zip or a tar archive
  without extracting it and returns a `Ziperu::Audit`: `safe?`,
  `findings`, `entries`, `total_size`. On top of what an extraction
  would refuse it reports an archive over the limits (`:limit`), entries
  that land on one path (`:collision`) and entries that need a password
  (`:encrypted`). It answers for the archive wherever it might be
  extracted, so a symlink that points outside is a finding whether or
  not links would be made.

- `Ziperu.each_entry(path_or_io) { |entry| ... }` reads the files of a
  zip or a tar archive without extracting them, as untrusting as
  `Ziperu.extract`: it yields only regular files (`name`, `size`,
  `mtime`, `read`, `each_chunk`), passes over links, devices, names that
  would leave a directory and entries that need a password not given,
  applies `Ziperu::Limits::UPLOAD` unless told otherwise, and returns a
  `Ziperu::ExtractionResult` listing what it passed over. `unsafe:
  :raise` and `password:` are taken.
- Rules for what is wanted from an archive, on `Ziperu.extract`,
  `Ziperu.audit`, `Ziperu.each_entry`, `File#extract_all`,
  `File#extraction_plan` and `Tar.extract_all`: `allow:` (extensions,
  globs or Regexps), `max_depth:`, `max_name_length:` and
  `nested_archives: false`. An entry they turn away is left out with the
  reason `:not_allowed`, `:too_deep`, `:name_too_long` or
  `:nested_archive`, and counts as unsafe, so `unsafe: :raise` refuses
  the archive and `safe?` is false.
- `timeout:` on `Ziperu.extract`, `Ziperu.audit` and `Ziperu.each_entry`
  raises `Ziperu::TimeoutError` when the archive takes longer than that
  many seconds. What an extraction wrote by then stays.
- A `ziperu` command: `ziperu audit ARCHIVE`, `ziperu extract ARCHIVE
  [DIR]` and `ziperu list ARCHIVE`, with `--allow`, `--max-depth`,
  `--max-name-length`, `--no-nested`, `--limits`, `--timeout`, `--json`,
  and for `extract` `--strict`, `--symlinks`, `--overwrite`,
  `--skip-existing` and `--exclude`. `-` reads standard input. It exits
  0 when the archive is safe, 1 when something in it is not, and 2 on an
  error.
- A zip read from a pipe (`InputStream` with `streaming: true`) decodes
  bzip2, Zstandard and XZ entries as they are read, in the memory one
  buffer takes, where it read each whole into memory first.
- `Ziperu.extract`, `Ziperu.audit` and `Ziperu.each_entry` read a zip
  from an IO that seeks but has no `size` (standard input redirected
  from a file) by taking it into memory, as they do a pipe.

Fixed:

- Reading every entry of a zip that has several entries under one name
  read the archive's listing again for each of them: 6,000 such entries
  took a minute and a half, and now take half a second.
- An exception raised from another thread (a `Timeout`, `Thread#raise`)
  while a large archive was committed, read or extracted could crash
  the process with a segmentation fault, or never be raised at all. The
  native code kept the exception where the garbage collector could not
  see it and raised it later. It is now held safely, and work that has
  not begun is not begun once one is waiting.
- `File#add` with a block that allows replacing, and `File#replace`,
  removed the existing entry before looking at the new source: a source
  that was missing raised and left the archive without the entry, which
  the next commit made permanent. The entry now goes only once the new
  one is ready.
- With `threads:` above 1, an entry added from disk and then rewritten
  through `get_output_stream` was committed with the file's contents,
  not what was written to the stream.
- A zip read from a pipe (`InputStream` with `streaming: true`) decoded
  an entry in any method but Stored and Deflated, or an encrypted one,
  whole and in memory before `max_entry_size` or
  `max_compression_ratio` was looked at: 2 KB of bzip2 could take
  gigabytes. The entries still decoded whole (LZMA, Deflate64, PPMd and
  encrypted ones) are now held to both limits on their header, before
  they are read; the rest are held to them as their data comes.
- A streamed entry that came to more than its data descriptor says is
  refused, as one longer than its header says already was.
- After a `put_next_entry` that raised (a bad name, a name already in
  the stream), `<<` wrote into the entry before it. That entry is now
  closed, and a write raises `IOError` until the next entry is begun.
- `compression_method=` on an entry read from an archive was ignored
  when the archive was written back.
- A name is measured in bytes: one of more than 65,535 bytes but fewer
  characters was accepted and failed later, when the archive was written.
- Replacing or removing entries one by one searched the whole list each
  time: rewriting every entry of an archive of 40,000 took close to a
  minute, and now takes a fraction of a second.
- `RemoteIO` read the body of a redirect into memory, however long a
  server made it. No more than 64 KB of it is read now.
- The Rails streaming helper let a line break in the download's name
  into the `Content-Disposition` header, and percent-encoded the name
  with a broken pattern.
- On Windows, an entry named for a device (`NUL`, `con.txt`,
  `sub/COM1`) is left out as unsafe: opening such a name opens the
  device, not a file. `sanitize: :windows` still renames it.
- An entry whose name is not valid text, extracted under a destination
  whose own name is not ASCII, raised `Encoding::CompatibilityError`.
- `OutputStream.estimated_size` was 12 bytes short for a directory
  added past 4 GiB.
- `File#extraction_plan` called an entry with a colon in its name
  extractable on Windows, where `extract_all` leaves it out as unsafe.

## 0.4.2 (2026-12-23)

Fixed:

- An exception raised from another thread (a `Timeout`, `Thread#raise`)
  that arrived just as a process made its first archive, entry reader or
  writer aborted the process with a `fatal` error, where it should have
  been raised as any other. The native types found their Ruby classes on
  first use, with a call the exception could land in; they now do so
  when the extension is loaded. Found by the nightly GC-stress run.

## 0.4.1 (2026-12-06)

Fixed:

- An archive opened with `write: false` could still be rewritten: a
  setter on one of its entries (`entry.comment = ...`, `name=`, `time=`
  and the rest) marked it changed, and closing the archive wrote it out.
  Those setters now raise `Ziperu::Error` at the call, and a commit of a
  read-only archive writes nothing whatever was changed.
- `OutputStream#rollback_entry`, refused because the entry's first bytes
  had already gone out on a stream that cannot seek, dropped what was
  still buffered for that entry, so the archive came out with the entry
  short. The data is kept.
- `File#rename` to a name the entry cannot take (absolute, too long)
  raised only after the entry had been removed, and the next commit
  wrote the archive without it. The name is checked first.
- An append in place that failed while the archive was being finished
  (an archive comment too long, a disk that filled, a read-back that
  failed) left the archive without a central directory: the saved one
  was let go before the last steps. It is now kept until they are done
  and put back if any fails, and `OutputStream.open(append: true)`
  abandons the append when closing raises.
- `OutputStream.estimated_size` with `write_zip64_support: :always`
  came out short by the zip64 fields every entry is then written with.
  The estimator and the writer now ask the same question.
- Committing an append re-read the appended entries in time that grew
  with the square of the archive: 1,000 entries appended to an archive
  of 60,000 took 2.5 s to commit and now take 0.35 s.
- A file whose name was within about twenty bytes of the 255 a name may
  have could be extracted but not replaced: the replacement is written
  beside it under a longer name, which the file system refused (`File
  name too long`). That stopped a tar archive listing such a name twice,
  an extraction with `on_exists: :overwrite` over such a file, and
  `Ziperu::Tar.create` to an archive so named. The name written beside
  is now cut to fit. Found by the nightly tar fuzzer.

## 0.4.0 (2026-11-21)

Added:

- `Ziperu::Tar.foreach` and `Ziperu::Tar::Reader` read tar archives:
  plain, or compressed with gzip, zstd, xz or bzip2, told apart by their
  first bytes and not by their name. An archive is read front to back,
  an entry at a time, in constant memory, from a path or from any IO
  with `read` (a pipe, a socket, a response body). An entry gives its
  name, size, type, mode, time (to the nanosecond where the archive has
  it), link target and owner, and its data through `read` and
  `each_chunk`. v7, ustar, GNU and PAX archives are read, long names and
  extended headers included; sparse files and multi-volume archives are
  refused.
- `Ziperu::Tar.extract_all(path_or_io, dest)` extracts a tar archive
  under the rules a zip is extracted by: a name that resolves outside
  the destination is skipped with a warning, nothing is written through
  a link already on disk, and times and permission bits are restored
  but never setuid, setgid or an owner. Symlinks are skipped unless
  `symlinks: :create`, and then made only when the target stays inside.
  A hard link is made only to a file the same extraction wrote. Devices
  and fifos are skipped. `on_exists:`, `exclude:`, `sanitize:` and
  `progress:` are as for a zip; `strip_components:` drops leading
  directories. Of two entries with one name the last wins, as `tar` has
  it. Links are created after every file.
- `Ziperu.extract(path_or_io, dest)` extracts a zip or a tar archive,
  told apart by the first bytes, with the options of whichever it is.
  From a pipe a tar archive is streamed; a zip is read into memory
  first, within `max_archive_size`.
- `Ziperu::Tar.create(path_or_io) { |tar| ... }` writes a tar archive,
  plain or compressed with gzip, zstd, xz or bzip2 (from the file's name,
  or `compression:`, with `level:`). `add` takes a file from disk or any
  IO, `add_data` a String, and there are `mkdir`, `symlink`, `link` and
  `add_recursive`; `Ziperu::Tar.add_recursive(archive, dir)` does a whole
  directory and `Ziperu::Tar.body` gives a Rack body. What is written is
  ustar, with a PAX extended header only for what ustar cannot hold (a
  long or non-ASCII name, a size of 8 GiB or more). It goes to a pipe or
  socket as readily as to a file, and a file is put in place only once
  it is whole. Owners are not recorded, and with `source_date_epoch` the
  same input gives the same bytes.
- [docs/tar.md](docs/tar.md) describes what is read and written and how
  extraction behaves. CI now exchanges tar archives with GNU tar, bsdtar, Python's
  tarfile and 7-Zip in both directions, and `rake fuzz:tar` fuzzes the
  reader, the extractor and the writer against Python's tarfile.
- The limits hold for tar as for zip: `max_entries`, `max_entry_size`,
  `max_total_size`, `max_archive_size` for what is read from an IO, and
  `max_compression_ratio`, which is measured over the stream as it is
  read and so stops a compressed bomb a few megabytes in, read or
  skipped.
- A compressed tar archive is read to the end of its stream, where
  gzip, xz and bzip2 keep their checksum: tar has none for an entry's
  data. A long name or extended header over 1 MiB is refused, and an xz
  stream that asks for more than 256 MiB to decode.

Fixed:

- On Windows an entry with a colon in its name was written as an
  alternate data stream: `a.txt:x` went into `a.txt`, a file that could
  have been in the destination before and was neither replaced nor
  reported, whatever `on_exists:` said. And `C:x`, a path relative to
  the current directory of drive C, was written there: outside the
  destination. Such an entry is now skipped with a warning, as one that resolves outside the destination is;
  `sanitize: :windows` rewrites the name and extracts it. This was true
  of zip extraction in every release so far.

Internal:

- The native extractor is in two parts: `placer.rs` decides where an
  entry goes and what is refused on the way (the path check, links on
  disk, what is already there), and `extract.rs` reads zip entries into
  the files it opens. Nothing changes in what is extracted or how.
- The memory growth check failed a nightly run on code that had passed
  the day before. It sampled resident memory after a full GC, but memory
  glibc had freed and not yet returned swung the samples between 68 and
  107 MiB. It now calls `malloc_trim` before each sample: the workload
  then sits at 23.8 MiB for all 600 iterations, and the growth allowed
  drops from 8 MiB to 3.

## 0.3.1 (2026-11-16)

Fixed:

- An entry that `File.foreach` yielded from a path could not be read once
  `foreach` had returned: `get_input_stream` raised `IOError: closed
  archive`. That covered `foreach(path).find { ... }` and entries
  collected in the block. rubyzip allows it, and so does an entry of a
  closed `Ziperu::File`; the archive is now reopened for these entries
  too. Found by write_xlsx's test suite, 974 of whose tests failed on it.
- `File#extract`, and `extract_all` with a block, left an empty file
  behind when the entry could not be read (a bad CRC, a wrong password).
  The file is removed, as the native path of `extract_all` already did.
- `File#read` and `extract_all` raised a plain `Zip::Error` for an entry
  in a compression method that cannot be read. They raise
  `Zip::CompressionMethodError`, as rubyzip does and as
  `get_input_stream` did, so one `rescue` covers every way of reading.
- `File.extract_all(path, dest, password: "...")` raised "unknown
  keyword": the one-liner passed every option to `#extract_all` and none
  to `open`. It now takes both kinds, the limits included.
- `File.foreach` takes `password:`, and the entries it yields are read
  with it. They could only be read by building a decrypter for each.
- A `metadata_encoding:` Ruby does not know raises `ArgumentError`. It was
  ignored, and names stayed binary with nothing to say why.
- The message for an archive cut short named Rust types ("Unexpected end
  of zip::format::blocks::Zip32CDEBlock"). It says what is cut short: the
  end of central directory record, a central directory entry and so on.
- `File#inspect` is one line (the path, the entry count, read-only or
  uncommitted). The default listed every entry: half a megabyte for an
  archive of 5,000, in irb, a log line or an error message.
- `InputStream.new(path, offset: n)` closes the archive before raising
  when no entry starts at `n`. It was left for the GC.

Internal:

- The weekly run of other gems' test suites never got as far as running
  one: installing the built gem with `--local` could not find `rb_sys`,
  and the script had lost its execute bit.

## 0.3.0 (2026-11-14)

Security:

- Extraction wrote through a link already on disk below the
  destination: with a junction `dest/linked` pointing elsewhere (no
  privilege needed on Windows) or a symlink, the entry `linked/x` was
  written outside the destination, and with `on_exists: :overwrite` a
  file symlink at an entry's path had its target overwritten. Both
  `extract_all` (native and Ruby paths) and `Entry#extract` now skip,
  with a warning, an entry whose path has a link on the way or is one.
  The destination itself may still be a link. On Linux 5.6 and later the
  native extractor also opens each file's directory with `openat2`
  (`RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS`), so a link swapped in after
  the check is refused by the kernel; other systems, and the Ruby path,
  check just before each write (see SECURITY.md).
- `symlinks: :create` accepted a chain of links that each looked inside
  the destination (`b -> .`, then `c -> b/..`, which is really the
  destination's parent). A link target with `..` after a name is now
  refused; leading `..`s are still allowed.
- `RemoteIO` sent its `headers:` (credentials, typically) to wherever a
  redirect led, and followed a redirect from https to http. Headers now
  go only to the origin of the URL given, unless `forward_headers: true`;
  an https-to-http redirect raises, and only http and https URLs are
  accepted.
- `RemoteIO` kept a whole file in memory, however large, when the server
  ignored Range; past `max_full_download:` (64 MB by default, nil for no
  limit) that now raises. Ranged answers must carry the Content-Range
  asked for, and a file whose ETag (or Last-Modified) changes between
  requests raises instead of being read as a mix of two versions; a
  strong ETag is sent as If-Match.

Fixed, failures that destroyed data:

- An overwrite during extraction (`on_exists: :overwrite`, or a block
  that says so) truncated the existing file, then deleted it if the
  entry failed to extract (a bad CRC, a size limit, a full disk). The
  new file is now written beside it and renamed over it once complete,
  so the original survives a failure. The replacement is a new file:
  it no longer keeps the old one's permissions or hard links.
- `File.open(path, write: other)` wrote straight over `other`, so a
  failed commit left a partial archive there. It is now written beside
  it and renamed into place.
- On Windows, a commit over an archive still open elsewhere moves the
  old one aside first; if the new one then could not be renamed into
  place, neither was left at the path. The old one is now put back.

Added:

- `File#verify(report: true)` returns a `Ziperu::VerifyReport` listing
  the entries verified, the ones that failed (with the exception) and
  the ones skipped and why (`:encrypted` without a password,
  `:not_written` for an entry added since opening). `ok?` is false when
  anything was skipped, so an archive with nothing checked no longer
  passes for a sound one. Without `report:`, `verify` returns the
  failures as before.
- `File#extraction_plan(dest, **options)` says what `extract_all` would
  do, entry by entry, without writing anything: the path each entry goes
  to, whether it would be extracted or why not (`:unsafe`,
  `:through_link`, `:symlink_skipped`, `:symlink_refused`), whether
  something is already there, which entries land on the same path once
  sanitized, and the declared size (`declared_size`). It is built from the same plan
  `extract_all` follows.
- `Ziperu::Limits::UPLOAD`, `STRICT` and `NONE`: ready-made sets of the
  limit settings, as keywords for one archive or through
  `Ziperu::Limits.apply` for all.

Faster (Windows, against 0.2.3):

- Opening an archive hands each entry's facts from the native core as
  one small Array, yielded directly, rather than a Hash of fifteen keys:
  10,000 entries open in 36 ms instead of 44, with a fifth fewer objects.
- `gets` and `each_line` read from an offset into the buffer instead of
  cutting each line off its front: a 15 MB CSV of 400,000 lines, 2.0 s to
  0.19 s (rubyzip: 1.6 s); 1000 small text entries, 140 to 64 ms.
- Small writes (`puts`, `<<` of a field) are gathered and handed to the
  native writer 64 KB at a time: 80,000 writes of 100 bytes, 142 to
  73 ms.
- A commit that rewrites the archive (a remove, a rename) asks the native
  core in one pass which entries carry fields a raw copy would lose, and
  copies runs of untouched entries in one call. Removing one entry of
  10,000: 329 to 178 ms.

Fixed:

- An append (`OutputStream.open(path, append: true)`, or a commit that
  only adds) that failed before its first entry was added damaged the
  last entry already in the archive; the archive is now left as it was.
- `InputStream#read(n)` on a stream (a pipe or socket) took time in
  proportion to `n` for every 64 KB read, so a very large `n` was slow or
  failed to allocate.
- `RemoteIO`: a read spanning the oldest cached block and one not yet
  fetched raised `NoMethodError` once the cache was full.
- `Zip::Deflater` and `Zip::PassThruCompressor`, kept for code that names
  them, raised `NoMethodError` on the first write.
- A `Timeout` (or `Thread#raise`, or Ctrl-C) could be lost for good. When
  it was delivered during the native core's own check for a pending
  exception, that check dropped it. A `Timeout.timeout` around a loop of
  reads then never fired, and the loop ran forever. The exception is now
  raised. Seen as a CI test that hung about one run in five.
- A `Timeout` on a stream's read of a whole large entry
  (`get_input_stream(name, &:read)`) took effect late. The interrupted
  read first copied everything it had read so far, to keep it for the
  next read: for a 768 MiB entry, longer than reading the entry on macOS.
  It now keeps the String it was filling and copies only if another read
  follows.

Changed:

- `InputStream#ungetc` returns nil, as `IO#ungetc` does.

Internal:

- RuboCop (`rake rubocop`, and a CI job) with a configuration that keeps
  rubyzip's style in the ported files; clippy now requires a `SAFETY:`
  comment on every unsafe block.
- `rake compat` gates test by test against COMPAT.md, not on the total:
  a test that newly fails, a file that no longer loads or a file with
  fewer passes fails the task, and COMPAT.md is only rewritten by a full
  run without a regression (or with `COMPAT_ACCEPT=1`). COMPAT.md is
  regenerated: 419 of 476 rubyzip tests pass.
- Seeded property tests in the Rust crate (`cargo test`) for the
  extraction path check, the zip64 extra field parser and the ZipCrypto
  round trip, 5,000 cases each.
- The native core exports the layout of its entry rows
  (`Native::Archive::ROW_FIELDS`), built from one list on the Rust side
  for both the rows and the Hashes; a test checks it against
  `Entry::ROW_FIELDS`.
- `File` is split by job: committing lives in `file/commit.rb`,
  extraction in `file/extraction.rb`, and which entries `extract_all`
  writes, in what order and under which names, is an `ExtractionPlan`.
  An unknown `sanitize:` now raises even for an empty archive.
- The regression tests that were filed by release (0.2.1, 0.2.2, the code
  review, the quality pass) are regrouped by behaviour: failure
  recovery, IO semantics, names and metadata, archive options.
- The nightly CI run of the whole suite under GC stress overran GitHub's
  six hours every night. GC stress is now on only from each test's setup
  to its teardown, not while Bundler, minitest and the gem load. The run
  is split into four parallel jobs, and the seven scale tests, which take
  more than a quarter of an hour each under stress, are left out. Every
  push still runs the native-boundary tests under stress.
- The test that a `Timeout` interrupts native work no longer assumes a
  768 MiB read takes over 0.1 s, which failed on a fast Windows runner.
  It times the work warm and repeats it under a fraction of that. For a
  stream and for `extract_all` it then checks what was left behind (how
  far the reader got, no finished file), not the clock: tidying up after
  an interrupt takes time that varies with the machine. Under valgrind
  it runs the interrupted paths without judging how promptly they stop:
  valgrind runs one thread at a time, and the one raising the timeout can
  wait a whole read for its turn.

## 0.2.3 (2026-11-11)

Faster (Windows, against 0.2.2):

- Writing many small entries to a file: the header each entry patches
  at its end is now still in the write buffer, so it costs no system
  call. 1000 entries of 8 KB: 46 to 32 ms; 10,000 tiny entries: 315 to
  180 ms. A seekable Ruby IO (`write_buffer`) gets the same, in 64 KB
  chunks.
- `File#get_output_stream` keeps an entry in memory until the commit
  rather than opening a tempfile for each one; past 8 MB held between
  an archive's pending entries, the rest go to tempfiles as before.
  1000 entries and a commit: 981 to 58 ms.
- `Entry#time` reads the modification time from the central directory,
  as rubyzip does, rather than the entry's local header; the access and
  creation times still come from there. Listing names and times of
  10,000 entries: 153 to 78 ms.
- Appending to a large archive no longer reads every entry's local
  header, reads the central directory through a buffer, and keeps the
  entries it had after the commit (same objects) rather than building
  them all again. One entry added to a 10,000-entry archive: 337 to
  98 ms.
- `InputStream#get_next_entry` opens the entry's data when it is first
  read, so walking only the names reads no local header: 103 to 40 ms
  for 10,000 entries.
- Reading a whole entry of 64 KB or more (`File#read`, and
  `get_input_stream`'s `read` of the rest of one, which is what roo and
  caxlsx do) decompresses straight into the returned String: no second
  copy, and half the peak memory. 64 MB: 58 to 17 ms; a 64 MB Stored
  entry: 62 to 18 ms. An interrupted read rescued still loses nothing.
- Files added by path (`add`, `add_stored`, `replace`) are read by the
  native core at commit instead of through Ruby: a 64 MB `add_stored`
  and commit, 141 to 34 ms.

Fixed:

- Native work could not be interrupted, and kept every other thread
  waiting, whenever Ruby declined to release the GVL for it because an
  interrupt flag was set (often just its thread-scheduling timer): it
  then ran to the end with the GVL held. Now a pending `Thread#raise`,
  `Timeout` or Ctrl-C stops it at once, and otherwise the GVL is
  released on another try.
- `get_input_stream.read` of an entry whose central record declares it
  empty but gives a CRC of some data returned `""`; it raises, as
  `File#read` does.

## 0.2.2 (2026-11-11)

Fixed:

- Duplicate entry names no longer get around the open-time limits. The
  checks for `max_entries`, `max_total_size`, `max_entry_size` and
  `max_compression_ratio` counted only the last record under each name,
  while listing, `InputStream` and `extract_all` reach every one: a
  zip bomb behind a harmless entry of the same name went through. Every
  record now counts, in one pass.
- A large `read` interrupted (`Timeout`, `Thread#raise`) and then
  rescued no longer loses data: what it had decompressed is returned by
  the next read. After any other failure part-way through an entry,
  further reads raise until `rewind`, instead of returning a short entry
  with no error.
- `OutputStream.new(io, stream: true)` whose IO raises, with the error
  rescued and writing carried on: the writer refuses every later call
  rather than lose track of which entries the archive holds (which gave
  a `NoMethodError` on close, or an entry silently overwritten), and no
  longer writes again what it had handed the IO before it raised.
- `File#add`, `add_stored` and `replace` take a `Pathname` as the path it
  is, not an IO (`Rails.root.join(...)` raised `NoMethodError`).
- On Windows, `File.open(dir, create: true)` and a commit no longer move
  a directory at that path aside to put the archive in its place; the
  commit raises, as rubyzip's does.
- Adding to an archive that is read-only (or has other hard links)
  rewrites it instead of failing to append in place.
- Errors that came out as a bare `IOError` are `Ziperu::Error`s: corrupt
  zstd and LZMA data (`DecompressionError`, as for Deflate), a local
  header past the end of the archive or with a bad signature, a forged
  zip64 offset no file can seek to. A NUL in a name raises
  `ArgumentError` from the native `extract_all`, as from Ruby's own file
  calls.
- `add_files(threads:)` (and the parallel commit) can be interrupted: it
  stopped only once the whole batch, up to 256 MB, was compressed. It
  still adds the batch whole or not at all.
- A local header that names a different compression method from the
  central directory is refused, rather than decoded one way or the other
  depending on `validate_entry_sizes`.
- An interrupted `extract_all` removes the file it was writing, so a
  second run is not stopped by `DestinationExistsError`.
- Directory times restored by `extract_all` are set once the files in
  the directory are written, which would otherwise move them (and every
  directory entry is made before any file, wherever it is listed).
- An entry kept across a commit that moved it (the one `remove` returns,
  say) still answers `time`, `extra` and the like from what it holds.
- `InputStream.open("missing.zip")` names the file in its `ENOENT`;
  `File.open(nil)` raises `TypeError`.

Added:

- `require "ziperu/replace_rubyzip"`: ziperu answers for rubyzip
  (`require "zip"`, `"rubyzip"`, `"zip/..."`) even without Bundler, where
  RubyGems would otherwise load a rubyzip that a dependency asks for.
- `InputStream.open(pipe, streaming: true)`: a pipe or socket read in one
  pass, local header by local header, in an entry's worth of memory, with
  the limits counted as the bytes come. Entries whose sizes follow their
  data (how streaming writers write) are read when Deflated.
- `Ziperu::RemoteIO`: a seekable IO over HTTP Range requests (or a block
  that fetches byte ranges), so an archive on S3 or a web server can be
  listed and have entries read without downloading it.
- `OutputStream#rollback_entry`: takes the entry being written back out
  of the archive, so one whose data could not be had can be skipped. On
  a stream it works until the entry's first bytes are written (the entry
  is begun only then); on a file or seekable IO, at any point.
- `InputStream#seek` and `pos=` in a Stored entry that is not encrypted
  (`get_input_stream(...).seek`): random access without reading what
  comes before.

Changed:

- `open_buffer` on a String copies the archive once, not twice.

## 0.2.1 (2026-11-10)

Fixed:

- A stream that fails part-way (`OutputStream.body` or `write_buffer`
  whose block raises) is left unfinished, with no central directory, so
  whoever receives it sees a broken archive. Before, it was finished, and
  a download cut short by an error opened as a complete-looking zip with
  an entry missing data. An archive at a path is still closed on failure,
  as rubyzip does.
- `Ziperu::File.open(path, write: "out.zip")`: an explicit `commit`
  followed by more changes lost the entries of the first commit. After
  the first commit the object now works on `out.zip` (`name` is that
  path, `write_to` is nil), so later commits build on it; the original
  is still never written.
- `InputStream#read(0)` and `sysread(0)` part-way through an entry ended
  it, losing the rest; they now return `""`.
- Native work can be interrupted. `Timeout`, `Thread#raise`,
  `Thread#kill` and Ctrl-C reach a long `read`, `extract_all`, `verify`
  or a large `write` within a chunk (64 KiB to 1 MiB) instead of waiting
  for it to finish, and leave the archive usable.
- With `threads:`, `extract_all` stops starting new files once one has
  failed, as it does on one thread.
- After a ZipCrypto entry fails to start or to copy, it is taken back out
  of the archive, rather than left as a Stored entry whose further data
  would go in unencrypted.
- A Ruby exception raised by an IO the core reads or writes is kept from
  the garbage collector until it is re-raised.
- `Ziperu.default_compression` can be set per archive like the other
  settings (`File.open(path, default_compression: 0)`).
- `OutputStream.estimated_size` takes the stream's settings as keywords
  (`write_extended_timestamps: true`), as `body` does, and its docs say
  how entries must be written for the estimate to hold.
- `File.foreach` raises on an unknown keyword, as `File.new` does.

Added:

- `Ziperu.max_archive_size` (and the `max_archive_size:` keyword): the
  most bytes read from a pipe or socket before the archive is rejected.
  An archive's central directory is at its end, so such an input is read
  whole before the other limits can be checked; this bounds the memory.
- Small `OutputStream#write`s (under 16 KiB) keep the GVL rather than
  releasing and re-acquiring it each time, which under contention could
  mean waiting out another thread's time slice per write.

- Per-archive settings: every `Ziperu.*` setting (the limits,
  `validate_entry_sizes`, `sort_entries`, `case_insensitive_match`,
  `write_zip64_support`, `write_extended_timestamps`, `unicode_names`,
  `source_date_epoch`, `append_in_place`, `on_exists_proc` and the rest)
  is also a keyword of the same name on `Ziperu::File.new` / `open` /
  `open_buffer` / `foreach`, `Ziperu::InputStream` and
  `Ziperu::OutputStream`. One given that way holds for that archive
  alone, so two archives in one process can differ; the others keep
  following the globals. `Ziperu::File#settings` shows what an archive
  consults.
- Docs: one convention for the API's edges. Internals are `# :nodoc:`
  (the eight `@api private` tags became that) and may change in any
  release; what ziperu adds to rubyzip's API carries the line `Not in
  rubyzip.` in its comment, so `grep -rn "Not in rubyzip" lib` lists
  the additions.
- A stated Ruby policy (README): 3.3 to 4.0 supported and tested on
  every platform, 3.1 and 3.2 best effort, ruby-head watched by a
  nightly, non-blocking CI job. CI now runs the suite on 4.0 too.
- Every Ruby example in the README runs as a test.
- Published benchmarks for Linux, macOS and Windows from one CI run
  (docs/benchmarks.md), with threaded extract and add scenarios and a
  table of which calls release the GVL; label a pull request `bench` to
  rerun them.
- The release workflow can push to rubygems.org itself through trusted
  publishing (OIDC, no API key), native gems before the source gem; it
  is off until the repository variable `RUBYGEMS_TRUSTED_PUBLISHING` is
  set (see docs/development.md).
- Releases build a committed snapshot of platforms and Rubies
  (`.github/release-matrix.json`) rather than upstream's list on the day
  of the tag, so a patch release cannot silently gain or lose one; a
  weekly check says when the snapshot has fallen behind.
- Internal: an entry's data source (none, an archive record, a path, an
  IO) is one `Entry::Source` object instead of four instance variables;
  no change in behaviour.

## 0.2.0 (2026-11-09)

- XZ and PPMd on write (`Entry::XZ`, `Entry::PPMD`), alongside bzip2 and
  zstd; 7-Zip reads all four. `add_recursive(dir, symlinks: :store)`
  adds symlinks as link entries (`zip -y`) instead of skipping them.
- `Ziperu.max_entry_size`, alongside the other limits; a SECURITY.md
  stating what is guarded against and what is not; and tests for the
  hostile shapes the zip crate's 9.1.x hardening is for (a Unicode Path
  field renaming an entry out of the destination, a name that differs
  between the headers, a file through a symlink, duplicate names, a
  declared size smaller than the data).
- Zip64 per entry: `put_next_entry(name, zip64: true | false)`,
  `get_output_stream(name, zip64: ...)` and `Entry.new(..., zip64: ...)`
  decide for one entry, where before only the global
  `Ziperu.write_zip64_support` and `suppress_extra_fields: :zip64` did;
  `Ziperu.write_zip64_support = :always` writes every file entry
  zip64-ready, for testing readers.
- Reproducible archives: with `SOURCE_DATE_EPOCH` in the environment (or
  `Ziperu.source_date_epoch` set), every new entry's timestamp is that
  instant in UTC (a source file's own mtime wins when earlier) and the
  "made by" system is Unix on every platform, so the same input gives
  the same bytes on every run and machine. `add_recursive` already walks
  directories in sorted order.
- Names in other encodings. `Ziperu.unicode_names = true` now really
  sets the language encoding flag on every entry (the native writer had
  no way to, so the setting was lost; a non-ASCII UTF-8 name is flagged
  regardless). Info-ZIP's Unicode Path extra field, which Info-ZIP on
  Windows writes beside a code-page name, is honoured on read.
  `Ziperu::File.open(path, metadata_encoding: "Shift_JIS")` (also on
  `open_buffer`, `foreach` and `InputStream.open`) transcodes names and
  comments stored in another encoding to UTF-8. Comments come back as
  the stored bytes (the native core used to decode them as CP437).
  `Ziperu.write_extended_timestamps = true` gives every new entry
  Info-ZIP's extended timestamp (UTC, to the second), as Info-ZIP and
  7-Zip write it; off by default, since an extra field changes the bytes
  (an EPUB's first entry must have none). An entry rewritten from an
  archive keeps exactly the fields it had.
- Streamed downloads: `Ziperu::OutputStream.estimated_size { |e| ... }`
  works out, to the byte, how large a streamed archive of stored (or
  deflated-with-known-size) entries will be, for a `Content-Length`;
  `OutputStream#bytes_written` reports progress on a stream;
  `require "ziperu/rails_streaming"` gives controllers `zip_stream(name,
  size:) { |zos| ... }` (headers plus an Enumerator body, no
  `ActionController::Live`) and Rack apps `Ziperu::RailsStreaming.headers`.
- `extract_all` takes the policies `unzip` has: `on_exists: :raise |
  :overwrite | :skip` (also on `extract`), `exclude: ["*.log", /re/]`,
  `junk_paths: true`, and `sanitize: :windows` for names Windows refuses.
  `Ziperu.on_exists_proc = true` now also takes the native fast path.
- Parallel compression and extraction. `OutputStream#add_files(files,
  threads: n)` compresses files from disk on `n` threads (the crate's
  rayon-backed append; entries come out in the order given);
  `Ziperu::File.open(path, threads: n)` and `File.add_recursive(zip, dir,
  threads: n)` do the same for a commit's additions from disk.
  `extract_all(dir, threads: n)` inflates and writes the files on `n`
  threads, each reading the archive through its own handle. Both default
  to one thread, as before.
- `Ziperu::File.open(path, write: false)` opens an archive read-only:
  any change raises and `close` never writes, where rubyzip rewrites the
  archive on close. `write: "other.zip"` writes the changes to a new
  archive and leaves the one opened as it was.
- `OutputStream.write_buffer(io)` and `Ziperu::File#write_buffer(io)`
  stream to an IO that cannot seek (a pipe, a socket, a response body, an
  upload): each entry goes out as it is written, with its sizes in a data
  descriptor after the data, and nothing is held back to the end. rubyzip
  needs a seekable IO there. The entries still learn their offsets, sizes
  and CRCs. ZipCrypto entries have their headers patched at the end, so an
  archive holding them is built in memory first, and copying one raw into
  a stream raises `ArgumentError`.
- `Ziperu::OutputStream.body { |zos| ... }` returns the archive as an
  Enumerator of chunks, produced on demand: a Rack response body for a
  streamed download, with no temp file.
- Large archives: `Ziperu::File.foreach(path) { |entry| ... }` walks the
  entries one at a time, in constant memory, with each entry readable as
  it goes by (and is an Enumerator without a block, so `first`, `find`
  and `lazy` work); `Ziperu::File.open` on an archive of 200,000 entries
  takes half the time and under half the memory it did (the listing is
  handed over one entry at a time, extra fields and timestamps are parsed
  on first use, entries without a comment share one empty String); an
  `InputStream` walk fetches entries in batches and is about a third
  faster. An entry's invalid DOS timestamp is parsed when its `time` is
  first asked for, unless `Ziperu.warn_invalid_date` is set, in which
  case the warning still comes when the archive is opened.
- Adding entries to an archive on disk appends them in place: a commit
  whose only changes are additions (`add`, `get_output_stream` on a new
  name, `mkdir`) writes the new entries after the existing ones and a new
  central directory, instead of rewriting the whole archive through a
  temporary file, so adding one file to a large archive costs that file.
  A failure in the middle puts the archive back as it was.
  `Ziperu.append_in_place = false` restores the rewrite;
  `OutputStream.open(path, append: true)` appends directly.
- `Ziperu.max_compression_ratio`: an archive declaring an entry with a
  higher uncompressed-to-compressed ratio raises `Ziperu::LimitError` on
  open, like the other limits; the zip bomb check that `max_total_size`
  alone does not give.
- The rest of rubyzip 2.x's call forms, for libraries that take their
  2.x path because `Zip::VERSION` is ziperu's: `Zip::File.new(path,
  create, buffer, options)` and `Zip::File.open(path, create, options)`,
  `Zip::File.add_buffer`, positional `get_output_stream(name,
  permissions, ...)` and `Zip::Entry.new(zip, name, comment, ...)`,
  `Zip::InputStream.new(io, offset, decrypter)`, `Zip::OutputStream.new(io,
  stream, encrypter)`, `OutputStream.open(path, encrypter)` and
  `write_buffer(io, encrypter)`, and the rubyzip 1.x error names
  (`Zip::ZipError` and friends) that 3.0 removed.
- `Ziperu::File.open(path, password: "...")` (or `decrypter:`) decrypts
  every entry for `read`, `get_input_stream`, `extract`, `extract_all` and
  `verify`, AES and ZipCrypto alike; `InputStream.open` takes `password:`
  too. rubyzip only decrypts through `InputStream` with a decrypter object.
- `Ziperu::File#add(name, io)` takes any object with `read` (a File,
  StringIO, Tempfile or pipe) as the source; it is streamed when the
  archive is written, and the entry reads and extracts from it before then.
- `InputStream` gains `getc`, `getbyte`, `readchar`, `readbyte`,
  `ungetbyte`, `each_byte`, `each_char`, `readpartial`, `read_nonblock`,
  `binmode` and the other IO bits; `ungetc` takes a String or a byte.
- `Entry#name=` and `#comment=` validate at the call site (a leading `/`,
  more than 65,535 bytes) instead of failing when the archive is written.
- `Ziperu::File.open_buffer` refuses a pipe or socket with an
  `ArgumentError` instead of blocking forever; `InputStream` reads those.
- Errors from the native `extract_all` name the path, as `Errno::*`.
- Walking a large archive with `InputStream` is about 2.5x faster (each
  entry read an 8 KiB buffer instead of 64 KiB; large reads bypass it).
- The committed COMPAT.md is now the baseline CI holds rubyzip's test
  suite to, and the test suites of roo, caxlsx, rubyXL, docx, write_xlsx,
  sablon and gepub run weekly with ziperu standing in for rubyzip. Running
  them turned up three gaps, now closed: the rubyzip 2.x call forms
  `Zip::File.open(path, Zip::File::CREATE)` and `Zip::File.new(path, true)`
  (libraries that branch on `Zip::VERSION >= 3` take their 2.x path with
  ziperu), `Zip::CentralDirectory.new.read_from_stream(io)` (roo), and
  `Entry#calculate_local_header_size` / `#local_entry_offset` (roo again).

## 0.1.2

Fixes from a review-and-testing round against rubyzip 3.7, Info-ZIP, 7-Zip
and Python's `zipfile`, on Linux (glibc and musl), macOS and Windows.

- ZipCrypto entries were undecryptable after any `Ziperu::File` commit
  that copied them (the copy dropped general purpose bit 3, which the
  check byte depends on); they are now copied byte for byte under their
  own headers, and a rename or chmod is carried along.
- ZipCrypto entries now end with the data descriptor their bit 3
  announces, so Info-ZIP's `unzip` no longer rejects such archives as
  "overlapped components" (Python, 7-Zip and ziperu read both forms).
  The archive's compressed sizes are also right in the local header.
- The glibc Linux gems are published as `x86_64-linux-gnu` and
  `aarch64-linux-gnu`, so RubyGems no longer installs them on Alpine
  (musl) where they could not load. The musl gems need Alpine's `libgcc`
  package (in the `ruby:3.2-alpine` and later images); a mismatched binary
  or that missing library now raises a `LoadError` that says what to
  install.
- `Pathname` arguments to `Ziperu::File.open`, `InputStream.open`,
  `count_entries` and `rename` work (they were read in text mode, which
  broke on Windows).
- A commit that fails (a source file gone, an encrypted entry edited)
  leaves the pending changes in place, so it can be retried; before, the
  entries forgot their edits and pointed into the discarded temp file.
- `get_output_stream` on an existing name keeps the entry's position in
  the archive, as rubyzip does (EPUB's `mimetype` must come first).
- `extract`, `extract_all` and `verify` of an entry replaced or added
  from disk and not yet committed use the new data.
- Edits made directly to an entry's `extra` fields are committed.
- Rewriting an archive into the `File` it is read from
  (`open_buffer(File.open(path, "r+b"))`) no longer corrupts it, and a
  rewrite that shrinks the archive truncates the IO.
- `Ziperu::InputStream` over a truncated or damaged archive raises
  instead of yielding no entries; something that is not an archive at all
  still yields none. An `offset:` that is not an entry's raises.
- A second entry under one name in an `OutputStream` raises
  `EntryExistsError` (was `Ziperu::Error`); writing data to a directory
  entry raises with the entry's name.
- `Entry#get_raw_input_stream` is back.
- An entry declared empty whose data is not is reported as
  `EntrySizeError` on every read path, not only `File#read`.
- An mtime the OS cannot represent (an NTFS extra field far in the
  future) is skipped on extraction instead of aborting the interpreter.

## 0.1.1

First release, as far as rubygems.org is concerned: 0.1.0 was tagged but
its precompiled gems were built for Ruby 3.3 and later only, so it was
never published. The native gems now cover every Ruby the gemspec
promises (3.1 through 4.0).

## 0.1.0

Not published.

- rubyzip 3.x API (`Ziperu::File`, `Entry`, `InputStream`, `OutputStream`,
  `FileSystem`) on a Rust core; `require "zip"` aliases `Zip = Ziperu`.
- Reads Stored, Deflate, Deflate64, bzip2, zstd, LZMA, XZ, PPMd and the
  PKZIP 1.x methods; writes Stored, Deflate, bzip2 and zstd; AES and
  ZipCrypto encryption both ways.
- Precompiled gems for Linux, macOS and Windows; no toolchain needed.
- Beyond rubyzip: archive limits (`Ziperu.max_entries`,
  `Ziperu.max_total_size`), `File#verify`, symlink entries with opt-in
  extraction, progress callbacks, native `extract_all`, streaming reads
  and writes through any IO, UTF-8 names when the archive flags them.
- See the README for the deliberate differences from rubyzip.
