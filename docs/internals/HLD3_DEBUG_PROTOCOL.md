# HLD3 patch mapping extension

HLD3 extends HashLink's HLD2 debugger handshake. The runtime sends its fifth
revision, with the handshake marker `HLD5`, what a patch changed of the module's
code (HLD4) and the lines it moved (HLD5), both below; the debug adapter still
reads `HLD3` and `HLD4`, which are the same without them. It is the only protocol the runtime speaks: the debugger keeps its connection to hear of modules loaded,
patched and retired, and the runtime waits for each acknowledgement, so a
debugger that only spoke HLD2 would leave it waiting.

The HLD3 handshake keeps every HLD2 field in its existing order. After each
module's ordinary function records it appends:

- the module address, used as its stable mapping identity;
- the byte length and contents of its original HLB image, or zero when the
  launch module is already known to the client;
- the module revision as an `Int32`;
- the module globals pointer and runtime type-table pointer;
- (HLD4) the tables patches added to, as one record with its byte length before
  it, as an `Int32`: the number of types the module was loaded with and the
  number added since, then each added type (its kind byte, then for a function
  its argument and result type indices; for an object or struct its name,
  parent type or -1 and fields, each a name and a type index; for a virtual its
  fields; for a reference, null or packed type its parameter; for an abstract its
  name); then the number of debug files loaded and added, and each added path.
  A text is its `Int32` byte length and UTF-8 bytes.
  (HLD5) The record then lists the functions, still run as loaded, that patches
  moved to other lines without changing their code: their number, then for each
  its function index, its opcode count and each opcode's debug file and line. A
  function moved before and no longer listed is back at its loaded lines;
- the base JIT pointer, byte size, function count, and function records. MAP3
  records add the stable function ID before the existing HLD2 function data;
- the number of patch JIT regions as an `Int32`;
- for each region: its base pointer, byte size, one-byte retired flag, and
  function count;
- for each region function: its HLB function index, stable function ID, the
  existing 13-byte HLD function header, opcode-offset table, and
  variable-location data;
- after each MAP3 function record, an `Int32` source-span count. Base functions
  use zero because their spans are already present in the embedded HLB. Patched
  functions provide one record per opcode containing debug-file index, start
  line/column, end line/column, UTF-8 source-content FNV-1a hash, start/end offsets, and
  flags as `Int32` values.
- (HLD4) after each patch region function, its code as one length-prefixed
  record, which replaces the module's function from then on: its name, type
  index, register type indices (with their count), opcodes in the HLB encoding
  (as many as the function record's), each opcode's debug file and line, and its
  assigns (their count, then each local's name, opcode position and scope end,
  as in the HLB). A function with an index past the module's is one a patch
  added. Without it a debugger would read patched code as the code replaced:
  no locals, and wrong breakpoint positions.
- after each patch region, an `Int32` source-snapshot count. Each snapshot
  contains its nonzero FNV-1a hash, byte length, and exact UTF-8 contents.
  Snapshots are owned by the patch region and remain available while retired
  code from that region can still appear in stacks.

Repeating the base JIT table makes a module first observed in a later `MAP3`
snapshot fully self-describing; such a module was not present in the initial
HLD2-compatible prefix.
Active patch regions replace mappings for their listed function indices.
Their source-span records likewise replace the HLB opcode spans for those
functions as one part of applying the complete MAP3 snapshot.
Retired regions remain addressable for stacks that were executing superseded
code when a patch was published.

After consuming the handshake, an HLD3 client keeps the socket open. Sending
the byte `R` requests a fresh mapping snapshot. The runtime replies with
`MAP3`, the module count, and for each module its address followed by the same
revision and patch-region payload described above. Any other command closes
the connection. Clients should refresh after observing a revision change and
reinstall source breakpoints at the active function mappings. The debug adapter
places them again by the lines they were asked for, as the opcode positions of
the replaced code do not carry over.

After atomically publishing a patch, the runtime sends `REV3`, the module
identity pointer, and its new revision. The publishing thread then waits while
the adapter sends `R`, consumes the resulting `MAP3`, and safely rewrites its
software breakpoints. The adapter completes the transaction by sending `A`;
only then does the publishing thread return to user code.

Runtime-loaded modules send the same `REV3` notification at revision 1, making
their embedded HLB and base JIT table visible before the load call returns. An
initial `A` releases `--debug-wait`; the runtime confirms it with `ACK3`.

Successful module retirement sends `REM3` followed by the stable module
identity after registry unpublication and before debugger metadata is freed.
The runtime keeps the module allocation alive until the adapter discards its
cached mappings and replies with `A`. Revision and removal notifications share
a monotonic internal transaction sequence, so acknowledgements remain ordered
across modules even when their revision numbers differ.

Revision-time software breakpoint writes use `B`, an entry count, and entries
containing an address plus the requested byte. The runtime responds with
`BRK3`, the count, and each replaced byte. This lets the adapter retain the
original bytes without using ptrace while the publisher is parked.

Breakpoint rewrites are performed by the runtime's protocol thread after the
complete `MAP3` frame. This avoids both requesting a snapshot from a
ptrace-stopped server and writing process memory while the target is running.

## DAP module projection

`haxeon debug-adapter` exposes every HLD3 module through the standard DAP
`modules` request. The HLD3 identity pointer becomes the stable DAP module ID,
and `version` contains the decimal module revision. In addition to the standard
address range and symbol status, the adapter advertises columns for the numeric
revision, active and retired patch-region counts, and compiled-source snapshot
count. `startModule` and `moduleCount` pagination is applied after collecting a
consistent snapshot of all modules.

The adapter emits a DAP `module` event with reason `new` when an identity first
appears, `changed` when its revision or reported region/source counts change,
and `removed` if a later mapping snapshot no longer contains it. Events are
published only after DAP initialization, and a completed `MAP3` refresh is the
single source of truth for change detection.

The dap-cli integration gate consumes these events with cursor-based polling.
It checks a runtime module's `new` event at revision 1, two successive `changed`
events at revisions 2 and 3, stable identity across those revisions, and its
final `removed` event. Each event is cross-checked against the corresponding
`modules` response.

## Diagnostic tracing

Set `HL_DEBUG_TRACE` to a writable file path to record newline-delimited JSON
from the runtime, debugger core, and DAP adapter. The trace includes revision
publication and acknowledgement, mapping refreshes, breakpoint function/opcode
identity and native addresses, verified code writes, native wait results, trap
recognition, target exit status, and uncaught adapter errors.

Tracing is disabled by default. `tests/integration/test-vscode-debug.cjs
hotReload` runs the hot-reload scenario alone, for a trace of just that.
