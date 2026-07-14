// Written in the D programming language.

/**
High-level creation and extraction of archive files (mode 3).

This module ties the pieces together: a $(REF FileCollection,
phobos,data,compression,collection) is written to a TAR or ZIP file, and an
existing archive is expanded back onto the filesystem. For TAR, the requested
$(REF Codec, phobos,data,compression,codec) is applied to the whole stream
(producing `.tar`, `.tar.gz`, or `.tar.zst`); for ZIP the codec selects the
per-entry method.

Extraction auto-detects the format and outer codec from the archive's magic
bytes. Two safety measures are always applied:

$(UL
    $(LI $(B Path-traversal protection): an entry that would be written
        outside `destDir` (via `..` or an absolute path) raises an
        $(REF UnsafeArchiveEntryException, phobos,data,compression,exception).)
    $(LI $(B Decompression-bomb protection): extraction is rejected when the
        expanded size exceeds the limits in $(LREF ExtractOptions).)
)

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.archive;

import phobos.data.compression.codec : Codec, compress, decompress, defaultLevel;
import phobos.data.compression.collection : EntryType, FileCollection;
import phobos.data.compression.exception : UnsafeArchiveEntryException;
import phobos.data.compression.safety : enforceExtractionLimits, resolveSafePath;
import phobos.data.compression.tar : readTar, writeTar;
import phobos.data.compression.zip : readZip, writeZip;
import std.datetime.systime : SysTime;

/**
The container format of an archive.
*/
enum ArchiveFormat
{
    tar, /// POSIX TAR, optionally wrapped in an outer codec.
    zip, /// ZIP, with per-entry compression.
}

/**
Limits that guard extraction against decompression bombs.

A limit of `0` disables that particular check.
*/
struct ExtractOptions
{
    /**
    The maximum ratio of total extracted bytes to the archive's own size.

    Normal data expands by small factors; bombs expand by thousands. The
    default rejects anything above 1000×.
    */
    double maxCompressionRatio = 1000.0;

    /// An absolute cap on the total extracted size, in bytes (0 = unlimited).
    ulong maxTotalBytes = 0;
}

/**
Writes `files` to `outputPath` as an archive.

Params:
    files      = the collection to archive.
    outputPath = the destination file path.
    format     = the container format.
    codec      = for TAR, the outer whole-stream codec; for ZIP, the per-entry
                 method.
    level      = the compression level, or `defaultLevel` for the default.

Throws: $(REF ArchiveException, phobos,data,compression,exception) or
        $(REF CodecException, phobos,data,compression,exception) on failure.
*/
void createArchive(FileCollection files, string outputPath, ArchiveFormat format,
        Codec codec = Codec.zstd, int level = defaultLevel) @safe
{
    import std.file : write;

    write(outputPath, createArchive(files, format, codec, level));
}

/**
Builds an archive from `files` and returns it as a buffer.

Params:
    files  = the collection to archive.
    format = the container format.
    codec  = for TAR, the outer whole-stream codec; for ZIP, the per-entry
             method.
    level  = the compression level, or `defaultLevel` for the default.

Returns: the complete archive bytes.
*/
ubyte[] createArchive(FileCollection files, ArchiveFormat format,
        Codec codec = Codec.zstd, int level = defaultLevel) @safe
{
    final switch (format)
    {
        case ArchiveFormat.tar:
            auto tar = writeTar(files);
            return codec == Codec.store ? tar : compress(tar, codec, level);
        case ArchiveFormat.zip:
            return writeZip(files, codec, level);
    }
}

/**
Extracts the archive at `archivePath` into `destDir`.

The format and any outer codec are detected automatically. Missing parent
directories are created.

Params:
    archivePath = the archive file to read.
    destDir     = the directory to extract into.
    options     = decompression-bomb limits.

Throws:
    $(REF UnsafeArchiveEntryException, phobos,data,compression,exception) if an
        entry escapes `destDir` or a bomb limit is exceeded;
    $(REF ArchiveException, phobos,data,compression,exception) if the archive is
        malformed.
*/
void extractArchive(string archivePath, string destDir,
        ExtractOptions options = ExtractOptions.init) @safe
{
    extractArchiveData(readFileBytes(archivePath), destDir, options);
}

/**
Extracts an in-memory archive `data` into `destDir`.

Behaves like $(LREF extractArchive) but reads from a buffer instead of a file.

Params:
    data    = the complete archive bytes.
    destDir = the directory to extract into.
    options = decompression-bomb limits.
*/
void extractArchiveData(const(ubyte)[] data, string destDir,
        ExtractOptions options = ExtractOptions.init) @safe
{
    if (looksLikeZip(data))
    {
        auto entries = readZip(data);
        ulong total;
        foreach (ref e; entries)
            total += e.content.length;
        enforceExtractionLimits(data.length, total, options.maxCompressionRatio,
            options.maxTotalBytes);
        foreach (ref e; entries)
            writeEntry(destDir, e.path, e.type, e.mode, e.modificationTime,
                e.content, e.linkTarget);
    }
    else
    {
        immutable outer = detectOuter(data);
        auto tar = outer == Codec.store ? data.dup : decompress(data, outer);
        enforceExtractionLimits(data.length, tar.length, options.maxCompressionRatio,
            options.maxTotalBytes);
        auto entries = readTar(tar);
        foreach (ref e; entries)
            writeEntry(destDir, e.path, e.type, e.mode, e.modificationTime,
                e.content, e.linkTarget);
    }
}

