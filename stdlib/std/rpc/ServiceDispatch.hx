package std.rpc;

import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.regex.Regex;
import std.wire.JsonSchema;
import std.wire.WireError;
import std.wire.WireFailure;

/*
 * A service interface as a table of methods callable with JSON, for a protocol such as MCP: called as
 * `ServiceDispatch.of<Service>(implementation)` after `import std.rpc.ServiceDispatch;`. Code in the same process calls the
 * implementation itself, with typed values. `RpcConnection` serves an interface to a typed peer instead.
 */

/** Why a call through `ServiceDispatch` has no answer. */
enum DispatchError {
	/** The arguments were missing, malformed or outside what their annotations allow, as `message` says; the method was not called. */
	InvalidArgs(message:String);

	/**
	 * The method returned `Err(error)`: `message` is its text, and `data` the error as `Json.encode` writes it, which
	 * `errorSchema` describes, or null for a type `Json.encode` does not take.
	 */
	HandlerError(message:String, ?data:JsonValue);

	/** What went wrong, as text. */
	public function describe():String
		return switch this {
			case InvalidArgs(message), HandlerError(message, _): message;
		}
}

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
	 * The JSON Schema of the error's `data` for a method that returns a `Result`; null for one that does not, or whose error
	 * type `Json.encode` does not take.
	 */
	final errorSchema:Null<JsonValue>;

	/**
	 * Calls the method with a JSON object of arguments. It is not called for arguments `inputSchema` refuses (`InvalidArgs`). An
	 * exception the method throws passes through.
	 */
	final invokeJson:JsonValue->Result<JsonValue, DispatchError>;
}

/** `ServiceMethodInfo` for a method that may answer later (`ofAsync`). */
typedef AsyncServiceMethodInfo = {
	/** The method's name, or the one `@:name("...")` gives it. */
	final name:String;

	/** The prose of the method's doc comment, or an empty string. */
	final doc:String;

	/** Whether the method is marked `@:readOnly`: it changes nothing. */
	final readOnly:Bool;

	/** The JSON Schema of the arguments, as `ServiceMethodInfo.inputSchema`. */
	final inputSchema:JsonValue;

	/** The JSON Schema of an answer, as `ServiceMethodInfo.outputSchema`; for a method that returns a `Future`, of what it settles with. */
	final outputSchema:JsonValue;

	/** The JSON Schema of the error's `data`, as `ServiceMethodInfo.errorSchema`. */
	final errorSchema:Null<JsonValue>;

	/**
	 * Calls the method with a JSON object of arguments. The future has settled already when the arguments are refused
	 * (`InvalidArgs`) or the method does not return a `Future`. Otherwise it settles with the method's, `Cancelled` and
	 * `Stopped` included, and `cancel()` cancels that one. An exception the method throws passes through.
	 */
	final invokeJson:JsonValue->Future<Result<JsonValue, DispatchError>>;
}

/**
 * The methods of interface `Service`, in the order it declares them, called on `implementation`. Parameters and results are
 * types `Json.encode` takes. Each call answers at once, so a method cannot return a `Future`: `ofAsync` takes those.
 *
 * `@:min`, `@:max`, `@:minLength`, `@:maxLength`, `@:pattern`, `@:minItems` and `@:maxItems` on a parameter, or on a field of a
 * record in one, are in the schema and checked before each call. Throws for a `@:pattern` that `std.regex.Regex` does not
 * compile.
 */
extern function of<Service>(implementation:Service):Array<ServiceMethodInfo>;

/** The methods of interface `Service` as `of` gives them, which may return a `Future`: each call answers with one. */
extern function ofAsync<Service>(implementation:Service):Array<AsyncServiceMethodInfo>;

// What follows is called by the code the compiler makes for `of` and `ofAsync`.

internal function describe(name:String, doc:String, readOnly:Bool, inputSchema:JsonValue, outputSchema:JsonValue,
		errorSchema:Null<JsonValue>,
		@:escaping prepare:JsonValue-> (() -> Result<String, DispatchError>)):ServiceMethodInfo {
	final patterns = patternsOf(name, inputSchema);
	return {name: name,
		doc: doc,
		readOnly: readOnly,
		inputSchema: inputSchema,
		outputSchema: outputSchema,
		errorSchema: errorSchema,
		invokeJson: input -> switch prepared(inputSchema, patterns, prepare, input) {
			case Ok(call): parsed(call());
			case Err(error): Err(error);
		}
	};
}

internal function describeAsync(name:String, doc:String, readOnly:Bool, inputSchema:JsonValue, outputSchema:JsonValue,
		errorSchema:Null<JsonValue>,
		@:escaping prepare:JsonValue-> (() -> Future<Result<JsonValue, DispatchError>>)):AsyncServiceMethodInfo {
	final patterns = patternsOf(name, inputSchema);
	return {name: name,
		doc: doc,
		readOnly: readOnly,
		inputSchema: inputSchema,
		outputSchema: outputSchema,
		errorSchema: errorSchema,
		invokeJson: input -> switch prepared(inputSchema, patterns, prepare, input) {
			case Ok(call): call();
			case Err(error): Future.resolved((Err(error):Result<JsonValue, DispatchError>));
		}
	};
}

