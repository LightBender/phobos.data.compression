// Written in the D programming language.

/**
Reading and writing of the POSIX TAR archive format.

TAR is a pure $(I bundling) format: it concatenates file contents with 512-byte
metadata headers and applies no compression of its own. To produce a
`.tar.gz` or `.tar.zst`, the byte stream this module emits is passed through a
$(REF Codec, phobos,data,compression,codec); see
$(MREF phobos, data, compression, archive).

The writer emits `ustar`-format headers and automatically falls back to
$(B PAX) extended headers when a path, link target, or size does not fit the
classic fixed-width fields. The reader understands `ustar`, PAX (`x`/`g`), and
the GNU long-name (`L`/`K`) extensions.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.tar;

import phobos.data.compression.collection : EntryType, FileCollection, FileEntry;
import phobos.data.compression.exception : ArchiveException;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;

private enum size_t blockSize = 512;
private enum uint modeMask = 0xFFF;             // low 12 bits (0o7777)
private enum ulong octalSizeMax = 8_589_934_591; // 11 octal digits (0o77777777777)
private enum ulong octalTimeMax = 68_719_476_735; // 12 octal digits (0o777777777777)

/**
A single entry decoded from a TAR stream.
*/
struct TarEntry
{
    /// The entry's path within the archive (no trailing slash for directories).
    string path;

    /// The kind of entry.
    EntryType type;

    /// The POSIX permission bits.
    uint mode;

    /// The last-modification time (second precision).
    SysTime modificationTime;

    /// The uncompressed size in bytes.
    ulong size;

    /// The link target for `EntryType.symlink` entries.
    string linkTarget;

    /// The entry's content, as a slice into the source buffer.
    const(ubyte)[] content;
}

/**
Streams a $(LREF FileCollection) into a TAR byte stream.

Each block produced is handed to the `sink` delegate, so the whole archive is
never held in memory at once (individual file contents are read one at a time).
*/
struct TarWriter
{
    private void delegate(scope const(ubyte)[]) @safe _sink;

    /**
    Creates a writer that emits blocks to `sink`.

    Params:
        sink = a delegate receiving each chunk of archive bytes.
    */
    this(void delegate(scope const(ubyte)[]) @safe sink) @safe
    {
        _sink = sink;
    }

    /**
    Writes a single collection entry (header plus content) to the sink.

    Params:
        entry = the entry to append; its metadata is resolved here.
    */
    void add(ref FileEntry entry) @safe
    {
        auto meta = entry.metadata;
        addEntry(entry.archivePath, meta.type, meta.mode, meta.size,
            meta.modificationTime, meta.linkTarget, entry);
    }

    /**
    Writes the two zero blocks that terminate a TAR archive.
    */
    void finish() @safe
    {
        ubyte[2 * blockSize] zeros = 0;
        _sink(zeros[]);
    }

    private void addEntry(string name, EntryType type, uint mode, ulong size,
            SysTime mtime, string linkTarget, ref FileEntry entry) @safe
    {
        char typeflag;
        final switch (type)
        {
            case EntryType.file:
                typeflag = '0';
                break;
            case EntryType.directory:
                typeflag = '5';
                if (name.length && name[$ - 1] != '/')
                    name ~= "/";
                size = 0;
                break;
            case EntryType.symlink:
                typeflag = '2';
                size = 0;
                break;
        }

        immutable mtimeUnix = mtime.toUnixTime;
        immutable paxMtime = mtimeUnix < 0 || mtimeUnix > octalTimeMax;
        immutable paxSize = size > octalSizeMax;

        ubyte[] pax;
        if (name.length > 100)
            pax ~= paxRecord("path", name);
        if (linkTarget.length > 100)
            pax ~= paxRecord("linkpath", linkTarget);
        if (paxMtime)
        {
            import std.conv : to;

            pax ~= paxRecord("mtime", to!string(mtimeUnix));
        }
        if (paxSize)
        {
            import std.conv : to;

            pax ~= paxRecord("size", to!string(size));
        }
        if (pax.length)
            writePaxHeader(pax);

        auto hdrName = name.length > 100 ? name[0 .. 100] : name;
        auto hdrLink = linkTarget.length > 100 ? linkTarget[0 .. 100] : linkTarget;
        auto header = buildHeader(hdrName, typeflag, mode,
            paxSize ? 0 : size, paxMtime ? 0 : mtimeUnix, hdrLink);
        _sink(header[]);

        if (type == EntryType.file)
            emitContent(entry, size);
    }

    private void writePaxHeader(const(ubyte)[] pax) @safe
    {
        auto header = buildHeader("PaxHeaders/0", 'x', 0x1A4 /* 0o644 */,
            pax.length, 0, "");
        _sink(header[]);
        _sink(pax);
        immutable pad = padding(pax.length);
        if (pad)
        {
            ubyte[blockSize] zeros = 0;
            _sink(zeros[0 .. pad]);
        }
    }

