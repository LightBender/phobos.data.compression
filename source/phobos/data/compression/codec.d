// Written in the D programming language.

/**
Direct, one-shot buffer compression and decompression (mode 1).

This module provides the lowest-level entry points of the package: functions
that take a byte slice and return a newly allocated byte slice, with the
algorithm selected through the $(LREF Codec) enumeration. No file handling or
archive framing is involved.

The heavy lifting is delegated to the $(LINK2 https://code.dlang.org/packages/d-zstd, d-zstd)
and $(LINK2 https://code.dlang.org/packages/d-zlib-ng, d-zlib-ng) libraries.
Those libraries report failure through a non-throwing `Result` value; this
module converts such failures into a thrown $(REF CodecException, phobos,data,compression,exception).

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.codec;

import phobos.data.compression.exception : CodecException;
import zlibng : Format;

/**
The compression algorithm applied to a buffer, stream, or archive entry.
*/
enum Codec
{
    store,   /// No compression; the bytes are stored verbatim.
    deflate, /// Raw DEFLATE with no container (RFC 1951).
    zlib,    /// A zlib container around DEFLATE (RFC 1950).
    gzip,    /// A gzip container around DEFLATE (RFC 1952).
    zstd,    /// Zstandard.
}

/**
Sentinel compression level meaning "use the codec's own default level".

Passing this value keeps each codec's recommended default (level 6 for the
zlib family, level 3 for Zstandard) rather than forcing a fixed number.
*/
enum int defaultLevel = int.min;

/**
Compresses `data` in a single step using the selected `codec`.

Params:
    data  = the raw bytes to compress.
    codec = the algorithm to apply.
    level = the compression level, or $(LREF defaultLevel) for the codec's
            own default. The meaningful range is codec specific (0–9 for the
            zlib family; see the Zstandard documentation for its range).

Returns: a newly allocated buffer holding the compressed bytes.

Throws: $(REF CodecException, phobos,data,compression,exception) if the
        underlying codec reports an error.
*/
ubyte[] compress(const(ubyte)[] data, Codec codec, int level = defaultLevel) @safe
{
    final switch (codec)
    {
        case Codec.store:
            return data.dup;
        case Codec.deflate:
            return deflateCompress(data, Format.raw, level);
        case Codec.zlib:
            return deflateCompress(data, Format.zlib, level);
        case Codec.gzip:
            return deflateCompress(data, Format.gzip, level);
        case Codec.zstd:
            return zstdCompress(data, level);
    }
}

/**
Decompresses `data` that was produced with the matching `codec`.

Params:
    data  = the compressed bytes.
    codec = the algorithm that produced `data`.

Returns: a newly allocated buffer holding the decompressed bytes.

Throws: $(REF CodecException, phobos,data,compression,exception) if `data` is
        corrupt or was produced with a different codec.
*/
ubyte[] decompress(const(ubyte)[] data, Codec codec) @safe
{
    final switch (codec)
    {
        case Codec.store:
            return data.dup;
        case Codec.deflate:
            return inflateDecompress(data, Format.raw);
        case Codec.zlib:
            return inflateDecompress(data, Format.zlib);
        case Codec.gzip:
            return inflateDecompress(data, Format.gzip);
        case Codec.zstd:
            return zstdDecompress(data);
    }
}

private ubyte[] deflateCompress(const(ubyte)[] data, Format format, int level) @safe
{
    import zlibng : createDeflator, CompressionLevel;

    immutable lvl = level == defaultLevel
        ? cast(int) CompressionLevel.default_ : level;
    auto dr = createDeflator(lvl, format);
    if (dr.isErr)
        throw new CodecException(dr.message);

    auto produced = dr.value.compress(data);
    if (produced.isErr)
        throw new CodecException(produced.message);
    auto tail = dr.value.finish();
    if (tail.isErr)
        throw new CodecException(tail.message);

    return produced.value ~ tail.value;
}

private ubyte[] inflateDecompress(const(ubyte)[] data, Format format) @safe
{
    import zlibng : uncompress;

    auto r = uncompress(data, format);
    if (r.isErr)
        throw new CodecException(r.message);
    return r.value;
}

private ubyte[] zstdCompress(const(ubyte)[] data, int level) @safe
{
    import zstd : compress;

    auto r = level == defaultLevel ? compress(data) : compress(data, level);
    if (r.isErr)
        throw new CodecException(r.message);
    return r.value;
}

private ubyte[] zstdDecompress(const(ubyte)[] data) @safe
{
    import zstd : decompress;

    auto r = decompress(data);
    if (r.isErr)
        throw new CodecException(r.message);
    return r.value;
}

@safe unittest
{
    import std.string : representation;

    // Every codec round-trips an identical payload.
    auto data = "compress me, compress me, compress me!".representation.dup;
    foreach (codec; [Codec.store, Codec.deflate, Codec.zlib, Codec.gzip, Codec.zstd])
    {
        auto packed = compress(data, codec);
        auto restored = decompress(packed, codec);
        assert(restored == data, "round-trip failed");
    }
}

@safe unittest
{
    import std.string : representation;

    // An explicit level is honoured and still round-trips.
    auto data = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".representation.dup;
    auto packed = compress(data, Codec.zstd, 19);
    assert(decompress(packed, Codec.zstd) == data);
}

@safe unittest
{
    import std.exception : assertThrown;

    // Corrupt input surfaces as a CodecException rather than a crash.
    ubyte[] garbage = [9, 9, 9, 9, 9, 9, 9, 9];
    assertThrown!CodecException(decompress(garbage, Codec.zstd));
}
