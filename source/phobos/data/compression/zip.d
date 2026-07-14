// Written in the D programming language.

/**
Reading and writing of the ZIP archive format.

Unlike TAR, ZIP compresses each entry independently and records a central
directory, so it is self-contained: no outer codec is applied. This module
supports the $(B store) (0), $(B deflate) (8), and $(B zstd) (93) methods,
selected per archive through a $(REF Codec, phobos,data,compression,codec).

POSIX permissions and the file type (regular, directory, symlink) are carried
in the "external file attributes" field using the Unix convention, so a
round-trip preserves mode and type where the host filesystem allows.

Entries larger than 4$(NBSP)GiB, or archives past the 32-bit offset limit or
the 65535-entry count, are written and read transparently using the ZIP64
extensions.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.zip;

import phobos.data.compression.codec : Codec, compress, decompress, defaultLevel;
import phobos.data.compression.collection : EntryType, FileCollection, FileEntry;
import phobos.data.compression.exception : ArchiveException;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;

private enum uint sigLocal = 0x0403_4B50;
private enum uint sigCentral = 0x0201_4B50;
private enum uint sigEocd = 0x0605_4B50;
private enum uint sigZip64Eocd = 0x0606_4B50;
private enum uint sigZip64Locator = 0x0706_4B50;
private enum uint u32Max = 0xFFFF_FFFF;
private enum ushort u16Max = 0xFFFF;
private enum ushort zip64ExtraId = 0x0001;
private enum ushort verZip64 = 45;

private enum ushort methodStore = 0;
private enum ushort methodDeflate = 8;
private enum ushort methodZstd = 93;

private enum uint sIfReg = 0x8000;
private enum uint sIfDir = 0x4000;
private enum uint sIfLnk = 0xA000;

/**
A single entry decoded from a ZIP archive.
*/
struct ZipEntry
{
    /// The entry's path within the archive (no trailing slash for directories).
    string path;

    /// The kind of entry.
    EntryType type;

    /// The POSIX permission bits.
    uint mode;

    /// The last-modification time (two-second precision, per the DOS format).
    SysTime modificationTime;

    /// The decompressed content (empty for directories).
    ubyte[] content;

    /// The link target for `EntryType.symlink` entries.
    string linkTarget;
}

/**
Streams a $(LREF FileCollection) into a ZIP archive.

Each entry is compressed as it is added and its bytes are handed to the `sink`
delegate; the central directory is buffered and emitted by $(LREF finish).
*/
struct ZipWriter
{
    private void delegate(scope const(ubyte)[]) @safe _sink;
    private Central[] _central;
    private ulong _offset;
    private bool _forceZip64;

    /**
    Creates a writer that emits archive bytes to `sink`.

    Params:
        sink = a delegate receiving each chunk of archive bytes.
    */
    this(void delegate(scope const(ubyte)[]) @safe sink) @safe
    {
        _sink = sink;
    }

    /**
    Compresses and appends one collection entry.

    Params:
        entry  = the entry to add; its metadata is resolved here.
        method = the compression method (`Codec.store`, `Codec.deflate`, or
                 `Codec.zstd`).
        level  = the compression level, or `defaultLevel` for the default.

    Throws: $(REF ArchiveException, phobos,data,compression,exception) if
            `method` is not a valid ZIP method.
    */
    void add(ref FileEntry entry, Codec method = Codec.deflate,
            int level = defaultLevel) @safe
    {
        auto meta = entry.metadata;
        auto name = entry.archivePath;

        ubyte[] content;
        final switch (meta.type)
        {
            case EntryType.file:
                content = entry.content;
                break;
            case EntryType.directory:
                if (name.length && name[$ - 1] != '/')
                    name ~= "/";
                method = Codec.store;
                break;
            case EntryType.symlink:
                content = cast(ubyte[]) meta.linkTarget.dup;
                method = Codec.store;
                break;
        }

        immutable m = zipMethod(method);
        auto stored = m == methodStore ? content : compress(content, method, level);

        Central c;
        c.name = name;
        c.method = m;
        c.crc = crc32(content);
        c.compressedSize = stored.length;
        c.uncompressedSize = content.length;
        c.dosTime = dosTime(meta.modificationTime);
        c.dosDate = dosDate(meta.modificationTime);
        c.externalAttr = externalAttributes(meta.type, meta.mode);
        c.localOffset = _offset;
        c.sizeZip64 = _forceZip64 || content.length > u32Max || stored.length > u32Max;
        c.offsetZip64 = _forceZip64 || _offset > u32Max;
        _central ~= c;

        put(buildLocalHeader(c));
        put(stored);
    }

