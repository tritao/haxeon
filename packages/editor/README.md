# Haxeon editor

`haxeon.editor` owns editable UTF-8 documents and Unicode coordinate types.
It has no UI, GPU, platform, or SceneKit dependency. UI widgets consume this
model through `haxeon.ui`; the orbit camera lives in `nativekit.scene`.

`ViewportLook` is the shared look of a 3D editor viewport: a light background
gradient, the workplane grid step, the default multisample count, and the
`studio`, `soft` and `contrast` lighting presets. A preset is the whole
lighting: a three-light rig in camera space (each light a soft panel that metal
reflects), the room's sky and ground light, reflection strength, contact
obscurance, the roughness floor and the exposure. Values are plain RGB triples
and vectors; editors wrap them in their own color and camera types, and other
renderers (such as a documentation site's model viewer) can build the same
environment from them, so every view of a part reads the same.

`TextDocument` and `TextDocumentBuffer` store text as a persistent
(path-copying) `SumTree<TextChunk, TextSummary>` rope of 1–2 KiB UTF-8 chunks
with flat value `struct` summaries (`TextSummary`). Each chunk keeps compact
UTF-8 bytes as its single source of truth, with an ASCII fast path and lazy
sparse offset checkpoints for multi-byte text. An edit path-copies only the
touched chunks and tree spine, leaving previous `TextSnapshot` values
completely immutable in O(1) time and space.

The document exposes code-point range replacement and slicing, O(log n) UTF-8 /
UTF-16 / line-column coordinate conversions, paragraph lookup, O(1) persistent
`snapshot()`, and composable `ChangeDesc` edit histories (`changeSince`,
`lastChange`). `text` is assembled lazily on demand without duplicating every
chunk string in memory. UIKit's retained editor layout consumes paragraph slices
and change descriptions directly. The compatibility `TextField.value` and
`onChange(String)` APIs still assemble the complete value; shared-document
fields can instead report local `EditTransaction`s without that copy.
`TextDocument.revision` lets a field detect edits made by its owner between UI
submissions.

Pass `document:` to `TextField` (with `multiline: true` for an area) when the
application owns the document. The field applies native and keyboard edits to that same
`TextDocument`, and its optional `onEdit` callback receives the applied
transaction with the removed text attached for undo/history. Transaction
positions use Unicode code points. Reading `TextField.value`, requesting
accessibility's semantic value, or subscribing to `onChange(String)` still
materializes the full string on demand.

Run the headless Unicode coordinate and edit check with
`./scripts/haxeon run --project packages/editor/tests/haxeon.toml` from the
Haxeon root. It checks Unicode edits in both many-paragraph documents and a
long paragraph that crosses multiple storage segments.
