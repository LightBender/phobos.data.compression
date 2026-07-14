// Written in the D programming language.

/**
A gzip (`.gz`) single-stream file API.

This wraps the RAII `GzFile` handle from `d-zlib-ng` in a type whose operations
throw a $(REF CodecException, phobos,data,compression,exception) on error
instead of returning a status value, matching the rest of this package. A gzip
file holds exactly one logical stream (it is not an archive of many files); for
multi-file bundling use $(MREF phobos, data, compression, archive).

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.gzfile;

import phobos.data.compression.exception : CodecException;
import zlibng : GzFile;

/**
A RAII handle to an open gzip file.

The handle is non-copyable and closes itself when it goes out of scope. Create
one with $(LREF openGzip).
*/
struct GzipFile
{
    private GzFile _file;

    @disable this(this);

    /// `true` while the file is open.
    bool isOpen() @safe
    {
        return _file.isOpen;
    }

    /**
    Reads up to `buffer.length` uncompressed bytes into `buffer`.

    Params:
        buffer = the destination buffer.

    Returns: the number of bytes read; `0` at end of file.

    Throws: $(REF CodecException, phobos,data,compression,exception) on error.
    */
    size_t read(ubyte[] buffer) @safe
    {
        auto r = _file.read(buffer);
        if (r.isErr)
            throw new CodecException(r.message);
        return r.value;
    }

    /**
    Reads the entire remaining file into a newly allocated buffer.

    Params:
        chunkSize = the size of each internal read.

    Returns: all remaining uncompressed bytes.

    Throws: $(REF CodecException, phobos,data,compression,exception) on error.
    */
    ubyte[] readAll(size_t chunkSize = 64 * 1024) @safe
    {
        ubyte[] result;
        auto buffer = new ubyte[chunkSize];
        for (;;)
        {
            immutable n = read(buffer);
            if (n == 0)
                break;
            result ~= buffer[0 .. n];
        }
        return result;
    }

    /**
    Writes `data` to the file as uncompressed input.

    Params:
        data = the bytes to compress and store.

    Returns: the number of bytes written.

    Throws: $(REF CodecException, phobos,data,compression,exception) on error.
    */
    size_t write(const(ubyte)[] data) @safe
    {
        if (data.length == 0)
            return 0;
        auto r = _file.write(data);
        if (r.isErr)
            throw new CodecException(r.message);
        return r.value;
    }

    /// Writes the text `s` to the file. Convenience over $(LREF write).
    size_t writeString(const(char)[] s) @safe
    {
        return write(cast(const(ubyte)[]) s);
    }

    /// `true` once end of file has been reached while reading.
    bool eof() @safe
    {
        return _file.eof;
    }

    /**
    Explicitly closes the file, flushing any pending output.

    Throws: $(REF CodecException, phobos,data,compression,exception) on error.
    */
    void close() @safe
    {
        auto r = _file.close();
        if (r.isErr)
            throw new CodecException(r.message);
    }
}

/**
Opens a gzip file.

Params:
    path = the filesystem path.
    mode = an `fopen`-style mode string, e.g. `"rb"`, `"wb"`, or `"wb9"`
           (write at level 9).

Returns: an open $(LREF GzipFile).

Throws: $(REF CodecException, phobos,data,compression,exception) if the file
        cannot be opened.
*/
GzipFile openGzip(const(char)[] path, const(char)[] mode = "rb") @safe
{
    import core.lifetime : move;
    import zlibng : gzopen;

    auto r = gzopen(path, mode);
    if (r.isErr)
        throw new CodecException(r.message);
    GzipFile f;
    f._file = move(r.value);
    return f;
}
