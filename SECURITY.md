# Security

## Reporting

Report a vulnerability through GitHub's private vulnerability reporting
on this repository ("Report a vulnerability" under the Security tab), not
in a public issue. You will hear back within a week. Fixes go out as a
patch release of the latest minor version with a note in CHANGELOG.md.

## What ziperu guards against

Archives are untrusted input. ziperu treats them that way by default,
where rubyzip leaves most of it to the caller:

- **Path traversal.** `extract` and `extract_all` resolve every name
  against the destination and skip, with a warning, any that would land
  outside it (`..`, absolute paths, drive letters, UNC shares). The check
  is done on the name a reader would use, so a Unicode Path extra field
  that renames an entry cannot be used to escape either. The native
  extractor applies the same check on every thread.
- **Links on disk.** Below the destination, extraction does not write
  through a link that is already there (a symlink, or a junction on
  Windows): an entry with one on the way, or at its own path, is skipped
  with a warning, whatever `on_exists:` says. The destination itself may
  be a link.
- **Symlink entries.** Extraction never creates a link unless asked to
  (`symlinks: :create`), and then only when its target resolves inside
  the destination and has no `..` after a name (which a link could
  redirect); links are created after everything else.
- **Tar archives.** `Ziperu::Tar.extract_all` and `Ziperu.extract` place
  entries through the same code as zip extraction, so everything above
  holds for them. On top of that: a hard link is created only to a file
  the same extraction wrote, never to one already on disk or outside the
  destination; links of either kind are created after every file, so an
  archive cannot place a link and then write through it; devices and
  fifos are never created; setuid, setgid and owners are never restored.
  A long name or extended header over 1 MiB is refused instead of being
  held in memory, and so is an xz stream that needs more than 256 MiB to
  decode. Sparse and multi-volume archives are refused, not guessed at.
  A compressed archive is read to the end of its stream so that the
  codec's checksum is verified; tar has none for an entry's data.
- **Remote archives.** `RemoteIO` fetches http and https URLs only,
  sends its `headers:` only to the origin of the URL it was given (not
  to another host a redirect leads to, unless `forward_headers: true`),
  and refuses a redirect from https to http. A server that ignores Range
  cannot make it hold more than `max_full_download:` bytes (64 MB), a
  ranged answer must be for the range asked, and a file that changes
  between requests (by ETag or Last-Modified) raises.
- **Failed writes.** A file replaced during extraction, an archive
  rewritten on commit, and a `write: path` target are all written
  beside their path and renamed into place once complete, so a failure
  leaves what was there.
- **Lying headers.** No entry inflates past its declared size
  (`Ziperu::EntrySizeError`); a CRC mismatch raises; the sizes and CRC
  come from the central directory, never from a local header or data
  descriptor alone, and the central directory's name is the one every
  check and lookup uses.
- **Zip bombs and resource limits.** `Ziperu.max_entries`,
  `Ziperu.max_total_size`, `Ziperu.max_entry_size` and
  `Ziperu.max_compression_ratio` make `File.open` and `InputStream.open`
  raise `Ziperu::LimitError` before any entry is read. `Ziperu.extract`
  and `Ziperu.audit` apply those of `Ziperu::Limits::UPLOAD` unless
  others are given or set; for every other entry point they are off by
  default, so set them in an application that accepts uploads. A zip
  read from a pipe (`streaming: true`) is held to them entry by entry as
  it comes, including the entries that have to be decoded whole in
  memory (LZMA, Deflate64, PPMd and encrypted ones): those are refused
  on their header, before they are read. A tar
  archive has no directory to check up front, so there the limits are
  enforced as it is read, and the compression ratio is measured over the
  stream itself: a gzip bomb is stopped a few megabytes in. What came
  before the entry that broke a limit has been extracted by then.
- **Knowing what was refused.** `Ziperu.extract` and
  `Ziperu::Tar.extract_all` return a result that lists every entry left
  out and why (`File#last_extraction` after an `extract_all`), so an
  application need not read warnings to learn that an upload was
  hostile. `unsafe: :raise` refuses such an archive whole with
  `Ziperu::UnsafeArchiveError`: before anything is written for a zip, and
  for a tar archive that can be read twice (a path, or an IO that
  seeks); a tar archive from a pipe is refused at the entry, with what
  came before it extracted. `Ziperu.audit` looks without extracting,
  and answers for the archive wherever it might go: it is the stricter
  of the two. A symlink that points outside is a finding there though an
  extraction only makes links when asked, a name that climbs out with
  `..` is one whatever the destination is called, and a broken limit is
  one where an extraction raises.
