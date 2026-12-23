package std.wire;

import std.json.Json;
import std.json.JsonValue;

/*
 * JSON Schemas (draft 2020-12) of the values `std.json.Json.encode` writes, called as `JsonSchema.of<Config>()` after
 * `import std.wire.JsonSchema;`. The compiler makes a schema from the same declaration as the type's codec: its wire names,
 * which fields may be left out, and its doc comments as descriptions.
 */

/**
 * The schema of a `T` as plain JSON. Each call builds a new value: keep it where it is read often. A type `Json.encode` does
 * not take, a recursive one among them, is a compile error.
 */
extern function of<T>():JsonValue;

/** The schema of a `T` as compact JSON text, which is a constant. */
extern function toJson<T>():String;

/** The value of `text`, a schema the compiler made. */
internal function parseSchema(text:String):JsonValue
	return Json.parse(text).unwrap();
