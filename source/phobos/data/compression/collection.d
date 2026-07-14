// Written in the D programming language.

/**
A generic collection of files to be placed into an archive.

$(LREF FileCollection) is the common input to every archive writer in this
package (TAR and ZIP). It is deliberately format-agnostic: it merely records
$(I what) should go into the archive and $(I where) each item's bytes come
from, leaving the framing to the individual writers.

Two kinds of entry are supported:

$(UL
    $(LI $(B On-disk files), added with $(LREF FileCollection.addFile) or
        $(LREF FileCollection.addDirectory). The path is stored but the file
        is $(I not) read, and its metadata (size, modification time, POSIX
        mode, type) is resolved lazily the first time it is requested.)
    $(LI $(B In-memory buffers), added with $(LREF FileCollection.addBuffer).
        The bytes are held directly and carry caller-supplied metadata, or
        sensible defaults when none is given.)
)

On Windows, where POSIX permission bits are not available, files are given a
default mode ($(LREF defaultFileMode) or $(LREF defaultDirMode)).

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.collection;

import std.datetime.systime : Clock, SysTime;

/**
The kind of filesystem object an archive entry represents.
*/
enum EntryType
{
    file,      /// A regular file with byte content.
    directory, /// A directory; carries no content.
    symlink,   /// A symbolic link; carries a target path instead of content.
}

/// Default POSIX mode applied to regular files lacking explicit permissions.
enum uint defaultFileMode = 0b110_100_100; // octal 644

/// Default POSIX mode applied to directories lacking explicit permissions.
enum uint defaultDirMode = 0b111_101_101; // octal 755

/**
Metadata describing a single archive entry.
*/
struct FileMetadata
{
    /// The uncompressed size in bytes (0 for directories and symlinks).
    ulong size;

    /// The last-modification timestamp.
    SysTime modificationTime;

    /// The POSIX permission bits (low 12 bits, e.g. `0o644`).
    uint mode;

    /// The kind of entry.
    EntryType type;

    /// The link target, for `EntryType.symlink` entries only.
    string linkTarget;
}

/**
A single entry in a $(LREF FileCollection).

An entry is either backed by a path on disk or by an in-memory buffer; use
$(LREF isOnDisk) to distinguish them. Metadata for on-disk entries is resolved
lazily and cached.
*/
struct FileEntry
{
    private string _archivePath;
    private bool _onDisk;
    private string _diskPath;
    private const(ubyte)[] _data;
    private FileMetadata _meta;
    private bool _metaResolved;

    /// The normalised, forward-slashed path this entry occupies in the archive.
    string archivePath() const @safe nothrow pure
    {
        return _archivePath;
    }

    /// `true` if the entry's bytes come from a file on disk.
    bool isOnDisk() const @safe nothrow pure
    {
        return _onDisk;
    }

    /// The filesystem path of an on-disk entry (empty for buffer entries).
    string diskPath() const @safe nothrow pure
    {
        return _diskPath;
    }

    /**
    The entry's metadata, resolving on-disk metadata on first access.

    Returns: the resolved $(LREF FileMetadata).

    Throws: `Exception` (from `std.file`) if an on-disk entry cannot be stat'd.
    */
    FileMetadata metadata() @safe
    {
        if (!_metaResolved)
            resolveDiskMetadata();
        return _meta;
    }

    /// The entry's type, resolving on-disk metadata if necessary.
    EntryType type() @safe
    {
        return metadata().type;
    }

    /**
    Returns the entry's content as a newly allocated buffer.

    For on-disk files the file is read now; for buffer entries a copy of the
    stored bytes is returned. Directories and symlinks yield an empty slice.

    Returns: the uncompressed content bytes.

    Throws: `Exception` (from `std.file`) if an on-disk file cannot be read.
    */
    ubyte[] content() @safe
    {
        if (!_onDisk)
            return _data.dup;
        if (type() != EntryType.file)
            return null;
        return readFileBytes(_diskPath);
    }

    private void resolveDiskMetadata() @safe
    {
        import std.file : attrIsDir, attrIsSymlink, getLinkAttributes,
            getSize, timeLastModified;

        immutable attrs = getLinkAttributes(_diskPath);
        if (attrIsSymlink(attrs))
        {
            _meta.type = EntryType.symlink;
            _meta.linkTarget = readLinkSafe(_diskPath);
            _meta.size = 0;
        }
        else if (attrIsDir(attrs))
        {
            _meta.type = EntryType.directory;
            _meta.size = 0;
        }
        else
        {
            _meta.type = EntryType.file;
            _meta.size = getSize(_diskPath);
        }
        _meta.modificationTime = timeLastModified(_diskPath);
        _meta.mode = resolveMode(attrs, _meta.type);
        _metaResolved = true;
    }
}

/**
An ordered set of files and directories to be written to an archive.
*/
struct FileCollection
{
    private FileEntry[] _entries;

    /**
    Adds a file (or directory/symlink) that lives on disk.

    The path is recorded but not read; metadata is resolved lazily when the
    archive is built.

    Params:
        diskPath    = the filesystem path to the item.
        archivePath = the path the item should occupy inside the archive; when
                      `null`, the base name of `diskPath` is used.
    */
    void addFile(string diskPath, string archivePath = null) @safe
    {
        import std.path : baseName;

        auto name = archivePath is null ? baseName(diskPath) : archivePath;
        FileEntry e;
        e._archivePath = toArchivePath(name);
        e._onDisk = true;
        e._diskPath = diskPath;
        _entries ~= e;
    }