private void writeEntry(string destDir, string path, EntryType type, uint mode,
        SysTime mtime, const(ubyte)[] content, string linkTarget) @safe
{
    import std.file : mkdirRecurse, setTimes, write;
    import std.path : dirName;

    auto target = resolveSafePath(destDir, path);
    final switch (type)
    {
        case EntryType.directory:
            mkdirRecurse(target);
            setMode(target, mode);
            break;
        case EntryType.file:
            mkdirRecurse(dirName(target));
            write(target, content);
            setTimes(target, mtime, mtime);
            setMode(target, mode);
            break;
        case EntryType.symlink:
            mkdirRecurse(dirName(target));
            makeSymlink(linkTarget, target, content);
            break;
    }
}

private bool looksLikeZip(const(ubyte)[] d) @safe nothrow @nogc
{
    return d.length >= 4 && d[0] == 'P' && d[1] == 'K'
        && ((d[2] == 3 && d[3] == 4) || (d[2] == 5 && d[3] == 6));
}

private Codec detectOuter(const(ubyte)[] d) @safe nothrow @nogc
{
    if (d.length >= 2 && d[0] == 0x1F && d[1] == 0x8B)
        return Codec.gzip;
    if (d.length >= 4 && d[0] == 0x28 && d[1] == 0xB5 && d[2] == 0x2F && d[3] == 0xFD)
        return Codec.zstd;
    return Codec.store;
}

private ubyte[] readFileBytes(string path) @trusted
{
    import std.file : read;

    return cast(ubyte[]) read(path);
}

private void setMode(string path, uint mode) @trusted
{
    version (Posix)
    {
        import std.file : setAttributes;

        if (mode != 0)
            setAttributes(path, mode);
    }
}

private void makeSymlink(string linkTarget, string path,
        const(ubyte)[] content) @trusted
{
    version (Posix)
    {
        import std.file : symlink;

        symlink(linkTarget.length ? linkTarget : cast(string) content.idup, path);
    }
    else
    {
        import std.file : write;

        write(path, content);
    }
}

version (unittest) private ubyte[] readBytes(string path) @trusted
{
    import std.file : read;

    return cast(ubyte[]) read(path);
}

version (unittest) private void removeTree(string path) @trusted
{
    import std.file : exists, rmdirRecurse;

    if (exists(path))
        rmdirRecurse(path);
}

version (unittest) private void patchName(ubyte[] data, string from, string to) @safe
{
    assert(from.length == to.length, "patchName requires equal lengths");
    for (size_t i = 0; i + from.length <= data.length; ++i)
        if (cast(const(char)[]) data[i .. i + from.length] == from)
            data[i .. i + from.length] = cast(const(ubyte)[]) to;
}

@safe unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, tempDir;
    import std.path : buildPath;

    // End-to-end: every format/codec combination survives a create/extract cycle.
    auto root = buildPath(tempDir, "pdc-archive-" ~ to!string(__LINE__));
    mkdirRecurse(root);
    scope (exit)
        removeTree(root);

    FileCollection files;
    files.addBuffer(cast(const(ubyte)[]) "alpha", "a.txt");
    files.addBuffer(cast(const(ubyte)[]) "bravo bravo bravo", "sub/b.txt");

    static struct Case
    {
        ArchiveFormat format;
        Codec codec;
        string name;
    }

    foreach (tc; [
            Case(ArchiveFormat.zip, Codec.store, "store.zip"),
            Case(ArchiveFormat.zip, Codec.deflate, "deflate.zip"),
            Case(ArchiveFormat.zip, Codec.zstd, "zstd.zip"),
            Case(ArchiveFormat.tar, Codec.store, "plain.tar"),
            Case(ArchiveFormat.tar, Codec.gzip, "archive.tar.gz"),
            Case(ArchiveFormat.tar, Codec.zstd, "archive.tar.zst"),
        ])
    {
        immutable archivePath = buildPath(root, tc.name);
        createArchive(files, archivePath, tc.format, tc.codec);

        immutable dest = buildPath(root, tc.name ~ ".out");
        extractArchive(archivePath, dest);
        assert(readBytes(buildPath(dest, "a.txt")) == cast(ubyte[]) "alpha".dup);
        assert(readBytes(buildPath(dest, "sub", "b.txt"))
                == cast(ubyte[]) "bravo bravo bravo".dup);
    }
}

@safe unittest
{
    import std.exception : assertThrown;

    // A crafted traversal entry is refused end-to-end (Zip Slip).
    FileCollection files;
    files.addBuffer(cast(const(ubyte)[]) "x", "evil.txt");

    // "evil.txt" and "../x.txt" are both 8 bytes, so offsets are preserved.
    // (ZIP names are not covered by the entry CRC, so the archive stays valid.)
    auto zip = createArchive(files, ArchiveFormat.zip, Codec.store);
    patchName(zip, "evil.txt", "../x.txt");
    assertThrown!UnsafeArchiveEntryException(extractArchiveData(zip, "pdc-unused-dest"));
}
