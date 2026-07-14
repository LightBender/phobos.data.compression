// Written in the D programming language.

/**
Incremental (streaming) compression and decompression (mode 2).

Unlike the one-shot functions in $(MREF phobos, data, compression, codec), the
types here consume and produce data in pieces, so a caller never needs the
whole input (or output) in memory at once. This is what a socket-oriented
workflow wants: feed each received buffer to $(LREF Compressor.put) (or
$(LREF Decompressor.put)) and forward whatever bytes come back, then call
$(LREF Compressor.finish) once the source is exhausted.

Two layers are offered:

$(UL
    $(LI $(LREF Compressor) and $(LREF Decompressor) — stateful, non-copyable
        RAII contexts with `put`/`finish`.)
    $(LI $(LREF byCompressedChunk) and $(LREF byDecompressedChunk) — lazy
        input-range adapters that drive a context over a range of byte
        chunks, for pipeline-style code.)
)

Both layers preserve a single logical stream across all chunks, so the
compressor keeps its full context window rather than restarting per buffer.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.stream;

import phobos.data.compression.codec : Codec, defaultLevel;
import phobos.data.compression.exception : CodecException;
import std.range.primitives : ElementType, isInputRange;
import zlibng : Deflator, Format, Inflator;
import zstd : ZstdCompressor = Compressor, ZstdDecompressor = Decompressor;

/**
A stateful, non-copyable streaming compressor.

Construct one for a given $(REF Codec, phobos,data,compression,codec), push
input through $(LREF put) as it arrives, and call $(LREF finish) to flush and
terminate the stream. The context owns its native resources and frees them
when it goes out of scope.
*/
struct Compressor
{
    private Codec _codec;
    private ZstdCompressor _zstd;
    private Deflator _zlib;

    @disable this(this);

    /**
    Creates a compressor for `codec`.

    Params:
        codec = the algorithm to apply.
        level = the compression level, or `defaultLevel` for the codec default.

    Throws: $(REF CodecException, phobos,data,compression,exception) if the
            underlying context cannot be created.
    */
    this(Codec codec, int level = defaultLevel) @safe
    {
        _codec = codec;
        final switch (codec)
        {
            case Codec.store:
                break;
            case Codec.deflate:
                initZlib(Format.raw, level);
                break;
            case Codec.zlib:
                initZlib(Format.zlib, level);
                break;
            case Codec.gzip:
                initZlib(Format.gzip, level);
                break;
            case Codec.zstd:
                initZstd(level);
                break;
        }
    }

    /**
    Compresses `chunk`, returning whatever output is available so far.

    The returned slice may be empty when the codec is still buffering; the
    remaining bytes are produced by $(LREF finish).

    Params:
        chunk = the next slice of input.

    Returns: a newly allocated buffer of compressed bytes (possibly empty).

    Throws: $(REF CodecException, phobos,data,compression,exception) on failure.
    */
    ubyte[] put(const(ubyte)[] chunk) @safe
    {
        final switch (_codec)
        {
            case Codec.store:
                return chunk.dup;
            case Codec.deflate:
            case Codec.zlib:
            case Codec.gzip:
                auto r = _zlib.compress(chunk);
                if (r.isErr)
                    throw new CodecException(r.message);
                return r.value;
            case Codec.zstd:
                return zstdDrive(chunk, false);
        }
    }

    /**
    Compresses any final `chunk` and terminates the stream.

    After this call the compressor has produced a complete, self-contained
    stream and should not be reused.

    Params:
        chunk = an optional final slice of input.

    Returns: the remaining compressed bytes.

    Throws: $(REF CodecException, phobos,data,compression,exception) on failure.
    */
    ubyte[] finish(const(ubyte)[] chunk = null) @safe
    {
        final switch (_codec)
        {
            case Codec.store:
                return chunk is null ? null : chunk.dup;
            case Codec.deflate:
            case Codec.zlib:
            case Codec.gzip:
                auto r = _zlib.finish(chunk);
                if (r.isErr)
                    throw new CodecException(r.message);
                return r.value;
            case Codec.zstd:
                return zstdDrive(chunk, true);
        }
    }

    private void initZlib(Format format, int level) @safe
    {
        import core.lifetime : move;
        import zlibng : createDeflator, CompressionLevel;

        immutable lvl = level == defaultLevel
            ? cast(int) CompressionLevel.default_ : level;
        auto dr = createDeflator(lvl, format);
        if (dr.isErr)
            throw new CodecException(dr.message);
        _zlib = move(dr.value);
    }

