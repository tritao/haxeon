# HLB debug sections

Since HLB version 7 a dense module (now at 11, `HlCode.VERSION`: the image an AOT build links and the modules tests lower by
themselves) carries a versioned debug-section stream after the constant table. A module of sections (HLB 9, which plain and live
builds write) carries the opcode source spans, in an encoding of their own (`2:4` below), and source snapshots as sub-sections
of each module's section instead ([MODULE_SECTIONS.md](../design/MODULE_SECTIONS.md), section 1). The stream starts with an unsigned section count. Each section contains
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
  generated text), and flags. Offsets and lines are absolute in the file.
- `2:4` — the opcode source spans of a module section, whose functions' positions count from its anchors
  ([MODULE_SECTIONS.md](../design/MODULE_SECTIONS.md), section 10). As `2:2`, without the table of paths: a mapping names
  an anchor in place of a path and a hash, and its offsets and lines count from the anchor's. The lowest bit of its flags
  says that the text is generated, so that its hash is 0; the flags of `2:2` follow above it. The static link writes `2:2`.
- `3:1` — compiled source snapshots. The payload contains entries ordered by
  signed 32-bit source hash. Each entry stores the hash followed by the length
  and exact UTF-8 bytes of the compiled source. Hashes are unique and zero is
  reserved for debug locations whose source snapshot is unavailable.
- `4:1` — lifetime groups (docs/adr/0037). A group count, then each group's
  name (its UTF-8 length and bytes), its type count and its types' indices: in
  a dense module the module's, in a module section the section's local ones,
  where it lists only the types the section defines. Written whenever a type
  names a group, in release builds too: the VM reads it at load to give each
  group pages of its own. It is a placement hint, and other readers skip it.

- `5:1` — inline frames (docs/adr/0026, decision 4): the calls the compiler inlined, which a debugger shows as frames.
  Omitted when nothing was inlined.
- `5:2` — the inline frames of a module section, whose call sites count from its anchors, as `2:4` does. The static link
  writes `5:1`.

### Inline frames

All numbers are unsigned indices unless said otherwise; a string is its UTF-8 length and bytes. The payload of `5:1`:

- the names: a count, then each function or variable name;
- the files: a count, then each call site's source path;
- the functions with inline frames, by rising function index, named as the opcode source spans name them: a count, then
  for each:
  - its function index;
  - its frames: a count, then each frame's parent (0: the function itself; else a frame's index plus one, always an
    earlier frame), its name index (the inlined function), and its call site: a flag that is 0 when the call names no
    source, else 1 followed by the file index, the start and end byte offsets (signed, encoded as `offset + 1`), the line,
    column, end line and end column, and the 32-bit source hash (0 for generated text);
  - its ranges: a count, then each run's first opcode, opcode count and innermost frame index. Runs rise and do not
    overlap; an opcode in none is the function's own;
  - its variables: a count, then each one's frame index, name index, register, and the opcode that sets it plus one (0:
    set on entry). A variable has one entry for each assignment.

Following the parents from an opcode's innermost frame gives the inlined calls around it, innermost first: each frame's
call site is where its caller's frame is. Opcodes are numbered as written.

`5:2` has no table of files. A call's flag is 1, or 3 for generated text, followed by the anchor's index in the section,
then the offsets and lines counted from the anchor's, and no hash.

The VM keeps where a register's value is only for instructions a debug assignment names, so an instruction that sets an
inlined function's variable, and none of the function's own, has an assignment named `$inline`, which debuggers do not
show.

Opcode source-span flag bit 0 marks compiler-generated code. An unavailable
range is encoded as start and end `-1`; a present range must satisfy
`0 <= start <= end`. Function groups and opcode mappings are unique. These
invariants let debuggers use exact source locations while retaining the legacy
HLB file/line table as a fallback.