    private void emitContent(ref FileEntry entry, ulong size) @safe
    {
        if (entry.isOnDisk)
            emitDiskFile(entry.diskPath, _sink);
        else
            _sink(entry.content);
        immutable pad = padding(size);
        if (pad)
        {
            ubyte[blockSize] zeros = 0;
            _sink(zeros[0 .. pad]);
        }
    }
}

/**
Convenience wrapper that returns a whole TAR archive as one buffer.

Params:
    files = the collection to archive.

Returns: the complete TAR byte stream.
*/
ubyte[] writeTar(FileCollection files) @safe
{
    import std.array : appender;

    auto app = appender!(ubyte[]);
    auto writer = TarWriter((scope const(ubyte)[] b) => app.put(b));
    foreach (ref e; files)
        writer.add(e);
    writer.finish();
    return app.data;
}

/**
A forward-only reader over the entries of a TAR byte stream.

The reader is an input range of $(LREF TarEntry); each entry's `content` is a
slice into the buffer passed to the constructor, so the buffer must outlive the
reader.
*/
struct TarReader
{
    private const(ubyte)[] _data;
    private size_t _pos;
    private TarEntry _front;
    private bool _empty;
    private Overrides _global;

    /**
    Begins reading `data`.

    Params:
        data = the complete (already decompressed) TAR byte stream.
    */
    this(const(ubyte)[] data) @safe
    {
        _data = data;
        advance();
    }

    /// `true` once every entry has been consumed.
    bool empty() const @safe nothrow pure
    {
        return _empty;
    }

    /// The current entry.
    TarEntry front() @safe nothrow pure
    {
        return _front;
    }

    /// Advances to the next entry.
    void popFront() @safe
    {
        advance();
    }

    private void advance() @safe
    {
        auto ov = _global;
        for (;;)
        {
            if (_pos + blockSize > _data.length)
            {
                _empty = true;
                return;
            }
            auto block = _data[_pos .. _pos + blockSize];
            if (isZeroBlock(block))
            {
                _empty = true;
                return;
            }
            if (!checksumOk(block))
                throw new ArchiveException("tar: header checksum mismatch");
            immutable typeflag = cast(char) block[156];
            _pos += blockSize;

            if (typeflag == 'x' || typeflag == 'g')
            {
                auto pdata = takeData(parseNumeric(block[124 .. 136]));
                auto parsed = parsePax(pdata);
                if (typeflag == 'g')
                {
                    applyPax(_global, parsed);
                    ov = _global;
                }
                else
                    applyPax(ov, parsed);
                continue;
            }
            if (typeflag == 'L' || typeflag == 'K')
            {
                auto ldata = takeData(parseNumeric(block[124 .. 136]));
                auto s = cStr(ldata);
                if (typeflag == 'L')
                    ov.path = s;
                else
                    ov.linkpath = s;
                continue;
            }

            TarEntry e;
            e.type = typeToEnum(typeflag);
            e.path = ov.path.length ? ov.path : combineName(block);
            e.mode = cast(uint) parseNumeric(block[100 .. 108]) & modeMask;
            e.size = ov.hasSize ? ov.size : parseNumeric(block[124 .. 136]);
            immutable secs = ov.hasMtime
                ? ov.mtime : parseNumeric(block[136 .. 148]);
            e.modificationTime = SysTime.fromUnixTime(cast(long) secs, UTC());
            e.linkTarget = ov.linkpath.length
                ? ov.linkpath : cStr(block[157 .. 257]);

            immutable dataLen = e.type == EntryType.file ? cast(size_t) e.size : 0;
            e.content = _data[_pos .. _pos + dataLen];
            _pos += roundUp(dataLen);

            if (e.type == EntryType.directory && e.path.length
                    && e.path[$ - 1] == '/')
                e.path = e.path[0 .. $ - 1];
            _front = e;
            return;
        }
    }

    private const(ubyte)[] takeData(ulong size) @safe
    {
        immutable n = cast(size_t) size;
        if (_pos + n > _data.length)
            throw new ArchiveException("tar: truncated extended header");
        auto d = _data[_pos .. _pos + n];
        _pos += roundUp(n);
        return d;
    }
}

/**
Convenience wrapper that decodes every entry of a TAR buffer into an array.

Params:
    data = the complete (already decompressed) TAR byte stream.

Returns: the decoded entries in archive order.
*/
TarEntry[] readTar(const(ubyte)[] data) @safe
{
    TarEntry[] result;
    auto reader = TarReader(data);
    while (!reader.empty)
    {
        result ~= reader.front;
        reader.popFront();
    }
    return result;
}

