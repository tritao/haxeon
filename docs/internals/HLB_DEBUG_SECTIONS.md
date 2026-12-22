# HLB debug sections

Since HLB version 7 a dense module (now at 11, `HlCode.VERSION`: the image an AOT build links and the modules tests lower by
themselves) carries a versioned debug-section stream after the constant table. A module of sections (HLB 9, which plain and live
builds write) carries the
opcode source spans and source snapshots as sub-sections of each module's section instead, in encodings of their own, `2:3` and `3:2`
below ([MODULE_SECTIONS.md](../design/MODULE_SECTIONS.md), section 1). The stream starts with an unsigned section count. Each section contains
an unsigned kind, version, flags, payload length, and exactly that many payload
bytes. Readers must reject malformed known sections and skip unknown kinds or
versions by payload length.

Flag bit 0 (`HlWriter.COMPRESSED`) marks a compressed payload: the decoded size as an
unsigned index, then one LZ4 block (lz4's block format, no frame) that decodes to
exactly that many bytes. Every reader decodes it before reading the payload: the VM
at load (`hl_code_read`), `HlModuleReader`, and `scripts/analysis/report-binary-size.py`. The
compiler compresses the function identities with LZ4 HC (level 9) and the
development sections with LZ4's fast mode, through HashLink's `bytes_lz4_compress`
native over its vendored lz4, so every build of the compiler writes the same bytes.
Under the Haxe interpreter, which has no natives, sections are written uncompressed.
Why LZ4 here and zlib for an AOT executable's DWARF: see "Compression" in
`docs/design/AOT_BACKEND.md`.

Section kinds are independently versioned:

- `1:1` — function identities. Each record associates a stable function ID and
  HLB function index with qualified/display names and its enclosing source span.
- `2:2` — opcode source spans. The payload begins with a local table of
  length-prefixed UTF-8 source paths, followed by function groups in rising order
  of function index: the module's in a dense module, the section's own in a
  module section. A group gives its index, its opcode count and its mappings,
  one for each opcode. Each mapping contains an opcode index, source-path index,
  signed start/end offsets encoded as `offset + 1`, start line/column, end
  line/column, a 32-bit FNV-1a hash of the UTF-8 source contents (0 for
  generated text), and flags. Offsets and lines are absolute in the file; the
  design that would make them relative is section 10 of the module sections note.
- `2:3` — the opcode source spans of a module section. As `2:2`, but a mapping has no hash: each row of the table of
  source paths says which text of the file its mappings are in. After the path comes 0 for the text the module was built
  from, whose hash the module's snapshot of that path has; 1 and a 32-bit hash for an older text, that of code a live
  module keeps after an edit removed its declaration; or 2 for no text (generated code). An edit of a file so leaves
  the sections of other modules that hold its code as they were, unless their code moved. The static link writes `2:2`.
- `3:1` — compiled source snapshots. The payload contains entries ordered by
  signed 32-bit source hash. Each entry stores the hash followed by the length
  and exact UTF-8 bytes of the compiled source. Hashes are unique and zero is
  reserved for debug locations whose source snapshot is unavailable.
- `3:2` — the source snapshots of a module section. As `3:1`, with the paths of the files that have the text (a count,
  then each path) between the hash and the length.
- `4:1` — lifetime groups (docs/adr/0037). A group count, then each group's
  name (its UTF-8 length and bytes), its type count and its types' indices: in
  a dense module the module's, in a module section the section's local ones,
  where it lists only the types the section defines. Written whenever a type
  names a group, in release builds too: the VM reads it at load to give each
  group pages of its own. It is a placement hint, and other readers skip it.

Opcode source-span flag bit 0 marks compiler-generated code. An unavailable
range is encoded as start and end `-1`; a present range must satisfy
`0 <= start <= end`. Function groups and opcode mappings are unique. These
invariants let debuggers use exact source locations while retaining the legacy
HLB file/line table as a fallback.
