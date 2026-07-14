# phobos-data-compression

A candidate compression and decompression library for the [D programming
language](https://dlang.org)'s **Phobos 3** standard library.

It provides one cohesive, `@safe`, exception-based API over two fast native
backends — [Zstandard](https://github.com/facebook/zstd) (via
[`d-zstd`](https://code.dlang.org/packages/d-zstd)) and
[zlib-ng](https://github.com/zlib-ng/zlib-ng) (via
[`d-zlib-ng`](https://code.dlang.org/packages/d-zlib-ng)) — and layers the TAR
and ZIP archive formats on top of them.

> **Project status:** experimental candidate proposed for inclusion in Phobos
> 3. The API may still change.

## Features

- **Three usage modes**
  - Direct one-shot `ubyte[]` compression/decompression.
  - Incremental **streaming** (a stateful context *and* a lazy range adapter) —
    ideal for sockets, where the whole payload is never in memory at once.
  - **Archive files** built from a generic file collection.
- **Codecs:** `store`, raw `deflate`, `zlib`, `gzip`, and `zstd`.
- **Archive formats:** POSIX **TAR** (ustar + PAX, with an outer whole-stream
  codec) and **ZIP** (per-entry `store`/`deflate`/`zstd`, with **ZIP64**
  support). Reads and writes are interoperable with standard tools (`tar`,
  `unzip`, `Expand-Archive`, `Compress-Archive`).
- **gzip files:** a small RAII `.gz` file API.
- **Safety first:** extraction is guarded against path traversal
  ("Zip Slip") and decompression bombs; the public surface is `@safe` and
  reports failures as exceptions.

## Requirements

- A D compiler (DMD or LDC) and [DUB](https://dub.pm).
- For the first build only, the native backends are compiled from source, which
  needs CMake and a C toolchain (MSVC on Windows; `cc`/`gcc`/`clang` on POSIX).
  The results are cached for subsequent builds.

## Installation

Add the package with DUB:

```console
dub add phobos-data-compression
```

or declare it manually:

```sdl
# dub.sdl
dependency "phobos-data-compression" version="~>1.0.0"
```

```json
// dub.json
"dependencies": {
    "phobos-data-compression": "~>1.0.0"
}
```

Then import everything through the package module:

```d
import phobos.data.compression;
```

## Usage

### Mode 1 — direct buffers

```d
import phobos.data.compression;

ubyte[] data = cast(ubyte[]) "some data to compress".dup;

ubyte[] packed   = compress(data, Codec.zstd);      // also: gzip, zlib, deflate, store
ubyte[] restored = decompress(packed, Codec.zstd);
assert(restored == data);

// Pick a specific level, or leave it at the codec default.
ubyte[] best = compress(data, Codec.gzip, 9);
```

### Mode 2 — streaming

Use a stateful context when you receive data in pieces (for example, from a
socket):

```d
import phobos.data.compression;

auto comp = Compressor(Codec.gzip);
ubyte[] wire;
wire ~= comp.put(firstChunk);
wire ~= comp.put(secondChunk);
wire ~= comp.finish();            // flush and terminate the stream

auto dec = Decompressor(Codec.gzip);
ubyte[] restored;
restored ~= dec.put(wire[0 .. $ / 2]);   // any chunk boundaries are fine
restored ~= dec.put(wire[$ / 2 .. $]);
restored ~= dec.finish();
```

Or drive it as a lazy range pipeline:

```d
import phobos.data.compression;
import std.array : join;
import std.range : chunks;

auto packed   = data.chunks(64 * 1024).byCompressedChunk(Codec.zstd).join;
auto restored = packed.chunks(64 * 1024).byDecompressedChunk(Codec.zstd).join;
assert(restored == data);
```

### Mode 3 — archive files

A `FileCollection` describes *what* goes into an archive. On-disk files are
referenced by path (their bytes and metadata are read lazily, only when the
archive is built); in-memory buffers are stored directly with default metadata.

```d
import phobos.data.compression;

FileCollection files;
files.addFile("build/app.exe");                 // on disk; metadata read lazily
files.addFile("README.md", "docs/README.md");   // custom path inside the archive
files.addBuffer(cast(const(ubyte)[]) "generated\n", "notes.txt"); // in memory
files.addDirectory("assets");                    // recurse a directory tree

// TAR bundled and zstd-compressed as a whole stream -> release.tar.zst
createArchive(files, "release.tar.zst", ArchiveFormat.tar, Codec.zstd);

// TAR + gzip -> release.tar.gz
createArchive(files, "release.tar.gz", ArchiveFormat.tar, Codec.gzip);

// ZIP with per-entry deflate
createArchive(files, "release.zip", ArchiveFormat.zip, Codec.deflate);

// ...or build the archive into a buffer instead of a file
ubyte[] zipBytes = createArchive(files, ArchiveFormat.zip, Codec.deflate);
```

Extraction auto-detects the format and outer codec from the archive's magic
bytes and restores the directory structure and metadata:

```d
extractArchive("release.tar.zst", "out/");
```

Untrusted archives can be extracted with explicit limits:

```d
ExtractOptions opts;
opts.maxCompressionRatio = 200;      // reject > 200x expansion (0 disables)
opts.maxTotalBytes = 1024UL ^^ 3;    // and cap total output at 1 GiB (0 disables)
extractArchive("untrusted.zip", "out/", opts);
```

Any entry that would escape the destination directory raises an
`UnsafeArchiveEntryException`; the same type is used when a bomb limit is hit.

### gzip files

```d
import phobos.data.compression;

auto w = openGzip("data.gz", "wb9");   // fopen-style mode; "wb9" = write, level 9
w.writeString("hello gzip\n");
w.close();

auto r = openGzip("data.gz", "rb");
ubyte[] all = r.readAll();
r.close();
```

### Error handling

Every failure is reported as an exception derived from `CompressionException`:

```d
import phobos.data.compression;
import std.stdio : writeln;

try
    auto x = decompress(corruptBytes, Codec.zstd);
catch (CodecException e)
    writeln("decode failed: ", e.msg);
```

| Exception | Raised when |
| --- | --- |
| `CompressionException` | base type for everything below |
| `CodecException` | a codec fails to compress or decompress |
| `ArchiveException` | an archive is malformed or unsupported |
| `UnsafeArchiveEntryException` | an entry escapes the destination, or a bomb limit is exceeded |

## Using the raw C API

Because this package depends on `d-zstd` and `d-zlib-ng`, their hand-written 1:1
C bindings are available to you transitively when you need the lowest-level
control.

Zstandard (`etc.c.zstd`):

```d
import etc.c.zstd.zstd;
import std.stdio : writeln;
import std.string : fromStringz;

ubyte[] src = cast(ubyte[]) "hello".dup;
auto dst = new ubyte[ZSTD_compressBound(src.length)];
const n = ZSTD_compress(dst.ptr, dst.length, src.ptr, src.length, 3);
if (ZSTD_isError(n))
    writeln(fromStringz(ZSTD_getErrorName(n)));
```

zlib-ng (`etc.c.zlibng`):

```d
import etc.c.zlibng;

ubyte[] src = cast(ubyte[]) "hello".dup;
auto dst = new ubyte[zng_compressBound(src.length)];
size_t dstLen = dst.length;
const rc = zng_compress2(dst.ptr, &dstLen, src.ptr, src.length, Z_BEST_COMPRESSION);
assert(rc == Z_OK);
```

## Format and codec support

| Codec | Container written | Notes |
| --- | --- | --- |
| `Codec.store` | none | bytes copied verbatim |
| `Codec.deflate` | raw DEFLATE (RFC 1951) | |
| `Codec.zlib` | zlib (RFC 1950) | |
| `Codec.gzip` | gzip (RFC 1952) | |
| `Codec.zstd` | Zstandard | |

| Archive | Compression | Details |
| --- | --- | --- |
| `ArchiveFormat.tar` | outer whole-stream codec (`store`/`gzip`/`zstd`) | ustar + PAX extended headers |
| `ArchiveFormat.zip` | per-entry (`store`/`deflate`/`zstd`) | central directory + ZIP64 |

## Module overview

| Module | Responsibility |
| --- | --- |
| `phobos.data.compression.codec` | one-shot buffer compression (mode 1) |
| `phobos.data.compression.stream` | streaming contexts and range adapters (mode 2) |
| `phobos.data.compression.collection` | `FileCollection` / `FileEntry` / `FileMetadata` |
| `phobos.data.compression.tar` | TAR reader/writer |
| `phobos.data.compression.zip` | ZIP reader/writer |
| `phobos.data.compression.gzfile` | gzip file API |
| `phobos.data.compression.archive` | high-level create/extract (mode 3) |
| `phobos.data.compression.safety` | path-traversal and bomb guards |
| `phobos.data.compression.exception` | exception hierarchy |

## Building and testing

```console
dub build
dub test
```

The test suite covers every codec and archive format, streaming across
arbitrary chunk boundaries, ZIP64, metadata round-trips, and the security
guards.

## Contributing

Contributions are welcome via pull requests. Please:

- Follow the [D style guide](https://dlang.org/dstyle.html) and the additional
  Phobos requirements (four-space indent, braces on their own line, documented
  public symbols, `unittest` blocks, alphabetically ordered attributes).
- Keep the public API `@safe` and exception-based.
- Run `dub test` before submitting.

**LLM-assisted contributions:** if you use a Large Language Model (GitHub
Copilot, ChatGPT, Claude, etc.) to generate or substantially assist with your
contribution, you **must** include the exact prompt(s) you used in the
[`PROMPTS.txt`](PROMPTS.txt) file at the repository root.

## License

Distributed under the [Boost Software License 1.0](LICENSE). The vendored native
libraries retain their own licenses: Zstandard (BSD-3-Clause / GPLv2) and
zlib-ng (zlib license).
