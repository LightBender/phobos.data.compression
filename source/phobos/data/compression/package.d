// Written in the D programming language.

/**
A compression and decompression library candidate for Phobos 3.

The package is organised in layers:

$(UL
    $(LI $(MREF phobos, data, compression, exception) — the exception
        hierarchy shared by every module.)
    $(LI $(MREF phobos, data, compression, codec) — mode 1: direct, one-shot
        buffer compression and decompression.)
)

Additional modules for streaming, file collections, and the TAR/ZIP archive
formats are added by later phases and re-exported here.

Copyright: Copyright © 2026, Adam Wilson
License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
Authors:   Adam Wilson
*/
module phobos.data.compression;

public import phobos.data.compression.exception;
public import phobos.data.compression.codec;
public import phobos.data.compression.stream;
public import phobos.data.compression.collection;
public import phobos.data.compression.safety;
public import phobos.data.compression.tar;
public import phobos.data.compression.zip;
public import phobos.data.compression.gzfile;
public import phobos.data.compression.archive;