    /**
    Writes the central directory and end-of-central-directory record.
    */
    void finish() @safe
    {
        immutable centralStart = _offset;
        foreach (ref c; _central)
            put(buildCentralHeader(c));
        immutable centralSize = _offset - centralStart;
        immutable count = _central.length;

        immutable needZip64 = _forceZip64 || count > u16Max
            || centralStart > u32Max || centralSize > u32Max;
        if (needZip64)
        {
            immutable zip64EocdOffset = _offset;
            put(buildZip64Eocd(count, centralSize, centralStart));
            put(buildZip64Locator(zip64EocdOffset));
        }

        put(buildEocd(
            count > u16Max ? u16Max : cast(ushort) count,
            centralSize > u32Max ? u32Max : cast(uint) centralSize,
            (centralStart > u32Max || _forceZip64) ? u32Max : cast(uint) centralStart));
    }

    private void put(scope const(ubyte)[] b) @safe
    {
        _sink(b);
        _offset += b.length;
    }
}

/**
Convenience wrapper that returns a whole ZIP archive as one buffer.

Params:
    files  = the collection to archive.
    method = the compression method for regular files.
    level  = the compression level, or `defaultLevel` for the default.

Returns: the complete ZIP archive bytes.
*/
ubyte[] writeZip(FileCollection files, Codec method = Codec.deflate,
        int level = defaultLevel) @safe
{
    import std.array : appender;

    auto app = appender!(ubyte[]);
    auto writer = ZipWriter((scope const(ubyte)[] b) => app.put(b));
    foreach (ref e; files)
        writer.add(e, method, level);
    writer.finish();
    return app.data;
}

/**
Decodes every entry of a ZIP archive.

Params:
    data = the complete ZIP archive bytes.

Returns: the decoded entries in central-directory order.

Throws: $(REF ArchiveException, phobos,data,compression,exception) if the
        archive is malformed, uses an unsupported method, or fails a CRC check.
*/
ZipEntry[] readZip(const(ubyte)[] data) @safe
{
    immutable eocd = findEocd(data);
    ulong count = readU16(data, eocd + 10);
    ulong cdOffset = readU32(data, eocd + 16);

    if (count == u16Max || cdOffset == u32Max || readU32(data, eocd + 12) == u32Max)
    {
        immutable loc = zip64LocatorPos(data, eocd);
        if (loc != size_t.max)
        {
            immutable z64 = cast(size_t) readU64(data, loc + 8);
            if (z64 + 56 <= data.length && readU32(data, z64) == sigZip64Eocd)
            {
                count = readU64(data, z64 + 32);
                cdOffset = readU64(data, z64 + 48);
            }
        }
    }

    size_t pos = cast(size_t) cdOffset;
    ZipEntry[] result;
    foreach (_; 0 .. count)
    {
        if (pos + 46 > data.length || readU32(data, pos) != sigCentral)
            throw new ArchiveException("zip: bad central directory record");

        immutable method = readU16(data, pos + 10);
        immutable dosTimeV = readU16(data, pos + 12);
        immutable dosDateV = readU16(data, pos + 14);
        immutable crc = readU32(data, pos + 16);
        immutable compSize = readU32(data, pos + 20);
        immutable uncompSize = readU32(data, pos + 24);
        immutable nameLen = readU16(data, pos + 28);
        immutable extraLen = readU16(data, pos + 30);
        immutable commentLen = readU16(data, pos + 32);
        immutable externalAttr = readU32(data, pos + 38);
        immutable localOffset = readU32(data, pos + 42);
        auto name = cast(string) data[pos + 46 .. pos + 46 + nameLen].idup;
        auto extra = data[pos + 46 + nameLen .. pos + 46 + nameLen + extraLen];
        pos += 46 + nameLen + extraLen + commentLen;

        ulong realComp = compSize;
        ulong realUncomp = uncompSize;
        ulong realOffset = localOffset;
        parseZip64Extra(extra, uncompSize, compSize, localOffset,
            realUncomp, realComp, realOffset);

        auto content = extractLocal(data, cast(size_t) realOffset, method,
            cast(size_t) realComp);
        if (crc32(content) != crc)
            throw new ArchiveException("zip: CRC mismatch for " ~ name);

        ZipEntry e;
        e.crcFill(name, externalAttr, content, dosDateV, dosTimeV);
        result ~= e;
    }
    return result;
}

private struct Central
{
    string name;
    ushort method;
    uint crc;
    ulong compressedSize;
    ulong uncompressedSize;
    ushort dosTime;
    ushort dosDate;
    uint externalAttr;
    ulong localOffset;
    bool sizeZip64;
    bool offsetZip64;
}

