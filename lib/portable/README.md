# portable

Building blocks of the compiler, its second class path beside `src`. This directory is registered with the standard library source
roots, so programs Haxeon compiles import them as standard library too. They were kept apart so that stock Haxe could compile them,
which it no longer does (docs/DEVELOPMENT.md, "What `src/` may use"):

- `portable.Collector`: collects, reads the collector's counts and takes censuses and heap dumps (`std.memory.Collector`).
- `portable.ContentDigest`: SHA-256.
- `portable.WideDigest`: a fast 128-bit digest, to tell values apart by what was fed in; not cryptographic.
- `portable.FileStamp`: a file's size, times, inode and device, to tell whether it was written between two looks.
- `portable.Lz4`: LZ4 blocks, compressed and decompressed by native C LZ4 on HashLink and AOT C, with pure-Haxe decoding fallback.
- `portable.CurrentThread`: names the calling thread, and asks the system to run it as interactive work.
- `portable.ProcessDebug`: attaches to another process and reads and writes its memory and registers, for `haxeon debug-adapter`.
- `portable.io`: byte sinks, segmented bytes, file trees, directory creation and listing (`Directories`) and quoting for a shell
  (`ShellQuote`).
- `portable.toml`: a TOML 1.0 reader (`TomlParser.parse`, giving the values `haxe.Json.parse` gives for JSON, with `TomlDateTime` for dates
  and `TomlError` with the line and column) and writer (`TomlPrinter.print`). Project manifests (`haxeon.toml`) are read with it.
