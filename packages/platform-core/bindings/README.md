# Haxeon bindings

`nativekit.hxi` is the reviewed semantic binding for what of the public NativeKit
C ABI needs no window: lifecycle, events, tasks, time, resources, file watching,
transports and pseudo-terminals. The rest is `NativeKitWindow`
(`packages/platform/bindings/nativekit-window.hxi`), which depends on it.
`tools/audit-haxeon-abi.sh` says which declarations are the core's; the window
interface takes every other one. The core keeps the types of event payloads,
as its event pump decodes the events of windows too. The C headers remain authoritative. The file
records verified portable structure layouts plus ownership and parameter
directions that cannot yet be inferred safely from ordinary C declarations.
Its logical `@library("nativekit")` name resolves to the platform's native
shared-library filename at runtime.

`nativekit.hxmap` is the separate Haxe projection policy. It contains only
Haxe-facing naming rules; it does not alter C symbols, structure layouts, or
ownership contracts. Other bindings can reuse the generic prefix rules and
provide small manifests only for library-specific exceptions.

The `nk_result` projection policy preserves raw result-returning functions and
generates a matching `*_checked` helper. For example,
`NativeKitWindow.nk_window_show(...)` remains available while
`NativeKitWindow.nk_window_show_checked(...)` throws what
`haxeon.platform.NativeKitStatus.failure` gives for a failed result: a
`BindingError` for the caller's mistake, else a `NativeKitException` holding the
`NativeKitError`. Functions with annotated output parameters return their typed
output values from the checked helper.

`@out`, `@inout`, and
`@out_buffer("size")` keep raw pointers private in the generated module: Haxe
code receives typed result objects, fixed-layout structure values, and managed
variable-length bytes. Extend this reviewed surface alongside integration
coverage; do not expose arbitrary pointers merely because the header importer
can parse them.

## Typed events

`Runtime.events` is the managed owner of the native event queue. Each
`events.poll()` performs one native poll, decodes and releases that event, and
either settles the request it answers (`Requests`) or notifies event listeners. It returns `false` when the
queue is empty, so an application can drain events with `while (events.poll())`.
The low-level `NativeEvent` wrapper still provides `release()`, `take()`,
`payload()`, and `snapshot()` for code that already owns a raw event value.

Known WebView, notification and drop payloads project to typed `PlatformEvent`
cases, and clipboard, dialog, task and resource answers to the futures of their
requests. Unknown kinds project to `Raw`, preserving metadata
and copied payload data for forward compatibility. Malformed packed payloads
throw instead of allowing out-of-bounds reads.

Transactional custom-editor input projects `NK_EVENT_TEXT_EDIT` to
`TextEdit(source, edit)`. Replacement, selection, and composition positions are
Unicode code-point indices; optional replacement text is copied and strictly
validated as UTF-8 before the native event is released.

Fixed-width value domains marked with `NK_ENUM` in the public headers project
as concise PascalCase Haxe enum abstracts such as `Result` and `EventKind`, with
PascalCase members such as `Ok` and `WindowClose`. The raw `nk_*` types and
`NK_*` spellings remain in the C/HXI interface, while managed Haxe code uses
the concise projected types and typed enum abstracts.

UTF-8 inputs are marked in the authoritative C headers with `NK_UTF8` or
`NK_NULLABLE_UTF8`. The importer projects these annotations to managed Haxe
strings, so the binding import header does not redeclare public functions.

`Requests` is a request registry owned by the event pump; it never polls
the native queue. `DesktopRequests` of `haxeon-platform` adds those of the
clipboard, dialogs and web views. Access it as `runtime.events.requests`. The Haxe UI connects a
context to the same pump with `UiSurfaceBinding.attach(context, window, surface,
events)`, which routes its input and clipboard reads until disposed.

Request IDs map to one-shot typed completion callbacks.
Callbacks receive `Success(value)`, `Cancelled`, or `Failure(result, message)`;
dialogs use `Cancelled` when dismissed. Expected asynchronous failures are
delivered as values instead of being thrown from event polling. Synchronous
failures to start a request still throw with the NativeKit diagnostic. The pump
releases each event before invoking request handlers or application listeners;
`cancel()` only removes local tracking and does not cancel native work.

Run the end-to-end tests from the Haxeon root with:

```sh
scripts/haxeon test --project packages/platform
```

Compiler invocations using the HXI interface should load the matching
projection manifest with `--ffi-projection`.

The test first runs `../haxeon/packages/platform/tools/audit-haxeon-abi.sh`, which imports the same public
header for Linux x86-64, Windows x86-64, and both macOS 64-bit architectures.
It fails if declarations, constants, calling conventions, or structure layouts
drift, or if the public ABI uses target-dependent C scalar types.

Regenerate the canonical interface after changing public headers, or
verify that it is current without rewriting it:

```sh
../haxeon/packages/platform/tools/update-haxeon-hxi.sh
../haxeon/packages/platform/tools/update-haxeon-hxi.sh --check
```

It expects the Haxeon checkout at `../haxeon` by default. Override that
with `NATIVEKIT_DIR=/path/to/nativekit`. The canonical file is written only
after Linux, Windows, and both macOS 64-bit models compare successfully. Wine
continues to validate the same C ABI independently through `tools/test-wine.sh`.

### Cancelling managed dialogs

`runtime.events.requests.cancelDialog(request)` cancels a native dialog and keeps its completion tracked until the terminal event arrives. Repeated cancellation returns `false`. `forget(request)` removes only the completion handler; it does not stop native work. The legacy `cancel(request)` remains an alias for `forget(request)`. Cancelled message dialogs resolve to `Cancelled` even when their button set has no Cancel button.

### Closed native enum values

Generated non-flags enums are raw-value enums (`enum X:Int`) without implicit integer
conversions. Native reads use non-nullable checked decoders, shared by interfaces
that import the same type. UI enum names are separate from native codes.

`nativekit_import.h` completes the finite pointer-button domain: GTK can produce
codes 5/6 although the vendor header names only 0–4 and 7. Additional annotated
value groups for the same integer typedef merge into one audited enum. This
keeps the valid range closed at 0–7; it neither changes the vendor ABI nor adds
an open-enum projection.

The common `nk_result` domain also includes the declared HTTP and transport
errors used in `event.result` and synchronous receive results. The import header
uses their C constants to complete that closed domain; HTTP declarations remain
in the separate Net interface through the existing header-exclusion option.
`Result.TransportWouldBlock` replaces private numeric status constants.
