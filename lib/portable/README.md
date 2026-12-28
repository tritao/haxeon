# portable

Portable building blocks that both builds of the compiler compile: the stock Haxe build (`haxe -hl`, class path `src` plus this
one) and the Haxeon build (this directory is registered with the standard library source roots, so programs Haxeon compiles import
them as standard library too). The packages contain no `haxe.*` types of their own, so they can sit beside the standard library of
either compiler:

- `portable.Collector`: collects, reads the collector's counts and takes censuses and heap dumps (`std.memory.Collector` under
  Haxeon, the natives bound directly under stock Haxe).
- `portable.ContentDigest`: SHA-256.
- `portable.WideDigest`: a fast 128-bit digest, to tell values apart by what was fed in; not cryptographic.
- `portable.FileStamp`: a file's size, times, inode and device, to tell whether it was written between two looks.
- `portable.Lz4`: LZ4 blocks, compressed and decompressed by native C LZ4 on HashLink and AOT C, with pure-Haxe decoding fallback.
- `portable.CurrentThread`: names the calling thread, and asks the system to run it as interactive work, under either
  compiler.
- `portable.io`: byte sinks, segmented bytes, file trees, directory creation and listing (`Directories`) and quoting for a shell
  (`ShellQuote`).
- `portable.toml`: a TOML 1.0 reader (`TomlParser.parse`, giving the values `haxe.Json.parse` gives for JSON, with `TomlDateTime` for dates
  and `TomlError` with the line and column) and writer (`TomlPrinter.print`). Project manifests (`haxeon.toml`) are read with it.