- **Duplicate names.** Several records under one name are all listed and
  readable, but a lookup by name finds the one a reader would, and only
  that one is written back. Writing two entries with the same name to one
  stream raises.
- **Windows names.** `extract_all(dir, sanitize: :windows)` rewrites names
  Windows refuses, so an archive cannot make extraction fail halfway on a
  reserved device name. Without it, on Windows, an entry with a colon in
  its name is skipped with a warning: `a.txt:x` names a stream of
  `a.txt`, and would be written into a file the archive has no claim to,
  and `C:x` a file in the current directory of drive C. So is one named
  for a device (`NUL`, `con.txt`, `sub/COM1`), which Windows opens as the
  device in whatever directory it is asked for.
- **Memory safety.** The core is Rust (the `zip` crate, 9.x) with the
  unsafe blocks confined to the Ruby boundary and documented; the suite
  runs under GC stress, valgrind (ruby_memcheck) and a resident-size
  growth check in CI, and the parsers are fuzzed differentially against
  Python's zipfile and tarfile and rubyzip. The tar fuzzer also extracts
  archives with hostile entries and corrupted bytes and checks that
  nothing lands, or leads, outside the destination.

- **Files you did not ask for.** `allow:`, `max_depth:`,
  `max_name_length:` and `nested_archives: false` say what an
  application expects of an upload; an entry outside that is left out
  and counted as unsafe, so `unsafe: :raise` and `Ziperu.audit` refuse
  the archive. A file is judged by its name: `allow: %w[.png]` says
  nothing about what is in a file called `.png`, and an archive inside
  the archive is known only by its extension.
- **Reading without extracting.** `Ziperu.each_entry` yields the data of
  the regular files only, under the same limits, and gives no more of an
  entry than it declares. Names it would not extract are not yielded.
- **Time.** `timeout:` on `Ziperu.extract`, `Ziperu.audit` and
  `Ziperu.each_entry` raises `Ziperu::TimeoutError` once the archive has
  taken that long. It is Ruby's `Timeout`, so it is as prompt as an
  exception from another thread is: within one buffer of native work.

## What it does not

- **A destination someone else can write to while you extract**, except
  in one case. On Linux 5.6 and later, the native `extract_all` opens the
  directory of every file it writes with `openat2(RESOLVE_BENEATH |
  RESOLVE_NO_SYMLINKS)`, so the kernel refuses a link swapped in at any
  point. It creates, replaces and stamps files through that handle, and
  stamps directories through one too. Even there, a directory it creates
  can still land through a swapped link, as an empty directory. Everywhere
  else the link check is made just before each path is used, so a local
  user who swaps a directory for a link in between can still redirect a
  write. That covers Windows, macOS, older kernels, sandboxes that refuse
  the call, and the Ruby per-entry path (encrypted entries, symlinks, an
  `extract_all` block). Extract into a directory only you can write to
  (a fresh `Dir.mktmpdir`, say) and move the result.
- **ZipCrypto** is written and read because tools still expect it, but it
  is a broken cipher: a few bytes of known plaintext recover the keys.
  Use `AESEncrypter` for anything that matters.
- **Decompression time.** The limits bound the output; a hostile archive
  can still take the CPU time its declared sizes allow. Bound the
  declared total and give `Ziperu.extract` a `timeout:`; only that and
  `Ziperu.audit` and `Ziperu.each_entry` take one.
- **Checksums on plain tar data.** An uncompressed `.tar` has no
  checksum on file contents, so damage there cannot be detected.
- **Tar archives you write** carry the names you give them, `..` and
  leading slashes included, and the modes of the files added, setuid
  bits too. `add_recursive` follows no link and records no owner.
- **Archives you write** carry whatever names and contents you give
  them; `Entry#name=` only refuses a leading `/` and an overlong name.