private struct Overrides
{
    string path;
    string linkpath;
    bool hasSize;
    ulong size;
    bool hasMtime;
    long mtime;
}

private ubyte[blockSize] buildHeader(const(char)[] name, char typeflag, uint mode,
        ulong size, long mtime, const(char)[] linkTarget) @safe nothrow
{
    ubyte[blockSize] h = 0;
    putString(h[0 .. 100], name);
    putOctal(h[100 .. 108], mode & modeMask);
    putOctal(h[108 .. 116], 0);
    putOctal(h[116 .. 124], 0);
    putOctal(h[124 .. 136], size);
    putOctal(h[136 .. 148], cast(ulong) mtime);
    h[156] = cast(ubyte) typeflag;
    putString(h[157 .. 257], linkTarget);
    static immutable ubyte[6] magic = ['u', 's', 't', 'a', 'r', 0];
    h[257 .. 263] = magic[];
    h[263] = '0';
    h[264] = '0';
    writeChecksum(h);
    return h;
}

private void putString(ubyte[] field, const(char)[] s) @safe nothrow @nogc
{
    immutable n = s.length < field.length ? s.length : field.length;
    foreach (i; 0 .. n)
        field[i] = cast(ubyte) s[i];
    foreach (i; n .. field.length)
        field[i] = 0;
}

private void putOctal(ubyte[] field, ulong value) @safe nothrow @nogc
{
    size_t j = field.length - 1;
    field[j] = 0;
    while (j > 0)
    {
        --j;
        field[j] = cast(ubyte)('0' + (value & 7));
        value >>= 3;
    }
}

private void writeChecksum(ref ubyte[blockSize] h) @safe nothrow @nogc
{
    foreach (i; 148 .. 156)
        h[i] = ' ';
    uint sum = 0;
    foreach (b; h[])
        sum += b;
    uint v = sum;
    size_t j = 6;
    do
    {
        --j;
        h[148 + j] = cast(ubyte)('0' + (v & 7));
        v >>= 3;
    }
    while (j > 0);
    h[154] = 0;
    h[155] = ' ';
}

private ubyte[] paxRecord(string key, string value) @safe
{
    import std.conv : to;

    immutable base = 1 + key.length + 1 + value.length + 1;
    size_t len = base;
    for (;;)
    {
        immutable withDigits = base + digitCount(len);
        if (withDigits == len)
            break;
        len = withDigits;
    }
    auto rec = to!string(len) ~ " " ~ key ~ "=" ~ value ~ "\n";
    return cast(ubyte[]) rec.dup;
}

private size_t digitCount(size_t n) @safe nothrow @nogc
{
    size_t d = 1;
    while (n >= 10)
    {
        n /= 10;
        ++d;
    }
    return d;
}

private Overrides parsePax(const(ubyte)[] data) @safe
{
    import std.conv : to;

    Overrides ov;
    size_t i;
    while (i < data.length)
    {
        size_t sp = i;
        while (sp < data.length && data[sp] != ' ')
            ++sp;
        if (sp >= data.length)
            break;
        immutable len = to!size_t(cast(string) data[i .. sp].idup);
        if (len == 0 || i + len > data.length)
            break;
        auto kv = data[sp + 1 .. i + len];
        if (kv.length && kv[$ - 1] == '\n')
            kv = kv[0 .. $ - 1];
        size_t eq;
        while (eq < kv.length && kv[eq] != '=')
            ++eq;
        auto key = cast(string) kv[0 .. eq].idup;
        auto val = eq < kv.length ? cast(string) kv[eq + 1 .. $].idup : "";
        switch (key)
        {
            case "path":
                ov.path = val;
                break;
            case "linkpath":
                ov.linkpath = val;
                break;
            case "size":
                ov.hasSize = true;
                ov.size = to!ulong(val);
                break;
            case "mtime":
                ov.hasMtime = true;
                ov.mtime = parseSeconds(val);
                break;
            default:
                break;
        }
        i += len;
    }
    return ov;
}

private long parseSeconds(string s) @safe
{
    import std.conv : to;

    size_t dot;
    while (dot < s.length && s[dot] != '.')
        ++dot;
    return to!long(s[0 .. dot]);
}

private void applyPax(ref Overrides dst, Overrides src) @safe nothrow @nogc
{
    if (src.path.length)
        dst.path = src.path;
    if (src.linkpath.length)
        dst.linkpath = src.linkpath;
    if (src.hasSize)
    {
        dst.hasSize = true;
        dst.size = src.size;
    }
    if (src.hasMtime)
    {
        dst.hasMtime = true;
        dst.mtime = src.mtime;
    }
}

