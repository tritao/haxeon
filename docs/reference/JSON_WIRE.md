# Generated JSON wire codec

`std.wire.JsonWire.encode(value)` and `JsonWire.decode(text)` are compiler
builtins. Decoding returns a `Result<T, WireError>`, as
[MessagePack](MESSAGEPACK.md) decoding does, and the call or the expected type
names `T`:

```haxe
var text = JsonWire.encode(value);
var restored = JsonWire.decode<MyRecord>(text);
```

Codecs are inferred from those calls, including the supported types nested in
records, enums, arrays, and maps. JSON uses the same key mode and defaults as
[MessagePack](MESSAGEPACK.md). Unknown record members are skipped as complete
values, including nested values.

## Required fields

Decoding fails when a record lacks a field that has no initializer, is not
`@:optional` (or `?name` in a typedef) and is not `Null<T>`. This is stricter
than MessagePack, which gives a missing number, boolean, string, `Bytes`,
array or map its empty value. A field with an initializer takes it, and an
`@:optional` or `Null<T>` field takes `null`. An explicit `null` is accepted
for a nullable field. The `Err` is `Malformed` and names the field and where
its record is:

```text
Missing required JsonWire field "Item.count" at $.items[1]
```

In the path, `.name` is a member of an object, `[0]` an element of an array and
`["key"]` an entry of a map or of a numbered record.

On HashLink, a required scalar abstract can trigger `NullAccess` even when its
field is present. Use the underlying scalar in the wire record and wrap it after
decoding, as in the [MessagePack workaround](MESSAGEPACK.md).

The envelope has `version: 1` and then a `value` member, in that order, so the decoder
knows the version before it reads the value: it streams the text without building a tree.
Arrays are JSON arrays, `std.collections.ReadonlyArray<T>` as `Array<T>`, and a `std.collections.ReadonlyMap<K, V>` is written
and read as a `Map<K, V>`.
Name-keyed records are JSON objects, with members written in declaration order.
Structurally identical unannotated typedefs use the same schema and field
order. Records without a declaration use the compiler's canonical field order.
Name-keyed enums are one-property objects from the
constructor name to an array of its arguments:

```json
{"version":1,"value":{"name":"motor","state":{"Moving":[[2,3]]}}}
```

Numbered records and enums keep the frozen v1 array-of-pairs shape. The ID in
each `"id:name"` key is authoritative, so the readable name may change:

```json
{"version":1,"value":[["1:name","motor"],["2:state",[["2:Moving",[[2,3]]]]]]}
```

An enum marked `@:wire(string)`, whose constructors have no parameters and no
IDs, is its constructor's name as a string. Each declaration chooses its own shape, so a named record can contain a
numbered enum or vice versa. Maps of any supported key type are arrays of
pairs. Enum map keys are constructor names for named enums and integers for
numbered enums. The decoder rejects unsupported envelope versions. `Int64`
and binary values use `i64:` and `base64:` tagged strings; an `Int64` also reads
from a plain JSON integer, which keeps every digit. Nonfinite floats
use `float:` tagged strings. Recursive schemas remain unsupported.

## Data that must last: pin IDs

Run `haxeon lint --fix --pin-wire TYPE FILE` to write explicit IDs and add
`@:wire`. Pinned records and enums encode as numbered arrays of pairs and
also decode existing name-keyed objects by matching the current field and
constructor names. Pinned enum map keys also accept constructor names on
input. Keep names in use by stored name-keyed data until those values have
been rewritten with IDs. The same structural typedef ambiguity rule applies
in both formats.