/**
 * The call of the method with the arguments `input` holds. Only reading them is guarded, and the caller makes the call: a
 * `WireFailure` the method throws is the method's.
 */
internal function prepared<T>(schema:JsonValue, patterns:Map<String, Regex>, prepare:JsonValue-> (() -> T),
		input:JsonValue):Result<() -> T, DispatchError> {
			try {
				if (input.asObject() == null)
					throw WireFailure(Malformed("Expected a JSON object of arguments"));
				checkArguments(schema, patterns, input, "");
				return Ok(prepare(input));
			} catch (failure:WireFailure) {
				return Err(InvalidArgs(failure.message));
			}
		}

/** An answer whose value is JSON text, which the compiler's codec wrote. */
internal function parsed(answer:Result<String, DispatchError>):Result<JsonValue, DispatchError>
	return answer.map<JsonValue>(text -> Json.parse(text).unwrap());

/**
 * Fails for a field `schema` requires that `value` lacks, for one it does not know where `additionalProperties` is false, and
 * for a number, string or list outside the limits it gives, in the records and lists `value` holds. The decoder reads a missing
 * number, string, list or map as an empty one, which a caller of a method must not be given in place of an argument, skips
 * unknown fields, and knows no limits. A value of another type is left for it to refuse.
 */
internal function checkArguments(schema:JsonValue, patterns:Map<String, Regex>, value:JsonValue, path:String):Void {
	final shape = present(schema);
	switch value {
		case Integer(_), Number(_):
			final least = shape.field("minimum"), most = shape.field("maximum");
			if (least != null && isLess(value, least))
				refuse(path, 'must be at least $least');
			if (most != null && isLess(most, value))
				refuse(path, 'must be at most $most');
		case Text(text):
			final least = limit(shape, "minLength"),
				most = limit(shape, "maxLength"),
				pattern = shape.field("pattern")?.asText();
			if (least != null || most != null) {
				// JSON Schema counts characters: code points, not UTF-16 units.
				final length = text.codePointCount();
				if (least != null && length < least)
					refuse(path, 'must have at least $least characters');
				if (most != null && length > most)
					refuse(path, 'must have at most $most characters');
			}
			if (pattern != null && patterns.get(pattern)?.isMatch(text) == false)
				refuse(path, 'must match the pattern $pattern');
		case List(items):
			final least = limit(shape, "minItems"),
				most = limit(shape, "maxItems"),
				itemSchema = shape.field("items"),
				leading = shape.field("prefixItems");
			if (least != null && items.length < least)
				refuse(path, 'must have at least $least items');
			if (most != null && items.length > most)
				refuse(path, 'must have at most $most items');
			for (index in 0...items.length) {
				final itemShape = leading?.at(index) ?? itemSchema;
				if (itemShape != null)
					checkArguments(itemShape, patterns, items[index], '$path[$index]');
			}
		case Object(fields):
			final record = constructorOf(shape, fields) ?? shape;
			for (name in record.field("required")?.asList() ?? [])
				if (fields.field(name.asText() ?? "") == null)
					throw WireFailure(Malformed('Missing required argument "${join(path, name.asText() ?? "")}"'));
			final properties = record.field("properties");
			final others = record.field("additionalProperties");
			for (field in fields) {
				final at = join(path, field.name);
				final fieldSchema = properties?.field(field.name) ?? others;
				if (fieldSchema == null)
					continue;
				if (fieldSchema.match(Bool(false)))
					throw WireFailure(Malformed('Unknown argument "$at"'));
				checkArguments(fieldSchema, patterns, field.value, at);
			}
		case _:
	}
}

internal function refuse(path:String, reason:String):Void
	throw WireFailure(Malformed('Invalid argument "$path": $reason'));

internal function limit(schema:JsonValue, keyword:String):Null<Int>
	return schema.asObject()?.int(keyword);

/** Whether the number `left` is less than `right`; two integers compare exactly. */
internal function isLess(left:JsonValue, right:JsonValue):Bool
	return switch [left, right] {
		case [Integer(first), Integer(second)]: first < second;
		case _: (left.asNumber() ?? 0.0) < (right.asNumber() ?? 0.0);
	}

/**
 * The schema of the constructor the object `fields` names, of the enum `schema` describes: its first property is the
 * constructor's name, or the tag that holds it. Null for another schema, or an object that names none of them.
 */