    private void initZstd(int level) @safe
    {
        import core.lifetime : move;
        import zstd : createCompressor;

        auto cr = createCompressor();
        if (cr.isErr)
            throw new CodecException(cr.message);
        if (level != defaultLevel)
        {
            auto sr = cr.value.setCompressionLevel(level);
            if (sr.isErr)
                throw new CodecException(sr.message);
        }
        _zstd = move(cr.value);
    }

    private ubyte[] zstdDrive(const(ubyte)[] input, bool end) @trusted
    {
        import etc.c.zstd.zstd : ZSTD_CStreamOutSize, ZSTD_EndDirective,
            ZSTD_inBuffer, ZSTD_outBuffer;

        immutable endOp = end
            ? ZSTD_EndDirective.ZSTD_e_end : ZSTD_EndDirective.ZSTD_e_continue;
        auto outChunk = new ubyte[ZSTD_CStreamOutSize()];
        ubyte[] outBytes;
        auto inBuf = ZSTD_inBuffer(input.ptr, input.length, 0);
        for (;;)
        {
            auto outBuf = ZSTD_outBuffer(outChunk.ptr, outChunk.length, 0);
            auto step = _zstd.compressStream(inBuf, outBuf, endOp);
            if (step.isErr)
                throw new CodecException(step.message);
            if (outBuf.pos)
                outBytes ~= outChunk[0 .. outBuf.pos];
            if (end)
            {
                if (step.value == 0)
                    break;
            }
            else if (inBuf.pos >= inBuf.size)
                break;
        }
        return outBytes;
    }
}

/**
A stateful, non-copyable streaming decompressor.

Construct one for the $(REF Codec, phobos,data,compression,codec) that produced
the stream, then feed compressed input through $(LREF put) in any chunking; the
decompressor tolerates arbitrary buffer boundaries.
*/
struct Decompressor
{
    private Codec _codec;
    private ZstdDecompressor _zstd;
    private Inflator _zlib;

    @disable this(this);

    /**
    Creates a decompressor for `codec`.

    Params:
        codec = the algorithm that produced the stream.

    Throws: $(REF CodecException, phobos,data,compression,exception) if the
            underlying context cannot be created.
    */
    this(Codec codec) @safe
    {
        _codec = codec;
        final switch (codec)
        {
            case Codec.store:
                break;
            case Codec.deflate:
                initZlib(Format.raw);
                break;
            case Codec.zlib:
                initZlib(Format.zlib);
                break;
            case Codec.gzip:
                initZlib(Format.gzip);
                break;
            case Codec.zstd:
                initZstd();
                break;
        }
    }

    /**
    Decompresses `chunk`, returning every byte produced so far.

    Params:
        chunk = the next slice of compressed input.

    Returns: a newly allocated buffer of decompressed bytes (possibly empty).

    Throws: $(REF CodecException, phobos,data,compression,exception) if the
            input is corrupt.
    */
    ubyte[] put(const(ubyte)[] chunk) @safe
    {
        final switch (_codec)
        {
            case Codec.store:
                return chunk.dup;
            case Codec.deflate:
            case Codec.zlib:
            case Codec.gzip:
                auto r = _zlib.inflate(chunk);
                if (r.isErr)
                    throw new CodecException(r.message);
                return r.value;
            case Codec.zstd:
                return zstdDrive(chunk);
        }
    }

    /**
    Decompresses any final `chunk` and returns the remaining output.

    Params:
        chunk = an optional final slice of compressed input.

    Returns: the remaining decompressed bytes.

    Throws: $(REF CodecException, phobos,data,compression,exception) if the
            input is corrupt.
    */
    ubyte[] finish(const(ubyte)[] chunk = null) @safe
    {
        return chunk is null ? null : put(chunk);
    }

    private void initZlib(Format format) @safe
    {
        import core.lifetime : move;
        import zlibng : createInflator;

        auto ir = createInflator(format);
        if (ir.isErr)
            throw new CodecException(ir.message);
        _zlib = move(ir.value);
    }

    private void initZstd() @safe
    {
        import core.lifetime : move;
        import zstd : createDecompressor;

        auto dr = createDecompressor();
        if (dr.isErr)
            throw new CodecException(dr.message);
        _zstd = move(dr.value);
    }

    private ubyte[] zstdDrive(const(ubyte)[] input) @trusted
    {
        import etc.c.zstd.zstd : ZSTD_DStreamOutSize, ZSTD_inBuffer,
            ZSTD_outBuffer;

        auto outChunk = new ubyte[ZSTD_DStreamOutSize()];
        ubyte[] outBytes;
        auto inBuf = ZSTD_inBuffer(input.ptr, input.length, 0);
        while (inBuf.pos < inBuf.size)
        {
            auto outBuf = ZSTD_outBuffer(outChunk.ptr, outChunk.length, 0);
            auto step = _zstd.decompressStream(inBuf, outBuf);
            if (step.isErr)
                throw new CodecException(step.message);
            if (outBuf.pos)
                outBytes ~= outChunk[0 .. outBuf.pos];
        }
        return outBytes;
    }
}

