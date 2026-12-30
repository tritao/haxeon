# 12. Text is UTF-8, and positions in it are opaque

Date: 2026-11-30

## Status

Done: steps 1–5 are landed. It continues [ADR 0007](0007-standard-library-layout.md), which leaves Haxe's API to a
compatibility package, into what a `String` is. The Context below describes what this replaced.

## Context

A Haxe `String` is a sequence of UTF-16 code units on HashLink, and its API indexes it with integers in those units:
`length`, `charCodeAt`, `indexOf`, `substring`. Haxeon's three targets do not agree on what they store:

- **HashLink and the C backend** store UTF-16 (`vstring`, `uchar`), so the integer API is O(1).
- **Both Wasm backends** store UTF-8 and imitate UTF-16 units over it (`WasmUtf16Strings`): `length`, `charCodeAt`,
  `indexOf` and `substring` scanned from the start, O(n) each. Each string now holds its count of units from when it
  is made, so ASCII text is indexed directly; other text still scans.

Everything the program talks to is UTF-8:

- **FFI:** HXI's string primitive is `utf8`, and every call copies between encodings.
- **Bytes and wire formats:** `Bytes.ofString`, MessagePack keys, `Url` and `DecodeError.NotUtf8` all assume it.
- **Files, processes, sockets and the HashLink natives:** these go through `realtime_string_utf8` and friends.
- **The UI:** it already left UTF-16. `Utf8Text` re-encodes whole strings to count or slice code points, and
  `TextEditorState` caches conversions between code points, UTF-8 and UTF-16 offsets.

Only two edges want UTF-16: LSP positions (`positionEncoding: "utf-16"`) and Windows system calls.

Integer positions also say nothing about which unit they count. The same `5` is a code unit on one target, would be a
byte on another, and is a code point to a caller who guessed wrong. A position that crosses an API as an `Int` is where
that confusion enters.

## Decision

1. **A `String` is valid UTF-8 on every target.** This is the end state. Text made from bytes is checked once, where it
   is made (a decoder answers `Err(NotUtf8)`), and is never checked again. `Bytes.toString`, which trusts its input
   today, becomes such a decoder.

2. **Positions are `std.text.TextIndex`, an opaque type.** No new API takes or returns a position as a raw `Int`.
   - **What a `TextIndex` holds:** the target's storage offset. Today that is a UTF-8 byte on Wasm, which stores UTF-8,
     and a UTF-16 unit on HashLink; after step 4 it is a UTF-8 byte everywhere. Code that never sees the number cannot
     tell the difference, which is what lets step 4 change it. `std.text.Storage` is the one module that reads text at
     these offsets.
   - **Boundaries:** a `TextIndex` is always on a code point boundary. Slicing or reading at an index that is not one
     is a misuse, and it throws.
   - **Where indices come from:** `text.startIndex()`, `text.endIndex()`, a search, or stepping with
     `text.indexAfter(index)` and `text.indexBefore(index)`.
   - **Comparing:** indices into the same text compare with `isBefore` and `==`. An index into one text means nothing
     in another.

3. **Sizes have names that say their unit.**
   - **`text.byteLength()`:** UTF-8 bytes; O(1) after step 4.
   - **`text.codePointCount()`:** code points; always O(n).
   - **`text.isEmpty()`:** whether the text is empty.

   `length` does not get a new meaning. It keeps Haxe's UTF-16 meaning until step 5, then leaves core with the rest of
   the integer API. A ported program then gets a compile error, never a different number. A review favoured `length` for
   bytes, to match `Bytes`; we did not take it, because the same name with a new answer is the one change no check
   catches.

4. **Views name the unit being iterated.**
   - **`text.codePoints()`:** Unicode scalars as `Int`.
   - **`text.indices()`:** the `TextIndex` of each code point.
   - **`text.utf8Bytes()`:** the UTF-8 bytes. The bytes are not copied after step 4.
   - **`text.writeUtf8(into, ?offset)`:** the UTF-8 bytes written into a `Span<UInt8>` (a buffer native code reads),
     answering how many; it allocates nothing on any target.
   - **`text.utf16Units()`:** UTF-16 units, only for the edges that need them (LSP, Windows).
   - **`text.graphemes()`:** user-perceived characters as substrings. This comes with the Unicode tables (step 2).

5. **Search and slice work on indices.**
   - **Search:** `text.find(needle, ?from)` and `text.findLast(needle, ?before)` answer `Null<TextIndex>`.
   - **Slicing:** `text.slice(from, ?to)` answers the text between two indices.
   - **Reading:** `text.codePointAt(index)` answers the scalar that starts at `index`.

   Case mapping and normalization answer new strings, never positions.

6. **Widths are code points.** `padStart`, `padEnd` and `Format` widths count code points, not code units. Display
   width (East Asian wide characters, graphemes) is a layout question and is left to the UI's text shaping.

