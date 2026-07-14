// Written in the D programming language.

/**
Filesystem-safety helpers shared by the archive extractor.

These functions implement the two protections applied during extraction:
rejecting entries that would escape the destination directory, and rejecting
archives that expand beyond configured limits. They are kept in their own
module, free of any codec dependency, so the security-critical logic can be
tested in isolation.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression.safety;

import phobos.data.compression.exception : UnsafeArchiveEntryException;

/**
Resolves `entryPath` against `destDir`, rejecting any attempt to escape it.

An entry is refused when it is absolute or contains a `..` component, and a
normalised-prefix check acts as a final backstop.

Params:
    destDir   = the extraction root.
    entryPath = the archive-relative path of the entry.

Returns: the safe, normalised destination path.

Throws: $(REF UnsafeArchiveEntryException, phobos,data,compression,exception)
        if the entry would be written outside `destDir`.
*/
string resolveSafePath(string destDir, string entryPath) @safe
{
    import std.algorithm.searching : startsWith;
    import std.path : buildNormalizedPath, dirSeparator, isAbsolute, pathSplitter;

    if (isAbsolute(entryPath))
        throw new UnsafeArchiveEntryException(
            "archive: absolute path in entry: " ~ entryPath);
    foreach (comp; pathSplitter(entryPath))
        if (comp == "..")
            throw new UnsafeArchiveEntryException(
                "archive: parent-directory reference in entry: " ~ entryPath);

    immutable normDest = buildNormalizedPath(destDir);
    immutable target = buildNormalizedPath(destDir, entryPath);
    if (target != normDest && !startsWith(target, normDest ~ dirSeparator))
        throw new UnsafeArchiveEntryException(
            "archive: entry escapes destination: " ~ entryPath);
    return target;
}

/**
Rejects extraction when the expanded size is dangerously large.

Params:
    inputSize     = the archive's own size in bytes.
    outputSize    = the total size the archive would expand to.
    maxRatio      = the maximum `outputSize / inputSize` ratio (0 disables).
    maxTotalBytes = an absolute cap on `outputSize` (0 disables).

Throws: $(REF UnsafeArchiveEntryException, phobos,data,compression,exception)
        if either limit is exceeded.
*/
void enforceExtractionLimits(ulong inputSize, ulong outputSize, double maxRatio,
        ulong maxTotalBytes) @safe
{
    if (maxTotalBytes > 0 && outputSize > maxTotalBytes)
        throw new UnsafeArchiveEntryException(
            "archive: extracted size exceeds maxTotalBytes");
    if (maxRatio > 0 && inputSize > 0
            && outputSize > cast(ulong)(inputSize * maxRatio))
        throw new UnsafeArchiveEntryException(
            "archive: compression ratio exceeds limit (possible bomb)");
}

@safe unittest
{
    import std.exception : assertNotThrown, assertThrown;
    import std.path : buildNormalizedPath;

    // Safe relative paths resolve under the destination.
    assert(resolveSafePath("dest", "a/b.txt") == buildNormalizedPath("dest", "a/b.txt"));
    assertNotThrown(resolveSafePath("dest", "nested/dir/file"));

    // Traversal and absolute paths are rejected.
    assertThrown!UnsafeArchiveEntryException(resolveSafePath("dest", "../evil"));
    assertThrown!UnsafeArchiveEntryException(resolveSafePath("dest", "a/../../b"));
    version (Posix)
        assertThrown!UnsafeArchiveEntryException(resolveSafePath("dest", "/etc/passwd"));
}

@safe unittest
{
    import std.exception : assertNotThrown, assertThrown;

    // The ratio guard catches an oversized expansion.
    assertThrown!UnsafeArchiveEntryException(
        enforceExtractionLimits(10, 1_000_000, 1000.0, 0));
    // A modest expansion is allowed.
    assertNotThrown(enforceExtractionLimits(1000, 2000, 1000.0, 0));
    // The absolute cap is honoured independently of the ratio.
    assertThrown!UnsafeArchiveEntryException(
        enforceExtractionLimits(1000, 5000, 0, 4000));
}