private void crcFill(ref ZipEntry e, string name, uint externalAttr,
        ubyte[] content, ushort dosDateV, ushort dosTimeV) @safe
{
    immutable unixMode = externalAttr >> 16;
    immutable fmt = unixMode & 0xF000;
    if (fmt == sIfLnk)
    {
        e.type = EntryType.symlink;
        e.linkTarget = cast(string) content.idup;
    }
    else if (fmt == sIfDir || (name.length && name[$ - 1] == '/'))
        e.type = EntryType.directory;
    else
        e.type = EntryType.file;

    if (e.type == EntryType.directory && name.length && name[$ - 1] == '/')
        name = name[0 .. $ - 1];

    e.path = name;
    e.mode = (unixMode & 0xFFF) != 0 ? unixMode & 0xFFF
        : (e.type == EntryType.directory ? 0x1ED /* 0o755 */ : 0x1A4 /* 0o644 */);
    e.modificationTime = fromDos(dosDateV, dosTimeV);
    e.content = e.type == EntryType.directory ? null : content;
}

private ubyte[] extractLocal(const(ubyte)[] data, size_t offset, ushort method,
        size_t compSize) @safe
{
    if (offset + 30 > data.length || readU32(data, offset) != sigLocal)
        throw new ArchiveException("zip: bad local file header");
    immutable nameLen = readU16(data, offset + 26);
    immutable extraLen = readU16(data, offset + 28);
    immutable start = offset + 30 + nameLen + extraLen;
    if (start + compSize > data.length)
        throw new ArchiveException("zip: truncated entry data");
    auto raw = data[start .. start + compSize];

    switch (method)
    {
        case methodStore:
            return raw.dup;
        case methodDeflate:
            return decompress(raw, Codec.deflate);
        case methodZstd:
            return decompress(raw, Codec.zstd);
        default:
            import std.conv : to;

            throw new ArchiveException("zip: unsupported method " ~ to!string(method));
    }
}

private ushort zipMethod(Codec method) @safe
{
    switch (method)
    {
        case Codec.store:
            return methodStore;
        case Codec.deflate:
            return methodDeflate;
        case Codec.zstd:
            return methodZstd;
        default:
            throw new ArchiveException("zip: codec is not a valid ZIP method");
    }
}

private uint externalAttributes(EntryType type, uint mode) @safe nothrow @nogc
{
    uint unixMode = mode & 0xFFF;
    uint dosAttr;
    final switch (type)
    {
        case EntryType.file:
            unixMode |= sIfReg;
            break;
        case EntryType.directory:
            unixMode |= sIfDir;
            dosAttr = 0x10;
            break;
        case EntryType.symlink:
            unixMode |= sIfLnk;
            break;
    }
    return (unixMode << 16) | dosAttr;
}

private ubyte[] buildLocalHeader(ref Central c) @safe
{
    import std.array : appender;

    ubyte[] extra;
    if (c.sizeZip64)
    {
        auto ex = appender!(ubyte[]);
        putU16(ex, zip64ExtraId);
        putU16(ex, 16); // uncompressed(8) + compressed(8)
        putU64(ex, c.uncompressedSize);
        putU64(ex, c.compressedSize);
        extra = ex.data;
    }

    auto a = appender!(ubyte[]);
    putU32(a, sigLocal);
    putU16(a, c.sizeZip64 ? verZip64 : 20);
    putU16(a, 0); // flags
    putU16(a, c.method);
    putU16(a, c.dosTime);
    putU16(a, c.dosDate);
    putU32(a, c.crc);
    putU32(a, c.sizeZip64 ? u32Max : cast(uint) c.compressedSize);
    putU32(a, c.sizeZip64 ? u32Max : cast(uint) c.uncompressedSize);
    putU16(a, cast(ushort) c.name.length);
    putU16(a, cast(ushort) extra.length);
    a.put(cast(const(ubyte)[]) c.name);
    if (extra.length)
        a.put(extra);
    return a.data;
}