private bool isZeroBlock(const(ubyte)[] block) @safe nothrow @nogc
{
    foreach (b; block)
        if (b != 0)
            return false;
    return true;
}

private bool checksumOk(const(ubyte)[] block) @safe nothrow @nogc
{
    immutable stored = parseNumeric(block[148 .. 156]);
    uint unsigned;
    int signed;
    foreach (i, b; block[0 .. blockSize])
    {
        immutable v = (i >= 148 && i < 156) ? cast(ubyte) ' ' : b;
        unsigned += v;
        signed += cast(byte) v;
    }
    return stored == unsigned || stored == cast(uint) signed;
}

private ulong parseNumeric(const(ubyte)[] field) @safe nothrow @nogc
{
    if (field.length && (field[0] & 0x80))
    {
        ulong v = field[0] & 0x7F;
        foreach (b; field[1 .. $])
            v = (v << 8) | b;
        return v;
    }
    ulong v;
    size_t i;
    while (i < field.length && (field[i] == ' ' || field[i] == 0))
        ++i;
    for (; i < field.length; ++i)
    {
        immutable c = field[i];
        if (c < '0' || c > '7')
            break;
        v = (v << 3) + (c - '0');
    }
    return v;
}

private string cStr(const(ubyte)[] b) @safe
{
    size_t n;
    while (n < b.length && b[n] != 0)
        ++n;
    return cast(string) b[0 .. n].idup;
}

private string combineName(const(ubyte)[] block) @safe
{
    auto name = cStr(block[0 .. 100]);
    auto prefix = cStr(block[345 .. 500]);
    return prefix.length ? prefix ~ "/" ~ name : name;
}

private EntryType typeToEnum(char t) @safe nothrow @nogc
{
    switch (t)
    {
        case '5':
            return EntryType.directory;
        case '2':
            return EntryType.symlink;
        default:
            return EntryType.file;
    }
}

private size_t padding(ulong size) @safe nothrow @nogc
{
    immutable r = cast(size_t)(size % blockSize);
    return r == 0 ? 0 : blockSize - r;
}

private size_t roundUp(size_t n) @safe nothrow @nogc
{
    immutable r = n % blockSize;
    return r == 0 ? n : n + (blockSize - r);
}

private void emitDiskFile(string path,
        scope void delegate(scope const(ubyte)[]) @safe sink) @trusted
{
    import std.stdio : File;

    auto f = File(path, "rb");
    foreach (ubyte[] chunk; f.byChunk(64 * 1024))
        sink(chunk);
}

@safe unittest
{
    // A buffer entry round-trips through writeTar/readTar with metadata intact.
    FileCollection c;
    c.addBuffer(cast(const(ubyte)[]) "hello tar", "dir/greeting.txt");

    auto archive = writeTar(c);
    assert(archive.length % blockSize == 0);

    auto entries = readTar(archive);
    assert(entries.length == 1);
    assert(entries[0].path == "dir/greeting.txt");
    assert(entries[0].type == EntryType.file);
    assert(entries[0].size == 9);
    assert(entries[0].content == cast(ubyte[]) "hello tar".dup);
}

@safe unittest
{
    // Long paths (> 100 bytes) trigger PAX extended headers and still round-trip.
    string longName;
    foreach (i; 0 .. 20)
        longName ~= "segment/";
    longName ~= "file.txt";
    assert(longName.length > 100);

    FileCollection c;
    c.addBuffer(cast(const(ubyte)[]) "payload", longName);
    auto entries = readTar(writeTar(c));
    assert(entries.length == 1);
    assert(entries[0].path == longName);
    assert(entries[0].content == cast(ubyte[]) "payload".dup);
}

@safe unittest
{
    import std.datetime.systime : SysTime;
    import phobos.data.compression.collection : EntryType, FileMetadata;

    // Directories and multiple entries preserve order and type.
    FileCollection c;
    FileMetadata dirMeta;
    dirMeta.type = EntryType.directory;
    c.addBuffer(null, "top", dirMeta);
    c.addBuffer(cast(const(ubyte)[]) "a", "top/a.txt");
    c.addBuffer(cast(const(ubyte)[]) "bb", "top/b.txt");

    auto entries = readTar(writeTar(c));
    assert(entries.length == 3);
    assert(entries[0].type == EntryType.directory);
    assert(entries[0].path == "top");
    assert(entries[1].path == "top/a.txt");
    assert(entries[2].content == cast(ubyte[]) "bb".dup);
}

@safe unittest
{
    import std.exception : assertThrown;

    // A corrupt header is reported rather than silently accepted.
    auto bad = new ubyte[blockSize];
    bad[] = 7;
    assertThrown!ArchiveException(readTar(bad));
}