/**
Lazily compresses a range of byte chunks.

The result is a single-pass input range whose elements are buffers of
compressed bytes. Empty intermediate outputs are skipped, and the terminating
flush is emitted as the final element(s).

Params:
    source = an input range whose elements convert to `const(ubyte)[]`.
    codec  = the algorithm to apply.
    level  = the compression level, or `defaultLevel` for the codec default.

Returns: an input range of `ubyte[]` compressed chunks.
*/
auto byCompressedChunk(R)(R source, Codec codec, int level = defaultLevel)
if (isInputRange!R && is(ElementType!R : const(ubyte)[]))
{
    static struct State
    {
        Compressor comp;
        R source;
        ubyte[] front;
        bool empty;
        bool finished;

        void advance()
        {
            for (;;)
            {
                if (!source.empty)
                {
                    auto outp = comp.put(source.front);
                    source.popFront();
                    if (outp.length)
                    {
                        front = outp;
                        return;
                    }
                    continue;
                }
                if (!finished)
                {
                    finished = true;
                    auto tail = comp.finish();
                    if (tail.length)
                    {
                        front = tail;
                        return;
                    }
                }
                front = null;
                empty = true;
                return;
            }
        }
    }

    static struct ChunkRange
    {
        private State* _st;
        bool empty() const { return _st.empty; }
        ubyte[] front() { return _st.front; }
        void popFront() { _st.advance(); }
    }

    auto st = new State;
    st.comp = Compressor(codec, level);
    st.source = source;
    st.advance();
    return ChunkRange(st);
}

/**
Lazily decompresses a range of byte chunks.

The result is a single-pass input range whose elements are buffers of
decompressed bytes.

Params:
    source = an input range of compressed chunks convertible to `const(ubyte)[]`.
    codec  = the algorithm that produced the stream.

Returns: an input range of `ubyte[]` decompressed chunks.
*/
auto byDecompressedChunk(R)(R source, Codec codec)
if (isInputRange!R && is(ElementType!R : const(ubyte)[]))
{
    static struct State
    {
        Decompressor decomp;
        R source;
        ubyte[] front;
        bool empty;

        void advance()
        {
            for (;;)
            {
                if (source.empty)
                {
                    front = null;
                    empty = true;
                    return;
                }
                auto outp = decomp.put(source.front);
                source.popFront();
                if (outp.length)
                {
                    front = outp;
                    return;
                }
            }
        }
    }

    static struct ChunkRange
    {
        private State* _st;
        bool empty() const { return _st.empty; }
        ubyte[] front() { return _st.front; }
        void popFront() { _st.advance(); }
    }

    auto st = new State;
    st.decomp = Decompressor(codec);
    st.source = source;
    st.advance();
    return ChunkRange(st);
}

@safe unittest
{
    import phobos.data.compression.codec : Codec;
    import std.algorithm.comparison : min;

    // Stateful streaming round-trips every codec across chunk boundaries.
    ubyte[] data;
    foreach (i; 0 .. 4000)
        data ~= cast(ubyte)('a' + (i % 26));

    foreach (codec; [Codec.store, Codec.deflate, Codec.zlib, Codec.gzip, Codec.zstd])
    {
        auto comp = Compressor(codec);
        ubyte[] packed;
        for (size_t i = 0; i < data.length; i += 500)
            packed ~= comp.put(data[i .. min(i + 500, data.length)]);
        packed ~= comp.finish();

        auto decomp = Decompressor(codec);
        ubyte[] restored;
        for (size_t i = 0; i < packed.length; i += 250)
            restored ~= decomp.put(packed[i .. min(i + 250, packed.length)]);
        restored ~= decomp.finish();

        assert(restored == data, "streaming round-trip failed");
    }
}

@safe unittest
{
    import phobos.data.compression.codec : Codec;
    import std.array : join;
    import std.range : chunks;

    // The range adapters round-trip through a lazy pipeline.
    ubyte[] data;
    foreach (i; 0 .. 3000)
        data ~= cast(ubyte)('0' + (i % 10));

    foreach (codec; [Codec.deflate, Codec.gzip, Codec.zstd])
    {
        auto packed = data.chunks(128).byCompressedChunk(codec).join;
        auto restored = packed.chunks(64).byDecompressedChunk(codec).join;
        assert(restored == data, "range round-trip failed");
    }
}