private ubyte[] buildCentralHeader(ref Central c) @safe
{
    import std.array : appender;

    ubyte[] extra;
    if (c.sizeZip64 || c.offsetZip64)
    {
        auto ex = appender!(ubyte[]);
        putU16(ex, zip64ExtraId);
        putU16(ex, cast(ushort)((c.sizeZip64 ? 16 : 0) + (c.offsetZip64 ? 8 : 0)));
        if (c.sizeZip64)
        {
            putU64(ex, c.uncompressedSize);
            putU64(ex, c.compressedSize);
        }
        if (c.offsetZip64)
            putU64(ex, c.localOffset);
        extra = ex.data;
    }

    auto a = appender!(ubyte[]);
    putU32(a, sigCentral);
    putU16(a, 0x031E); // version made by: Unix, 3.0
    putU16(a, (c.sizeZip64 || c.offsetZip64) ? verZip64 : 20);
    putU16(a, 0); // flags
    putU16(a, c.method);
    putU16(a, c.dosTime);
    putU16(a, c.dosDate);
    putU32(a, c.crc);
    putU32(a, c.sizeZip64 ? u32Max : cast(uint) c.compressedSize);
    putU32(a, c.sizeZip64 ? u32Max : cast(uint) c.uncompressedSize);
    putU16(a, cast(ushort) c.name.length);
    putU16(a, cast(ushort) extra.length);
    putU16(a, 0); // comment length
    putU16(a, 0); // disk number start
    putU16(a, 0); // internal attributes
    putU32(a, c.externalAttr);
    putU32(a, c.offsetZip64 ? u32Max : cast(uint) c.localOffset);
    a.put(cast(const(ubyte)[]) c.name);
    if (extra.length)
        a.put(extra);
    return a.data;
}

private ubyte[] buildEocd(ushort count, uint centralSize, uint centralOffset) @safe
{
    import std.array : appender;

    auto a = appender!(ubyte[]);
    putU32(a, sigEocd);
    putU16(a, 0); // this disk
    putU16(a, 0); // disk with central dir
    putU16(a, count);
    putU16(a, count);
    putU32(a, centralSize);
    putU32(a, centralOffset);
    putU16(a, 0); // comment length
    return a.data;
}

private ubyte[] buildZip64Eocd(ulong count, ulong cdSize, ulong cdOffset) @safe
{
    import std.array : appender;

    auto a = appender!(ubyte[]);
    putU32(a, sigZip64Eocd);
    putU64(a, 44); // size of the remaining record
    putU16(a, 0x031E); // version made by
    putU16(a, verZip64); // version needed
    putU32(a, 0); // number of this disk
    putU32(a, 0); // disk with the central directory
    putU64(a, count); // entries on this disk
    putU64(a, count); // total entries
    putU64(a, cdSize);
    putU64(a, cdOffset);
    return a.data;
}

private ubyte[] buildZip64Locator(ulong zip64EocdOffset) @safe
{
    import std.array : appender;

    auto a = appender!(ubyte[]);
    putU32(a, sigZip64Locator);
    putU32(a, 0); // disk holding the ZIP64 end-of-central-directory
    putU64(a, zip64EocdOffset);
    putU32(a, 1); // total number of disks
    return a.data;
}

private size_t findEocd(const(ubyte)[] data) @safe
{
    if (data.length < 22)
        throw new ArchiveException("zip: file too small");
    immutable size_t minPos = data.length >= 22 + 0xFFFF
        ? data.length - 22 - 0xFFFF : 0;
    for (size_t i = data.length - 22 + 1; i-- > minPos;)
    {
        if (readU32(data, i) == sigEocd)
            return i;
    }
    throw new ArchiveException("zip: end-of-central-directory not found");
}

private size_t zip64LocatorPos(const(ubyte)[] data, size_t eocd) @safe
{
    if (eocd < 20)
        return size_t.max;
    immutable loc = eocd - 20;
    return readU32(data, loc) == sigZip64Locator ? loc : size_t.max;
}

private void parseZip64Extra(const(ubyte)[] extra, uint uncomp32, uint comp32,
        uint offset32, ref ulong uncomp, ref ulong comp, ref ulong offset) @safe
{
    size_t i;
    while (i + 4 <= extra.length)
    {
        immutable id = readU16(extra, i);
        immutable size = readU16(extra, i + 2);
        if (id == zip64ExtraId)
        {
            size_t j = i + 4;
            if (uncomp32 == u32Max)
            {
                uncomp = readU64(extra, j);
                j += 8;
            }
            if (comp32 == u32Max)
            {
                comp = readU64(extra, j);
                j += 8;
            }
            if (offset32 == u32Max)
                offset = readU64(extra, j);
            return;
        }
        i += 4 + size;
    }
}

private uint crc32(const(ubyte)[] data) @safe
{
    import std.bitmanip : littleEndianToNative;
    import std.digest.crc : crc32Of;

    return littleEndianToNative!uint(crc32Of(data));
}

private ushort dosTime(SysTime t) @safe
{
    return cast(ushort)((t.hour << 11) | (t.minute << 5) | (t.second / 2));
}