    /**
    Adds an in-memory buffer as a file entry.

    Params:
        data        = the file's content.
        archivePath = the path the file should occupy inside the archive.
        metadata    = optional metadata; unset fields are filled with defaults
                      (current time, `defaultFileMode`, and `data.length`).
    */
    void addBuffer(const(ubyte)[] data, string archivePath,
            FileMetadata metadata = FileMetadata.init) @safe
    {
        FileEntry e;
        e._archivePath = toArchivePath(archivePath);
        e._onDisk = false;
        e._data = data;
        e._meta = metadata;
        if (e._meta.modificationTime == SysTime.init)
            e._meta.modificationTime = Clock.currTime;
        if (e._meta.mode == 0)
            e._meta.mode = e._meta.type == EntryType.directory
                ? defaultDirMode : defaultFileMode;
        e._meta.size = data.length;
        e._metaResolved = true;
        _entries ~= e;
    }

    /**
    Recursively adds the contents of a directory on disk.

    Params:
        diskPath      = the directory to walk.
        archivePrefix = the archive path prefix for the added entries; when
                        `null`, the base name of `diskPath` is used.
        recursive     = whether to descend into subdirectories.
    */
    void addDirectory(string diskPath, string archivePrefix = null,
            bool recursive = true) @trusted
    {
        import std.file : dirEntries, DirEntry, SpanMode;
        import std.path : baseName, relativePath;

        auto prefix = archivePrefix is null ? baseName(diskPath) : archivePrefix;
        immutable span = recursive ? SpanMode.breadth : SpanMode.shallow;
        foreach (DirEntry de; dirEntries(diskPath, span))
        {
            auto rel = relativePath(de.name, diskPath);
            auto full = prefix.length ? prefix ~ "/" ~ rel : rel;
            FileEntry e;
            e._archivePath = toArchivePath(full);
            e._onDisk = true;
            e._diskPath = de.name;
            _entries ~= e;
        }
    }

    /// The number of entries in the collection.
    size_t length() const @safe nothrow pure
    {
        return _entries.length;
    }

    /// `true` if the collection holds no entries.
    bool empty() const @safe nothrow pure
    {
        return _entries.length == 0;
    }

    /// Accesses the entry at `index` by reference.
    ref FileEntry opIndex(size_t index) @safe nothrow pure return
    {
        return _entries[index];
    }

    /// Iterates the entries by reference, resolving metadata on demand.
    int opApply(scope int delegate(ref FileEntry) @safe dg) @safe
    {
        foreach (ref e; _entries)
        {
            if (auto r = dg(e))
                return r;
        }
        return 0;
    }
}

private string toArchivePath(string p) @safe
{
    import std.algorithm.iteration : filter;
    import std.array : array, join;
    import std.path : stripDrive;
    import std.string : replace, split;

    auto comps = p.stripDrive.replace("\\", "/").split("/")
        .filter!(c => c.length && c != "." && c != "..").array;
    return comps.join("/");
}

private ubyte[] readFileBytes(string path) @trusted
{
    import std.file : read;

    return cast(ubyte[]) read(path);
}

private uint resolveMode(uint attrs, EntryType type) @safe nothrow @nogc
{
    version (Posix)
        return attrs & 0b111_111_111_111; // low 12 bits: perms + setuid/gid/sticky
    else
        return type == EntryType.directory ? defaultDirMode : defaultFileMode;
}


private string readLinkSafe(string path) @safe
{
    version (Posix)
    {
        import std.file : readLink;

        try
            return readLink(path);
        catch (Exception)
            return null;
    }
    else
        return null;
}

@safe unittest
{
    // Buffer entries carry their bytes and get default metadata.
    FileCollection c;
    c.addBuffer(cast(const(ubyte)[]) "hello", "greeting.txt");
    assert(c.length == 1);
    assert(!c.empty);

    auto meta = c[0].metadata;
    assert(c[0].archivePath == "greeting.txt");
    assert(!c[0].isOnDisk);
    assert(meta.size == 5);
    assert(meta.type == EntryType.file);
    assert(meta.mode == defaultFileMode);
    assert(c[0].content == cast(ubyte[]) "hello".dup);
}

@safe unittest
{
    // Archive paths are normalised to forward slashes without leading roots.
    FileCollection c;
    c.addBuffer(null, "\\foo\\..\\bar\\baz.txt");
    assert(c[0].archivePath == "foo/bar/baz.txt");
}

@safe unittest
{
    import std.file : mkdir, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.conv : to;

    // On-disk entries resolve metadata lazily from the filesystem.
    auto dir = buildPath(tempDir, "pdc-collection-" ~ to!string(__LINE__));
    mkdir(dir);
    scope (exit)
        rmdirRecurse(dir);
    auto file = buildPath(dir, "data.bin");
    write(file, "0123456789");

    FileCollection c;
    c.addFile(file);
    assert(c[0].archivePath == "data.bin");
    assert(c[0].isOnDisk);
    auto meta = c[0].metadata;
    assert(meta.size == 10);
    assert(meta.type == EntryType.file);
    assert(c[0].content == cast(ubyte[]) "0123456789".dup);
}
