// Written in the D programming language.

/**
Exception hierarchy for the $(D phobos.data.compression) package.

All errors raised by the package derive from $(LREF CompressionException), so
callers can catch that single type to handle every failure mode, or catch a
more specific subclass when they need to distinguish codec failures from
malformed archives or unsafe archive entries.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.exception;

import std.exception : basicExceptionCtors;

/**
Base class for every exception thrown by the compression package.
*/
class CompressionException : Exception
{
    ///
    mixin basicExceptionCtors;
}

/**
Thrown when a codec (`store`, `deflate`, `zlib`, `gzip`, or `zstd`) fails to
compress or decompress a buffer or stream.
*/
class CodecException : CompressionException
{
    ///
    mixin basicExceptionCtors;
}

/**
Thrown when an archive is malformed or relies on a feature that the reader or
writer does not support.
*/
class ArchiveException : CompressionException
{
    ///
    mixin basicExceptionCtors;
}

/**
Thrown when extracting an archive entry would escape the destination directory
(a path-traversal, or "Zip Slip", attack) or when extraction would exceed the
configured size limits (a decompression bomb).
*/
class UnsafeArchiveEntryException : ArchiveException
{
    ///
    mixin basicExceptionCtors;
}

@safe unittest
{
    // The hierarchy allows catching either the specific type or the base.
    auto e = new UnsafeArchiveEntryException("nope");
    assert(cast(ArchiveException) e !is null);
    assert(cast(CompressionException) e !is null);
    assert(e.msg == "nope");
}
