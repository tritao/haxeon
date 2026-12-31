# JSON

`std.json` reads JSON text into values and writes them back. `Json.parse` gives a `JsonValue` tree, `JsonReader` reads
the text a token at a time without building one, and `Json.print` writes a tree. A record type is read and written with
[the JSON wire format](JSON_WIRE.md) instead, which needs neither.

```haxe
import std.json.Json;

function main():Int {
	var settings = switch Json.parse('{"name": "editor", "size": 14, "scale": 1.5}') {
		case Ok(value): value;
		case Err(_): return 1;
	}
	var sizeField = settings.field("size"), scaleField = settings.field("scale");
	if (sizeField == null || scaleField == null)
		return 1;
	var size = sizeField.asInteger(); // 14, an Int64
	var scale = scaleField.asNumber(); // 1.5
	return size == 14 && scale == 1.5 ? 0 : 1;
}
```

## Values

| Case | JSON |
| --- | --- |
| `Null` | `null` |
| `Bool(value)` | `true`, `false` |
| `Integer(value:Int64)` | a number written without a fraction or exponent, within the `Int64` range |
| `Number(value:Float)` | any other number, to the nearest `Float` |
| `Text(value)` | a string |
| `List(items)` | an array |
| `Object(fields:JsonObject)` | an object |

An integer is kept apart from other numbers so nothing within the `Int64` range is rounded on the way in: an id beyond
2^53 reads back exactly. `asNumber()` gives either kind as a `Float`; `asInteger()` only an `Integer`. `Json.print`
writes a `Number` so it reads back as one (`1.0`, not `1`), and throws for NaN or an infinity, which JSON cannot write.

A `JsonObject` keeps its fields in order and each name once. `field(name)` finds one, walking a small object and going
through an index built on the first lookup in a large one; `fieldAt` and `for` reach them in order. `JsonObject.of`
builds one and throws when a name repeats.

`field`, `at`, `asBool`, `asInteger`, `asNumber`, `asText`, `asList` and `asObject` answer null when the value is not of
that kind. Check each nullable result before calling the next method. A missing field gives null; a field
whose JSON value is `null` gives the enum case `JsonValue.Null`.

## JSON Schema

`std.wire.JsonSchema` describes the JSON that `Json.encode` writes for a type and `Json.decode` reads, as a JSON Schema
(draft 2020-12) made while compiling:

```haxe
import std.wire.JsonSchema;

/** Where to look. */
typedef Query = {
	/** Words to find. */
	var text:String;

	@:name("max_results") var limit:Null<Int>;
}

final schema = JsonSchema.of<Query>(); // a JsonValue, parsed at each call: keep it
final text = JsonSchema.toJson<Query>(); // a constant String
```

| Type | Schema |
| --- | --- |
| `Int`, `Int64`; `Float`; `Bool`; `String` | `integer`; `number`; `boolean`; `string` |
| `Null<T>` | `anyOf` the schema of `T` and `null` |
| `Array<T>`, `std.collections.ReadonlyArray<T>` | `array` with `items` |
| `Map<K, V>`, `std.collections.ReadonlyMap<K, V>` | `object` with `additionalProperties` |
| class, struct or typedef | `object` with `properties`, `required` and `additionalProperties: false` |
| raw-value enum, closed enum abstract | its type with an `enum` of its values |
| enum marked `@:wire(string)` | `string` with an `enum` of its constructors' names |
| other enum | `oneOf` an object per constructor: `{"Name": [payload...]}`, or tagged with `@:wire(tag = "...")` |
| `JsonValue` | `{}`, which accepts everything |

Names are the codec's (`@:rename("...")` or `@:name("...")`), and `required` leaves out nullable fields and those with a
default. A field whose default is a number, string, `Bool` or `null` literal has it as `default`; other defaults, `3 + 4` among them, are left out.
A constructor without a payload is `{"Name": []}` like any other, as that is what `Json.encode` writes; mark an enum
without payloads `@:wire(string)`, or give it raw values (`enum Color:String`), to have plain strings. A type the codec refuses, a recursive one among them, is a
compile error. Structures do not say which typedef named them: when several typedefs declare the same fields, only one
marked `@:wire` gives its comments.
The annotations of one typedef, below included, hold for every typedef with the same fields, and two that both have some are
a compile error.

Annotations on a field add what its value may be:

| Annotation | On | Keyword |
| --- | --- | --- |
| `@:min(n)`, `@:max(n)` | a number | `minimum`, `maximum` |
| `@:minLength(n)`, `@:maxLength(n)` | a `String` | `minLength`, `maxLength`, in code points |
| `@:pattern("regex")` | a `String` | `pattern` |
| `@:minItems(n)`, `@:maxItems(n)` | an `Array` or `ReadonlyArray` | `minItems`, `maxItems` |

The field may be nullable, and its limits are then about a value that is not null. The arguments are literals; one of the wrong
kind, an annotation on another type and a minimum above its maximum are compile errors. `Json.decode` does not check the
limits, and skips fields the schema does not have: [`ServiceDispatch`](RPC.md#limits-on-arguments) refuses both, before it
calls a method.

## Errors

`Json.parse` answers `Result<JsonValue, JsonError>`. The error says where the text stops being JSON, as a `TextIndex`
into it:

| Error | When |
| --- | --- |
| `UnexpectedEnd` | the text ends inside a value, or holds none |
| `Unexpected(at)` | the character at `at` cannot be there, trailing text after the value included |
| `NumberOutOfRange(at)` | a number too large to be a finite `Float` |
| `DuplicateField(name, at)` | an object repeats a field name |
| `TooDeep(at)` | arrays and objects nest more than the limit, 512 unless `parse` is given another |

A repeated name is an error rather than the last one winning, so two readers of the same text cannot disagree about
what it holds. A lone surrogate escape (`"\ud800"`) is refused, as it is no character.

## Reading a token at a time

```haxe
var reader = new JsonReader('{"items": [1, 2]}');
reader.next(); // ObjectStart
reader.next(); // Name("items")
reader.next(); // ListStart
reader.next(); // Integer(1)
```

`next()` answers a `JsonToken`: a value (`Null`, `Bool`, `Integer`, `Number`, `Text`), `ListStart` and `ListEnd`,
`ObjectStart`, a field's `Name` and `ObjectEnd`, then `End` once the one value is read and only white space follows.
When the text is not JSON it answers `Failed(error)`, and the same from then on. `skipValue(token)` moves past the value
a token starts. The reader refuses the same things `parse` does, as it reaches them.

## Writing a token at a time

```haxe
var writer = new JsonWriter();
writer.beginObject().name("items").beginArray().int(1).float(2.5).endArray().endObject();
writer.toString(); // {"items":[1,2.5]}
```

`JsonWriter` places the commas, colons and, given an indent, the lines. It does not check the nesting: each value in an
object follows its `name`, and each `begin` has its `end`. `float` writes a whole number without a fraction and `null`
for one that is not finite, unlike `Json.print`.

## Typed JSON and TOML serialization

For concrete models, Haxeon generates codecs directly from your declarations without a version envelope, using the
same schema model as [JsonWire](JSON_WIRE.md) and [MessagePack](MESSAGEPACK.md):

| Entry point | Signature / behavior |
| --- | --- |
| `std.json.Json.encode(value)` | Encodes a concrete value as plain JSON text. `Int64` emits as a JSON number; `Map<String, V>` and `Map<Int, V>` emit as objects; classes, structs, and typedefs emit as objects keyed by field name. |
| `std.json.Json.decode<T>(text)` | Returns `Result<T, WireError>`. Unknown fields are ignored, missing `Null<T>` fields decode as `null`, and fields with default initializers keep their defaults when omitted: a literal, or for a scalar field an expression of literals and operators (`3 + 4`). A type may hold itself (`struct Node { public final children:Array<Node>; }`); encoding a value that contains itself never ends. |
| `std.toml.Toml.decode<T>(text)` | Decodes TOML tables, nested `[sections]`, and `[[arrays]]` of tables into the same typed models, returning `Result<T, WireError>`. |

Supported mapping rules and metadata:

- **Raw-value enums** (`enum Role:String`, `enum StatusCode:Int`) serialize directly as their underlying string or
  integer values and reject unknown raw values on decode.
- **`@:rename("name")`** overrides the serialized key of a field or the wire name of an enum case.
- **`@:omitNull`** on a nullable field — or on an entire class, typedef, or enum — omits `null` fields during encoding.
- **`@:wire(tag = "type")`** on an enum encodes cases as internally tagged objects
  (`{"type":"user_joined","user":"Ada"}`), accepting the tag field in any position on decode.
- **`JsonValue` passthrough:** a field typed as `JsonValue` embeds or captures arbitrary untyped JSON inside an
  otherwise typed model.
