package std.rpc;

import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.wire.JsonSchema;
import std.wire.WireError;
import std.wire.WireFailure;

/*
 * A service interface as a table of methods callable with JSON, for a protocol such as MCP: called as
 * `ServiceDispatch.of<Service>(implementation)` after `import std.rpc.ServiceDispatch;`. Code in the same process calls the
 * implementation itself, with typed values. `RpcConnection` serves an interface to a typed peer instead.
 */

/** One method of a service: how to describe it to a caller, and how to call it with JSON. */
typedef ServiceMethodInfo = {
	/** The method's name, or the one `@:name("...")` gives it. */
	final name:String;

	/** The prose of the method's doc comment, or an empty string. */
	final doc:String;

	/** Whether the method is marked `@:readOnly`: it changes nothing. */
	final readOnly:Bool;

	/**
	 * The JSON Schema of the arguments, always an object's: the fields of a method's one parameter when it is a record, and
	 * otherwise a field for each parameter.
	 */
	final inputSchema:JsonValue;

	/** The JSON Schema of an answer: of the `Ok` value for a method that returns a `Result`, and `null`'s for one that returns nothing. */
	final outputSchema:JsonValue;

	/**
	 * Calls the method with a JSON object of arguments. The `Err` says which argument is missing or malformed, in which case
	 * the method is not called, or is the text of the `Err` the method returned. An exception the method throws passes through.
	 */
	final invokeJson:JsonValue->Result<JsonValue, String>;
}

/**
 * The methods of interface `Service`, in the order it declares them, called on `implementation`. Parameters and results are
 * types `Json.encode` takes; a method cannot return a `Future`.
 */
extern function of<Service>(implementation:Service):Array<ServiceMethodInfo>;

// What follows is called by the code the compiler makes for `of`.

internal function describe(name:String, doc:String, readOnly:Bool, inputSchema:JsonValue, outputSchema:JsonValue,
		@:escaping prepare:JsonValue-> (() -> Result<String, String>)):ServiceMethodInfo
	return {
		name: name,
		doc: doc,
		readOnly: readOnly,
		inputSchema: inputSchema,
		outputSchema: outputSchema,
		invokeJson: input -> invoke(inputSchema, prepare, input)
	};

internal function invoke(schema:JsonValue, prepare:JsonValue-> (() -> Result<String, String>),
		input:JsonValue):Result<JsonValue, String> {
	var call:() -> Result<String, String>;
	// Only reading the arguments is guarded: a `WireFailure` the method throws is the method's.
	try {
		if (input.asObject() == null)
			throw WireFailure(Malformed("Expected a JSON object of arguments"));
		requireFields(schema, input, "");
		call = prepare(input);
	} catch (failure:WireFailure) {
		return Err(failure.message);
	}
	return call().map<JsonValue>(text -> Json.parse(text).unwrap());
}

/**
 * Fails for a field `schema` requires that `value` lacks, in the records and lists it holds. The decoder reads a missing number,
 * string, list or map as an empty one, which a caller of a method must not be given in place of an argument.
 */
internal function requireFields(schema:JsonValue, value:JsonValue, path:String):Void {
	switch value {
		case Null:
		case List(items):
			final itemSchema = present(schema).field("items");
			if (itemSchema != null)
				for (index in 0...items.length)
					requireFields(itemSchema, items[index], '$path[$index]');
		case Object(fields):
			final shape = present(schema);
			for (name in shape.field("required")?.asList() ?? [])
				if (fields.field(name.asText() ?? "") == null)
					throw WireFailure(Malformed('Missing required argument "${join(path, name.asText() ?? "")}"'));
			final properties = shape.field("properties");
			final others = shape.field("additionalProperties");
			for (field in fields) {
				final fieldSchema = properties?.field(field.name) ?? others;
				if (fieldSchema != null)
					requireFields(fieldSchema, field.value, join(path, field.name));
			}
		case _:
	}
}

/** The schema of a value that is not null: the first alternative of a nullable type's `anyOf`. */
internal function present(schema:JsonValue):JsonValue
	return schema.field("anyOf")?.at(0) ?? schema;

internal function join(path:String, name:String):String
	return path.isEmpty() ? name : '$path.$name';

/** The text of argument `name` of `input`, `null` for a missing one; of `input` itself for no name. */
internal function argumentText(input:JsonValue, name:Null<String>):String
	return Json.print(name == null ? input : input.field(name) ?? JsonValue.Null);

/** The value read for argument `name`, or for them all for no name. */
internal function argumentValue<T>(name:Null<String>, decoded:Result<T, WireError>):T
	return switch decoded {
		case Ok(value): value;
		case Err(error):
			final reason = WireFailure(error).message;
			throw WireFailure(Malformed(name == null
				? 'Invalid arguments: $reason' : 'Invalid argument "$name": $reason'));
	}

/** An argument the caller may leave out, and the parameter's default. */
internal function orDefault<T>(value:Null<T>, fallback:T):T
	return value ?? fallback;

/** A property of the arguments' schema: `schema`, described by `doc` unless that is empty. */
internal function property(name:String, doc:String, schema:JsonValue):JsonField {
	if (doc.isEmpty())
		return JsonField(name, schema);
	final fields:Array<JsonField> = [];
	final shape = schema.asObject();
	if (shape != null)
		for (field in shape)
			if (field.name != "description")
				fields.push(field);
	fields.push(JsonField("description", Text(doc)));
	return JsonField(name, Object(JsonObject.of(fields)));
}

internal function argumentsSchema(properties:Array<JsonField>, required:Array<String>):JsonValue {
	final fields = [
		JsonField("type", Text("object")),
		JsonField("properties", Object(JsonObject.of(properties)))
	];
	if (required.length > 0)
		fields.push(JsonField("required", List([for (name in required) Text(name)])));
	fields.push(JsonField("additionalProperties", Bool(false)));
	return Object(JsonObject.of(fields));
}

/** The answer of a method that cannot fail, as JSON text. */
internal function answered(text:String):Result<String, String>
	return Ok(text);

internal function settled<T, E>(result:Result<T, E>, encode:T->String, message:E->String):Result<String, String>
	return switch result {
		case Ok(value): Ok(encode(value));
		case Err(error): Err(message(error));
	}

internal function settledNothing<E>(result:Result<Void, E>, message:E->String):Result<String, String>
	return switch result {
		case Ok(): Ok("null");
		case Err(error): Err(message(error));
	}