private ushort dosDate(SysTime t) @safe
{
    int year = t.year;
    if (year < 1980)
        year = 1980;
    return cast(ushort)(((year - 1980) << 9) | (cast(int) t.month << 5) | t.day);
}

private SysTime fromDos(ushort date, ushort time) @safe
{
    import std.algorithm.comparison : clamp;
    import std.datetime.date : DateTime;

    immutable year = 1980 + ((date >> 9) & 0x7F);
    immutable month = clamp((date >> 5) & 0x0F, 1, 12);
    immutable day = clamp(date & 0x1F, 1, 28);
    immutable hour = clamp((time >> 11) & 0x1F, 0, 23);
    immutable minute = clamp((time >> 5) & 0x3F, 0, 59);
    immutable second = clamp((time & 0x1F) * 2, 0, 59);
    return SysTime(DateTime(year, month, day, hour, minute, second), UTC());
}

private void putU16(A)(ref A app, ushort value) @safe
{
    import std.bitmanip : nativeToLittleEndian;

    app.put(nativeToLittleEndian(value)[]);
}

private void putU32(A)(ref A app, uint value) @safe
{
    import std.bitmanip : nativeToLittleEndian;

    app.put(nativeToLittleEndian(value)[]);
}

private void putU64(A)(ref A app, ulong value) @safe
{
    import std.bitmanip : nativeToLittleEndian;

    app.put(nativeToLittleEndian(value)[]);
}

private ushort readU16(const(ubyte)[] data, size_t offset) @safe
{
    import std.bitmanip : littleEndianToNative;

    if (offset + 2 > data.length)
        throw new ArchiveException("zip: unexpected end of data");
    return littleEndianToNative!ushort(data[offset .. offset + 2][0 .. 2]);
}

private uint readU32(const(ubyte)[] data, size_t offset) @safe
{
    import std.bitmanip : littleEndianToNative;

    if (offset + 4 > data.length)
        throw new ArchiveException("zip: unexpected end of data");
    return littleEndianToNative!uint(data[offset .. offset + 4][0 .. 4]);
}

private ulong readU64(const(ubyte)[] data, size_t offset) @safe
{
    import std.bitmanip : littleEndianToNative;

    if (offset + 8 > data.length)
        throw new ArchiveException("zip: unexpected end of data");
    return littleEndianToNative!ulong(data[offset .. offset + 8][0 .. 8]);
}

@safe unittest
{
    // A stored (uncompressed) archive round-trips without needing native codecs.
    FileCollection c;
    c.addBuffer(cast(const(ubyte)[]) "zip me", "docs/readme.txt");

    auto archive = writeZip(c, Codec.store);
    assert(readU32(archive, 0) == sigLocal);

    auto entries = readZip(archive);
    assert(entries.length == 1);
    assert(entries[0].path == "docs/readme.txt");
    assert(entries[0].type == EntryType.file);
    assert(entries[0].content == cast(ubyte[]) "zip me".dup);
}

@safe unittest
{
    import phobos.data.compression.collection : EntryType, FileMetadata;

    // Directory entries are stored with a trailing slash and typed correctly.
    FileCollection c;
    FileMetadata dirMeta;
    dirMeta.type = EntryType.directory;
    c.addBuffer(null, "folder", dirMeta);
    c.addBuffer(cast(const(ubyte)[]) "x", "folder/item.txt");

    auto entries = readZip(writeZip(c, Codec.store));
    assert(entries.length == 2);
    assert(entries[0].type == EntryType.directory);
    assert(entries[0].path == "folder");
    assert(entries[1].path == "folder/item.txt");
}

@safe unittest
{
    import std.exception : assertThrown;

    // A buffer that is clearly not a ZIP is rejected.
    ubyte[] junk = new ubyte[64];
    assertThrown!ArchiveException(readZip(junk));
}

version (unittest) private ubyte[] writeZipForced(FileCollection files, Codec method) @safe
{
    import std.array : appender;

    auto app = appender!(ubyte[]);
    auto writer = ZipWriter((scope const(ubyte)[] b) => app.put(b));
    writer._forceZip64 = true;
    foreach (ref e; files)
        writer.add(e, method);
    writer.finish();
    return app.data;
}

@safe unittest
{
    // The full ZIP64 write/read path round-trips with small forced data.
    FileCollection c;
    c.addBuffer(cast(const(ubyte)[]) "zip64 payload", "big/data.bin");

    auto archive = writeZipForced(c, Codec.store);
    auto entries = readZip(archive);
    assert(entries.length == 1);
    assert(entries[0].path == "big/data.bin");
    assert(entries[0].content == cast(ubyte[]) "zip64 payload".dup);
}