internal function constructorOf(schema:JsonValue, fields:JsonObject):Null<JsonValue> {
	for (entry in schema.field("oneOf")?.asList() ?? [])
		for (property in entry.field("properties")?.asObject() ?? JsonObject.of([])) {
			final tag = property.value.field("const")?.asText();
			if (tag == null ? fields.has(property.name) : fields.string(property.name) == tag)
				return entry;
			break;
		}
	return null;
}

/** The patterns `schema`, of the arguments of method `name`, gives strings, compiled. Throws for one `Regex` does not take. */
internal function patternsOf(name:String, schema:JsonValue):Map<String, Regex> {
	final patterns:Map<String, Regex> = [];
	function collect(schema:JsonValue):Void {
		final pattern = schema.field("pattern")?.asText();
		if (pattern != null && !patterns.exists(pattern))
			switch Regex.compile(pattern) {
				case Ok(regex): patterns.set(pattern, regex);
				case Err(error): throw Exception('@:pattern("$pattern") of service method "$name" is not one std.regex matches: $error');
			}
		for (property in schema.field("properties")?.asObject() ?? JsonObject.of([]))
			collect(property.value);
		for (keyword in ["items", "additionalProperties"]) {
			final element = schema.field(keyword);
			if (element != null)
				collect(element);
		}
		for (keyword in ["anyOf", "oneOf", "prefixItems"])
			for (element in schema.field(keyword)?.asList() ?? [])
				collect(element);
	}
	collect(schema);
	return patterns;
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

/**
 * A property of the arguments' schema: `schema`, with the parameter's default `fallback` unless that is null, and described by
 * `doc` unless that is empty.
 */
internal function property(name:String, doc:String, schema:JsonValue, fallback:Null<JsonValue>):JsonField {
	if (doc.isEmpty() && fallback == null)
		return JsonField(name, schema);
	final fields:Array<JsonField> = [];
	for (field in schema.asObject() ?? JsonObject.of([]))
		if (doc.isEmpty() || field.name != "description")
			fields.push(field);
	if (fallback != null)
		fields.push(JsonField("default", fallback));
	if (!doc.isEmpty())
		fields.push(JsonField("description", Text(doc)));
	return JsonField(name, Object(JsonObject.of(fields)));
}

/** `schema` with the keywords of the object `limits`, which are about the value of a nullable one. */
internal function constrained(schema:JsonValue, limits:JsonValue):JsonValue {
	final alternatives = schema.field("anyOf")?.asList();
	if (alternatives != null)
		return Object(JsonObject.of([
			JsonField("anyOf", List([constrained(alternatives[0], limits), alternatives[1]]))
		]));
	final fields:Array<JsonField> = [];
	for (source in [schema, limits])
		for (field in source.asObject() ?? JsonObject.of([]))
			fields.push(field);
	return Object(JsonObject.of(fields));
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
internal function answered(text:String):Result<String, DispatchError>
	return Ok(text);

/** The error of a method that returned an `Err`: its text, and its JSON text or null. */
internal function failed(message:String, data:Null<String>):DispatchError
	return HandlerError(message, data == null ? null : Json.parse(data).unwrap());

internal function settled<T, E>(result:Result<T, E>, encode:T->String,
		error:E->DispatchError):Result<String, DispatchError>
	return switch result {
		case Ok(value): Ok(encode(value));
		case Err(failure): Err(error(failure));
	}

internal function settledNothing<E>(result:Result<Void, E>, error:E->DispatchError):Result<String, DispatchError>
	return switch result {
		case Ok(): Ok("null");
		case Err(failure): Err(error(failure));
	}

/** What `ofAsync` gives for a method that answered at once. */
internal function immediate(answer:Result<String, DispatchError>):Future<Result<JsonValue, DispatchError>>
	return Future.resolved(parsed(answer));

/** The answer of a method that returned `work`, whose value `answer` makes one of. */
internal function pending<T>(work:Future<T>,
		@:escaping answer:T->Result<String, DispatchError>):Future<Result<JsonValue, DispatchError>> {
	final promise = answerTo(work);
	work.onComplete(outcome -> switch outcome {
		case Success(value): promise.complete(parsed(answer(value)));
		case Cancelled: promise.resolve(Cancelled);
		case Stopped: promise.resolve(Stopped);
	});
	return promise.future;
}

internal function pendingNothing(work:Future<Void>):Future<Result<JsonValue, DispatchError>> {
	final promise = answerTo(work);
	work.onComplete(outcome -> switch outcome {
		case Success(): promise.complete(Ok(JsonValue.Null));
		case Cancelled: promise.resolve(Cancelled);
		case Stopped: promise.resolve(Stopped);
	});
	return promise.future;
}

/** The promise of the answer `work` leads to, which can be cancelled when `work` can. */
internal function answerTo<T>(work:Future<T>):Promise<Result<JsonValue, DispatchError>> {
	final promise = Promise<Result<JsonValue, DispatchError>>();
	if (work.canCancel())
		promise.setControls(() -> {
			work.cancel();
		});
	return promise;
}
