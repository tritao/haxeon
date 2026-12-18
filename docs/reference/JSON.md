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
