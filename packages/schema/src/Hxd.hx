package std.schema;

import std.document.Block;
import std.document.Document;
import std.expression.Context;
import std.expression.Value;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Serialize a plain record as a single HXD block. Use one authoritative schema per call. */
@:generic function encode<T>(value:T, ?schema:Schema):Result<String, String> {
	final contract = schema == null ? try Schema.derive<T>() : schema;
	final json = try {
		Json.encode(value);
	} catch (error:Exception) {
		return Err(error.message);
	}
	return render(contract, json);
}

/** Resolve one HXD block into a typed record, including schema defaults and expressions. */
@:generic function decode<T>(source:String, ?schema:Schema, ?context:Context):Result<T, String> {
	final contract = schema == null ? try Schema.derive<T>() : schema;
	final tree = try payload(contract, source, context ?? new Context());
	return decodeTree<T>(tree, contract.root);
}

/** Bind a complete HXD hierarchy to a typed snapshot, retaining its source and reference graph. */
@:generic function bind<T>(source:String, schema:Schema, context:Context,
		path:Block->String):Result<Binding<T>, String> {
	final doc = switch Document.parse(source) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	return Binding.build(doc, schema, context, path, tree -> decodeTree<T>(tree, schema.root));
}

@:generic internal function decodeTree<T>(tree:JsonValue, root:String):Result<T, String> {
	return switch Json.decode<T>(Json.print(tree)) {
		case Ok(record):
			// Generated readers can skip unknown fields and fill omitted fields.
			// Compare the retained fields, including records nested inside arrays.
			final retained = switch Json.parse(Json.encode(record)) {
				case Ok(value): value;
				case Err(_): return Err("Invalid generated record");
			}
			_ = try checkFields(tree, retained, root);
			Ok(record);
		case Err(error): Err('Cannot decode $root: $error');
	}
}

internal function checkFields(input:JsonValue, output:JsonValue, path:String):Result<Void, String> {
	switch input {
		case Object(fields):
			final retained = output.asObject();
			if (retained == null) return Err('Expected record at $path');
			for (field in retained) if (!fields.has(field.name)) return Err('Missing field $path.${field.name}');
			for (field in fields) {
				final key = path + "." + field.name;
				final target = output.field(field.name);
				if (target == null) return Err('Unmapped field $key');
				_ = try checkFields(field.value, target, key);
			}
		case List(items):
			final saved = output.asList();
			if (saved == null || saved.length != items.length) return Err('List length changed at $path');
			for (i in 0...items.length) _ = try checkFields(items[i], saved[i], '$path[$i]');
		default:
	}
	return Ok();
}

internal function payload(schema:Schema, source:String, ctx:Context):Result<JsonValue, String> {
	final doc = switch Document.parse(source) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	final root = doc.roots[0];
	if (root.children.length != 0 || root.labels.length != 0 || root.id != null)
		return Err("Typed records require an unlabeled root without an ID or child blocks");
	final model = try schema.validate(doc, ctx, node -> node.kind);
	final rule = schema.rule(schema.root);
	if (rule == null) return Err("Missing root contract");
	final fields:Array<JsonField> = [];
	for (name => field in rule.fields) {
		if (root.field(name) == null && field.fallback == null) continue;
		final value = try model.resolve(schema.root + "." + name);
		fields.push(new JsonField(name, try toJson(value)));
	}
	return Ok(Object(JsonObject.of(fields)));
}

internal function toJson(value:Value, quantities:Bool = false):Result<JsonValue, String> {
	return switch value {
		case Nil: Ok(Null);
		case Boolean(b): Ok(Bool(b));
		case Text(text): Ok(Text(text));
		case Number(n, dimension):

			if (!n.isFinite()) return Err("Non-finite number");
			if (dimension != "") {
				if (!quantities) return Err('Cannot discard quantity dimension $dimension');
				return Ok(Object(JsonObject.of([
					new JsonField("amount", Number(n)),
					new JsonField("dimension", Text(dimension))
				])));
			}
			if (n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0) Ok(Integer(n.toInt()));
			else Ok(Number(n));
		case List(items):
			final result:Array<JsonValue> = [];
			for (item in items) result.push(try toJson(item, quantities));
			Ok(List(result));
		case Record(fields):
			final entries:Array<JsonField> = [];
			for (name => item in fields) entries.push(new JsonField(name, try toJson(item, quantities)));
			Ok(Object(JsonObject.of(entries)));
	}
}

internal function render(schema:Schema, json:String):Result<String, String> {
	final fields = switch Json.parse(json) {
		case Ok(Object(obj)): obj;
		default: return Err("Expected a record");
	}
	if (!identifier(schema.root)) return Err("Invalid block name");
	final lines = [schema.root + " {"];
	for (field in fields) {
		if (!identifier(field.name)) return Err('Invalid field name ${field.name}');
		lines.push('  ${field.name} = ' + (try literal(field.value)));
	}
	lines.push("}");
	final source = lines.join("\n") + "\n";
	// Check generated syntax and the same schema the reader will apply.
	_ = try payload(schema, source, new Context());
	return Ok(source);
}

internal function identifier(name:String):Bool {
	if (name.length == 0) return false;
	var first = true;
	for (c in name.utf16Units()) {
		if (!(c == 95 || c >= 65 && c <= 90 || c >= 97 && c <= 122 || !first && c >= 48 && c <= 57)) return false;
		first = false;
	}
	return true;
}

internal function literal(value:JsonValue):Result<String, String> {
	return switch value {
		case Object(fields):
			final entries:Array<String> = [];
			for (field in fields) {
				if (!identifier(field.name)) return Err('Invalid record key ${field.name}');
				entries.push(field.name + " = " + (try literal(field.value)));
			}
			Ok("{" + entries.join(", ") + "}");
		case List(items):
			final entries:Array<String> = [];
			for (item in items) entries.push(try literal(item));
			Ok("[" + entries.join(", ") + "]");
		case Integer(n) if (n > 9007199254740991 || n < -9007199254740991):
			Err("Integer exceeds exact HXD evaluation range");
		default: Ok(Json.print(value));
	}
}