7. **One regex engine, `std.regex`, written in Haxe, on every target.** As RE2 does, a lazily built DFA finds where a
   match ends and, run backward, where it starts, and a Pike VM over the match alone finds its groups (or the whole
   search, when the DFA's bounded states run out), so a match takes time linear in the text times the pattern, and it
   finds the match a backtracking engine would find first. Backreferences and lookaround need backtracking, so a pattern using them is refused by name
   (`RegexError.Unsupported`). A match answers `TextIndex` ranges. It replaces both PCRE2 behind `hl_regexp_*`
   (`native/runtime/regex.c`, which takes UTF-16) and the separate Wasm backtracker in `stdlib/runtime/Regex.hx`.
   Haxe's `EReg` stays in the compatibility package and runs on `std.regex`, so it takes that syntax: a pattern with a
   backreference or lookaround throws, and `$` is the end of the text (a final line feed is not passed over without
   `m`), as in JavaScript and RE2. The runtime no longer calls PCRE2; HashLink's own `libhl` still builds it, which the
   fork leaves as it is. A benchmark against PCRE2 was recorded before the switch, and a slow result is answered by
   optimising the engine (a literal prefix scan, the DFA), not by keeping PCRE2.

8. **UTF-16 lives only at the edges.** The LSP server converts positions at its protocol boundary, and Windows calls
   convert at their native boundary. Neither shapes `String`.

## Order and gates

1. **`TextIndex`, the views, and search and slice on today's representations** *(landed)*. This needs no runtime change. We also
   correct the documentation that said Wasm counts bytes.
2. **Regex, the Unicode tables (`graphemes`, case mapping), and code-point widths** *(landed)*, built only on step 1's API. First,
   a `TextIndex` on Wasm holds a byte offset, read through two string natives (a byte and a byte range), so code on
   `TextIndex` costs no UTF-16 scan there and the regex engine is linear on Wasm from its first commit.
3. **`std` and `packages/ui` off integer indexing** *(landed)*. That is about 120 sites. `Utf8Text` and the three-way offset cache
   in `TextEditorState` are deleted.
4. **HashLink stores UTF-8** *(landed)*. This is a rewrite of the project runtime's `strings.c`, about 370 lines in 20 runtime
   files, and about 360 `uchar` lines in 29 files of the fork, plus the HL/C output, `HlLower`'s inline character reads
   and the debugger's string reader.
   - **Integer methods:** they keep their UTF-16 meaning through the coordinate layer Wasm has, whose per-string
     count of units (an ASCII string's being its byte length) keeps ASCII text (all of the compiler's input today) O(1).
   - **Gate:** main-thread instruction counts on self-compile and the edit benchmarks, plus differential tests on
     non-ASCII text against stock Haxe. Self-compile cannot catch a mistake here, because its input is ASCII.
5. **The integer API leaves core** *(landed)*, after [ADR 0006](0006-haxeon-only-compiler-source.md)'s gates held:
   - `length`, `charCodeAt`, `charAt`, `substr`, `substring`, `indexOf` and `lastIndexOf` on a `String` compile only with
     `--compat=haxe` (and inside the standard library, which implements that API). Without it, each is E1005, naming the
     replacement. They are still compiler builtins, not members declared in `stdlib/compat/`: compat is what admits them.
   - No string holds its count of UTF-16 units. On HashLink and the C backend `vstring` is the type, the bytes, the
     byte length and the cached hash: 24 bytes on 64-bit, starting as `hx_bytes` does. The byte length is where a stock
     String keeps `length`, and it has no name; `libhl` tells the two apart by their fields, two for a stock String and
     three for a UTF-8 one, so the fork still runs stock Haxe bytecode.
   - On HashLink and the C backend `length` and `charCodeAt` call the runtime, which scans a String of at most 64 bytes
     and remembers longer ones' counts per thread, so a loop over one string stays linear. Those calls cost several times
     what reading a stored count did.
   - On Wasm `length` and `charCodeAt` read the UTF-8 bytes on each call, so they are linear, and a loop that indexes a
     long string by integers is quadratic.

   None of this is a shim: the methods are now part of Haxe's API, which a program asks for.
6. **The integer API is removed** *(landed)*: `String` has none of the seven members, with `--compat=haxe` or without it.
   The UTF-16 runtime functions, their per-thread caches and the Wasm coordinate layer are deleted, so steps 4 and 5
   describe history. `std.text.Utf16` converts for code that needs UTF-16 positions.

## Consequences

- Every target answers the same sizes and positions, so serialized offsets, hashes and tests do not vary by target.
- Text crosses FFI, files, sockets and wire formats without transcoding.
- `text.charCodeAt(i)` in a loop is the idiom that gets slower. After step 4 it costs O(1) only on ASCII text, so `std`
  and the UI move to views and indices first (step 3).
- The compiler's own source reads text through `TextIndex`, views and searches. (Haxe 4 compatibility,
  which it was built with for `Sys` and `haxe.io`, has since been removed: [ADR 0047](0047-std-namespace-and-haxe-compat.md).)

## Rejected

- **Per-target units:** each target counts in what it stores. `length`, offsets, hashes and tests would then differ by
  target, so this is not one design.
- **Code points as the unit:** this needs UTF-32 storage (four times the memory, transcoding at every boundary) or a
  side table of indices. Code points are still not user-perceived characters either.
- **UTF-16 everywhere:** Wasm, FFI, the wire formats, files and UI text would all transcode just to keep Haxe's model,
  which ADR 0007 already lets go.
- **PCRE2 on every target:** one engine, full Perl syntax, already in the HashLink runtime. But it is about 54,000 lines
  of C that a web app would ship as Wasm, its backtracking is bounded only by match limits (a pattern like `(a+)+b`
  takes exponential time until a limit stops it), and on the GC backend every subject would be copied into linear
  memory. Results would also still depend on a C library rather than on the standard library's own code.
- **Ropes or segmented strings as the core string:** that is a document structure, and `TextDocumentBuffer` already is
  one.
