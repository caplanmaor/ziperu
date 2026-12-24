//! Native core for the `ziperu` gem.
//!
//! The Rust side exposes a small set of primitives under `Ziperu::Native`;
//! everything Ruby-shaped (kwargs, blocks, `Enumerable`, error messages)
//! lives in `lib/`.

mod archive;
mod entry_options;
mod errors;
mod extract;
mod gvl;
mod place;
mod placer;
mod rb;
mod reader;
mod sink;
mod source;
mod stream;
mod stream_stats;
mod tar;
mod tar_writer;
#[cfg(test)]
mod test_rng;
mod writer;
mod zipcrypto;

use magnus::{function, method, prelude::*, Error, Ruby, TypedData};

#[magnus::init(name = "ziperu")]
fn init(ruby: &Ruby) -> Result<(), Error> {
    let zip = ruby.define_module("Ziperu")?;
    let native = zip.define_module("Native")?;

    let archive = native.define_class("Archive", ruby.class_object())?;
    // What each position of an `each_entry_row` row holds, and the keys of
    // the Hashes; `Entry::ROW_FIELDS` is checked against it.
    let row_fields = ruby.ary_from_iter(archive::ROW_FIELDS.iter().map(|f| ruby.to_symbol(f)));
    row_fields.freeze();
    archive.const_set("ROW_FIELDS", row_fields)?;
    archive.define_singleton_method("open_path", function!(archive::Archive::open_path, 1))?;
    archive.define_singleton_method("open_bytes", function!(archive::Archive::open_bytes, 1))?;
    archive.define_singleton_method("open_io", function!(archive::Archive::open_io, 1))?;
    archive.define_method("entry_count", method!(archive::Archive::entry_count, 0))?;
    archive.define_method("entries", method!(archive::Archive::entries, 0))?;
    archive.define_method("each_entry", method!(archive::Archive::each_entry, 0))?;
    archive.define_method(
        "each_entry_row",
        method!(archive::Archive::each_entry_row, 0),
    )?;
    archive.define_method(
        "indices_with_extra_fields",
        method!(archive::Archive::indices_with_extra_fields, 2),
    )?;
    archive.define_method("entry_meta", method!(archive::Archive::entry_meta, 1))?;
    archive.define_method("entry_metas", method!(archive::Archive::entry_metas, 2))?;
    archive.define_method("local_extra", method!(archive::Archive::local_extra, 1))?;
    archive.define_method(
        "local_extra_at",
        method!(archive::Archive::local_extra_at, 1),
    )?;
    archive.define_method(
        "duplicate_names?",
        method!(archive::Archive::has_duplicate_names, 0),
    )?;
    archive.define_method("comment", method!(archive::Archive::comment, 0))?;
    archive.define_method("limits", method!(archive::Archive::limits, 0))?;
    archive.define_method("verify_entry", method!(archive::Archive::verify_entry, 2))?;
    archive.define_method(
        "verify_entry_at",
        method!(archive::Archive::verify_entry_at, 5),
    )?;
    archive.define_method("open_entry", method!(archive::Archive::open_entry, 3))?;
    archive.define_method("open_entry_at", method!(archive::Archive::open_entry_at, 6))?;
    archive.define_method("read_entry", method!(archive::Archive::read_entry, 1))?;
    archive.define_method(
        "extract_entries",
        method!(archive::Archive::extract_entries, 5),
    )?;
    archive.define_method("close", method!(archive::Archive::close, 0))?;
    archive.define_method("closed?", method!(archive::Archive::is_closed, 0))?;

    let reader = native.define_class("EntryReader", ruby.class_object())?;
    reader.define_method("size", method!(reader::EntryReader::size, 0))?;
    reader.define_method("pos", method!(reader::EntryReader::pos, 0))?;
    reader.define_method("eof?", method!(reader::EntryReader::is_eof, 0))?;
    reader.define_method("read", method!(reader::EntryReader::read, 1))?;
    reader.define_method("rewind", method!(reader::EntryReader::rewind, 0))?;
    reader.define_method("seek", method!(reader::EntryReader::seek, 1))?;
    reader.define_method("close", method!(reader::EntryReader::close, 0))?;

    let stream = native.define_class("StreamReader", ruby.class_object())?;
    stream.define_singleton_method("open", function!(stream::StreamReader::new, 5))?;
    stream.define_method("next_entry", method!(stream::StreamReader::next_entry, 0))?;
    stream.define_method("read", method!(stream::StreamReader::read, 1))?;
    stream.define_method("eof?", method!(stream::StreamReader::is_eof, 0))?;
    stream.define_method("trailer", method!(stream::StreamReader::trailer, 0))?;
    stream.define_method("close", method!(stream::StreamReader::close, 0))?;

    let tar = native.define_class("TarReader", ruby.class_object())?;
    tar.define_singleton_method("open_path", function!(tar::TarReader::open_path, 3))?;
    tar.define_singleton_method("open_io", function!(tar::TarReader::open_io, 3))?;
    tar.define_method("next_entry", method!(tar::TarReader::next_entry, 0))?;
    tar.define_method("read", method!(tar::TarReader::read, 1))?;
    tar.define_method("compression", method!(tar::TarReader::compression, 0))?;
    tar.define_method("bytes_in", method!(tar::TarReader::bytes_in, 0))?;
    tar.define_method("extract_begin", method!(tar::TarReader::extract_begin, 2))?;
    tar.define_method("extract_entry", method!(tar::TarReader::extract_entry, 1))?;
    tar.define_method("extract_finish", method!(tar::TarReader::extract_finish, 0))?;
    tar.define_method("close", method!(tar::TarReader::close, 0))?;

    let tar_writer = native.define_class("TarWriter", ruby.class_object())?;
    tar_writer
        .define_singleton_method("open_path", function!(tar_writer::TarWriter::open_path, 3))?;
    tar_writer.define_singleton_method("open_io", function!(tar_writer::TarWriter::open_io, 3))?;
    tar_writer.define_method("entry", method!(tar_writer::TarWriter::entry, 1))?;
    tar_writer.define_method("write", method!(tar_writer::TarWriter::write, 1))?;
    tar_writer.define_method("add_file", method!(tar_writer::TarWriter::add_file, 2))?;
    tar_writer.define_method("close", method!(tar_writer::TarWriter::close, 0))?;
    tar_writer.define_method("abandon", method!(tar_writer::TarWriter::abandon, 0))?;

    let writer = native.define_class("Writer", ruby.class_object())?;
    writer.define_singleton_method("open_path", function!(writer::Writer::open_path, 1))?;
    writer.define_singleton_method("open_memory", function!(writer::Writer::open_memory, 0))?;
    writer.define_singleton_method("open_io", function!(writer::Writer::open_io, 1))?;
    writer.define_singleton_method("open_stream", function!(writer::Writer::open_stream, 1))?;
    writer.define_singleton_method("open_append", function!(writer::Writer::open_append, 1))?;
    writer.define_method("abort", method!(writer::Writer::abort, 0))?;
    writer.define_method("bytes_written", method!(writer::Writer::bytes_written, 0))?;
    writer.define_method(
        "add_files_parallel",
        method!(writer::Writer::add_files_parallel, 2),
    )?;
    writer.define_method("start_entry", method!(writer::Writer::start_entry, 2))?;
    writer.define_method("add_directory", method!(writer::Writer::add_directory, 2))?;
    writer.define_method("add_symlink", method!(writer::Writer::add_symlink, 3))?;
    writer.define_method("write", method!(writer::Writer::write, 1))?;
    writer.define_method("write_file", method!(writer::Writer::write_file, 1))?;
    writer.define_method("raw_copy", method!(writer::Writer::raw_copy, 4))?;
    writer.define_method("raw_copy_many", method!(writer::Writer::raw_copy_many, 2))?;
    writer.define_method("copy_zipcrypto", method!(writer::Writer::copy_zipcrypto, 4))?;
    writer.define_method("comment=", method!(writer::Writer::set_comment, 1))?;
    writer.define_method("rollback_entry", method!(writer::Writer::rollback_entry, 0))?;
    writer.define_method("finish", method!(writer::Writer::finish, 0))?;
    writer.define_method("fail_finish", method!(writer::Writer::fail_finish, 0))?;
    writer.define_method("closed?", method!(writer::Writer::is_closed, 0))?;

    // A wrapped type finds its class the first time one is made, with a
    // call into Ruby that an exception from another thread (a Timeout,
    // `Thread#raise`) can land in, and that lookup does not expect to
    // fail: the process would abort. Here nothing can interrupt it.
    archive::Archive::class(ruby);
    reader::EntryReader::class(ruby);
    stream::StreamReader::class(ruby);
    tar::TarReader::class(ruby);
    tar_writer::TarWriter::class(ruby);
    writer::Writer::class(ruby);
    // The same goes for the exception classes.
    errors::resolve(ruby);

    Ok(())
}
