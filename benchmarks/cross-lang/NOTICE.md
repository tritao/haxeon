# Third-party benchmark sources

The `*.hx`, `*.cs`, `*.dart` programs and `*_out` expected outputs here (except
`hello`, which is our own) are copied unmodified from
[hanabi1224/Programming-Language-Benchmarks](https://github.com/hanabi1224/Programming-Language-Benchmarks)
(`bench/algorithm/<problem>/`), MIT licensed (`LICENSE.plb-mit`). Programs that
originate from The Computer Language Benchmarks Game keep their Revised BSD
header. Not vendored: `json-serde` (needs input files and NuGet/pub packages).

## Go, Rust, Zig, Nim, Blood, Zena, JavaScript (Porffor, Node, Bun) and Lua programs

The `*.go`, `*.rs`, `*.zig`, `*.nim`, `*.blood`, `*.zena`, `*.js` and `*.lua` programs were written for this repository after the
algorithms of the same problems. They follow the Haxe sources: single-threaded,
the same data structures where the language has them, and only the standard
library. `lru/1.rs` links its entries by index in a vector, since the standard
linked list cannot move an entry; `lru/1.js` uses JavaScript's insertion-ordered
`Map`, mirroring `lru/1.dart`'s `LinkedHashMap`, with `Math.imul` for exact
32-bit LCG wraparound. `nbody` derives from Christoph Bauer's
Computer Language Benchmarks Game program, as `nbody/1.hx` does.

The Zig and Nim programs follow the Rust ones.

The Lua programs, run by LuaJIT, follow the Haxe sources, with `binarytrees`' nodes as two-element tables. They use
LuaJIT's FFI for the numeric and byte arrays of `spectral-norm` and `fasta`.

The Zena programs were also written for this repository: `nbody`, `fasta` and `merkletrees` follow the Go ones, and
`lru` follows `lru/1.dart`, over the standard library's insertion-ordered hash map.

The Blood programs follow the Rust ones, with a hash map of their own in
`lru/1.blood` and trees in `alloc`ed memory, as in Blood's own port of
binary-trees; the README says why.

## Local changes to the Haxe sources

Haxeon requires explicit signatures and proven non-null arithmetic, so these
files differ from upstream (everything else is verbatim):

- `spectral-norm/1.hx`: removed a duplicated `return`; added `:Float`. Accumulate each row in a local and store it once, as the C# and Dart variants do, instead of updating `Au[i]` in the array on every iteration.
- `fasta/1.hx`: annotated the untyped parameters and return types. Integer generator state, a plain array of cumulative probabilities and a byte buffer per output line, as the C# and Dart variants use, instead of a `Float` state, a `List` iterator and a one-character string per symbol.
- `merkletrees/1.hx`: unwrap `Null<Int>` hashes with an explicit null check.
- `nbody/1.hx`: added `:Float` return types.
