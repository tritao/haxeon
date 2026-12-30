package haxeon.plugins;

import std.collections.ReadonlyArray;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch.ServiceMethodInfo;

/** Options for generating a typed virtual plugin SDK facade from `@:service` `ServiceMethodInfo` entries. */
typedef PluginSdkOptions = {
	/** Package name for the generated module (for example `"materia"`). */
	final packageName:String;

	/** Class name for the generated facade (for example `"ExtensionHost"`). */
	final className:String;

	/** Optional `API_VERSION` inline constant to emit on the generated class. */
	final ?apiVersion:Int;

	/** Whether to also emit a generic `callService(method, argsJson)` escape hatch (defaults to `true`). */
	final ?includeGenericCall:Bool;

	/** Optional extra static member declarations appended inside the generated class body. */
	final ?extraMembers:ReadonlyArray<String>;
}

private enum SchemaType {
	TStr;
	TBool;
	TInt;
	TFloat;
	TVoid;
	TRaw;
	TNullable(inner:SchemaType);
	TArray(item:SchemaType);
	TObject(typeName:String, fields:Array<{name:String, type:SchemaType, required:Bool}>);
}

/**
	Generates a typed Haxeon virtual SDK module directly from `ServiceDispatch.of<HostService>(...)` metadata,
	supporting primitives, `Null<T>`, `Array<T>`, and typed record `typedef`s while keeping plugin-side signatures
	in lockstep with `@:service` host interfaces.
 **/
class PluginSdkGenerator {
	/** Generates Haxeon source for a typed plugin facade calling `methods` via `haxeon.PluginRpc`. */
	public static function generate(options:PluginSdkOptions, methods:ReadonlyArray<ServiceMethodInfo>):String {
		var lines:Array<String> = [];
		var typeDecls:Array<String> = [];
		var declaredNames = Map<String, Bool>();
		var needsJsonHelpers = false;

		if (!options.packageName.isEmpty())
			lines.push('package ${options.packageName};');
		lines.push("import haxeon.PluginRpc;");
		lines.push("import std.json.Json;");
		lines.push("import std.json.JsonField;");
		lines.push("import std.json.JsonObject;");
		lines.push("import std.json.JsonValue;");

		var methodLines:Array<String> = [];
		for (method in methods) {
			var methodIdent = sanitizeIdentifier(method.name);
			var pascalMethod = toPascalCase(methodIdent);
			var params = extractParameters(method.inputSchema, pascalMethod, typeDecls, declaredNames);
			var retType = parseSchema(method.outputSchema, '${pascalMethod}Result', typeDecls, declaredNames);

			var sigParams:Array<String> = [];
			var fieldExprs:Array<String> = [];
			for (p in params) {
				if (p.required) {
					sigParams.push('${p.name}:${haxeTypeOf(p.type)}');
					fieldExprs.push('JsonField("${p.name}", ${encodeExpr(p.type, p.name)})');
				} else {
					var baseType = unwrapNullable(p.type);
					sigParams.push('?${p.name}:${haxeTypeOf(baseType)}');
					fieldExprs.push('JsonField("${p.name}", ${p.name} == null ? JsonValue.Null : ${encodeExpr(baseType, p.name)})');
				}
				if (usesComplexCodec(p.type))
					needsJsonHelpers = true;
			}
			var payloadExpr = params.length == 0
				? '"{}"'
				: 'Json.print(JsonValue.Object(JsonObject.of([${fieldExprs.join(", ")}])))';

			switch retType {
				case TVoid:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Void { _ = PluginRpc.invoke("${method.name}", $payloadExpr); }');
				case TStr:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):String return PluginRpc.invokeString("${method.name}", $payloadExpr);');
				case TBool:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Bool return PluginRpc.invokeBool("${method.name}", $payloadExpr);');
				case TInt:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Int return PluginRpc.invokeInt("${method.name}", $payloadExpr);');
				case TFloat:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Float return PluginRpc.invokeFloat("${method.name}", $payloadExpr);');
				case TRaw:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):String return PluginRpc.invoke("${method.name}", $payloadExpr);');
				default:
					needsJsonHelpers = true;
					var retHaxe = haxeTypeOf(retType);
					var decoded = decodeExpr(retType, "parsed");
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):$retHaxe {');
					methodLines.push('    final raw = PluginRpc.invoke("${method.name}", $payloadExpr);');
					methodLines.push('    final parsed = __parseJson(raw);');
					methodLines.push('    return $decoded;');
					methodLines.push('  }');
			}
		}

		for (decl in typeDecls)
			lines.push(decl);

		lines.push('class ${options.className} {');
		if (options.apiVersion != null)
			lines.push('  public static inline final API_VERSION = ${options.apiVersion};');
		for (line in methodLines)
			lines.push(line);

		if (options.includeGenericCall != false) {
			lines.push('  public static function callService(method:String, argsJson:String = "{}"):String return PluginRpc.invoke(method, argsJson);');
		}
		if (options.extraMembers != null) {
			for (extra in options.extraMembers)
				lines.push(extra);
		}
		if (needsJsonHelpers) {
			lines.push('  static function __parseJson(raw:String):JsonValue return switch Json.parse(raw) { case Ok(v): v; case Err(_): JsonValue.Text(raw); };');
			lines.push('  static function __asString(v:JsonValue):String return switch v { case Text(s): s; case Null: ""; default: Json.print(v); };');
			lines.push('  static function __asBool(v:JsonValue):Bool return switch v { case Bool(b): b; default: false; };');
			lines.push('  static function __asInt(v:JsonValue):Int return switch v { case Integer(i): i.toInt(); case Number(n): Math.round(n); default: 0; };');
			lines.push('  static function __asFloat(v:JsonValue):Float return switch v { case Number(n): n; case Integer(i): i.toFloat(); default: 0.0; };');
			lines.push('  static function __asArray(v:JsonValue):Array<JsonValue> return switch v { case List(items): items; default: []; };');
			lines.push('  static function __field(v:JsonValue, key:String):JsonValue { final obj = v.asObject(); return obj == null ? JsonValue.Null : (obj.field(key) ?? JsonValue.Null); }');
		}
		lines.push("}");
		return lines.join("\n") + "\n";
	}

	static function extractParameters(schema:JsonValue, methodHint:String, typeDecls:Array<String>,
			declaredNames:Map<String, Bool>):Array<{
				name:String,
				type:SchemaType,
				required:Bool
			}> {
		var obj = schema.asObject();
		if (obj == null)
			return [];
		var props = obj.field("properties")?.asObject();
		if (props == null)
			return [];
		var reqSet = readRequiredSet(obj);
		var out:Array<{name:String, type:SchemaType, required:Bool}> = [];
		for (field in props) {
			var hint = '${methodHint}${toPascalCase(field.name)}Input';
			var parsed = parseSchema(field.value, hint, typeDecls, declaredNames);
			var isRequired = reqSet.exists(field.name) && !isNullable(parsed);
			out.push({name: field.name, type: parsed, required: isRequired});
		}
		return out;
	}

	static function parseSchema(schema:JsonValue, typeHint:String, typeDecls:Array<String>,
			declaredNames:Map<String, Bool>):SchemaType {
		var obj = schema.asObject();
		if (obj == null)
			return TRaw;

		// Handle anyOf / oneOf nullable union: e.g. [{"type":"string"}, {"type":"null"}]
		var variants = obj.array("anyOf") ?? obj.array("oneOf");
		if (variants != null && variants.length == 2) {
			var nonNull:Null<JsonValue> = null;
			var hasNull = false;
			for (variant in variants) {
				if (variant.asObject()?.string("type") == "null")
					hasNull = true;
				else
					nonNull = variant;
			}
			if (hasNull && nonNull != null) {
				var inner = parseSchema(nonNull, typeHint, typeDecls, declaredNames);
				return isNullable(inner) ? inner : TNullable(inner);
			}
		}

		// Handle type: ["string", "null"]
		var typeField = obj.field("type");
		if (typeField != null) {
			switch typeField {
				case List(types):
					var hasNull = false;
					var primary:Null<String> = null;
					for (t in types) {
						var name = t.asText();
						if (name == "null")
							hasNull = true;
						else if (name != null)
							primary = name;
					}
					if (hasNull && primary != null) {
						var inner = parseNamedType(primary, obj, typeHint, typeDecls, declaredNames);
						return isNullable(inner) ? inner : TNullable(inner);
					}
					if (primary != null)
						return parseNamedType(primary, obj, typeHint, typeDecls, declaredNames);
				case Text(name):
					return parseNamedType(name, obj, typeHint, typeDecls, declaredNames);
				default:
			}
		}
		return TRaw;
	}

	static function parseNamedType(kind:String, obj:JsonObject, typeHint:String, typeDecls:Array<String>,
			declaredNames:Map<String, Bool>):SchemaType {
		return switch kind {
			case "string": TStr;
			case "boolean": TBool;
			case "integer": TInt;
			case "number": TFloat;
			case "null": TVoid;
			case "array":
				var itemsSchema = obj.field("items");
				var itemType = itemsSchema != null
					? parseSchema(itemsSchema, '${typeHint}Item', typeDecls, declaredNames)
					: TRaw;
				TArray(itemType);
			case "object":
				var props = obj.field("properties")?.asObject();
				if (props == null)
					return TRaw;
				var reqSet = readRequiredSet(obj);
				var fields:Array<{name:String, type:SchemaType, required:Bool}> = [];
				for (field in props) {
					var fieldType = parseSchema(field.value, '${typeHint}${toPascalCase(field.name)}', typeDecls,
						declaredNames);
					var isReq = reqSet.exists(field.name) && !isNullable(fieldType);
					fields.push({name: field.name, type: fieldType, required: isReq});
				}
				if (fields.length == 0)
					return TRaw;
				var uniqueName = claimTypeName(typeHint, declaredNames);
				var fieldDecls:Array<String> = [];
				for (f in fields) {
					var fType = f.required ? haxeTypeOf(f.type) : 'Null<${haxeTypeOf(unwrapNullable(f.type))}>';
					fieldDecls.push('  final ${f.name}:$fType;');
				}
				typeDecls.push('typedef $uniqueName = {\n${fieldDecls.join("\n")}\n}');
				TObject(uniqueName, fields);
			default: TRaw;
		};
	}

	static function haxeTypeOf(t:SchemaType):String {
		return switch t {
			case TStr, TRaw: "String";
			case TBool: "Bool";
			case TInt: "Int";
			case TFloat: "Float";
			case TVoid: "Void";
			case TNullable(inner): 'Null<${haxeTypeOf(inner)}>';
			case TArray(item): 'Array<${haxeTypeOf(item)}>';
			case TObject(name, _): name;
		};
	}

	static function isNullable(t:SchemaType):Bool {
		return switch t {
			case TNullable(_): true;
			default: false;
		};
	}

	static function unwrapNullable(t:SchemaType):SchemaType {
		return switch t {
			case TNullable(inner): inner;
			default: t;
		};
	}

	static function encodeExpr(t:SchemaType, expr:String):String {
		return switch t {
			case TStr, TRaw: 'JsonValue.Text($expr)';
			case TBool: 'JsonValue.Bool($expr)';
			case TInt: 'JsonValue.Integer(std.Int64.ofInt($expr))';
			case TFloat: 'JsonValue.Number($expr)';
			case TVoid: "JsonValue.Null";
			case TNullable(inner):
				'($expr == null ? JsonValue.Null : ${encodeExpr(inner, expr)})';
			case TArray(item):
				'JsonValue.List([for (__el in $expr) ${encodeExpr(item, "__el")}])';
			case TObject(_, fields):
				var parts:Array<String> = [];
				for (f in fields) {
					var access = '$expr.${f.name}';
					if (f.required) {
						parts.push('JsonField("${f.name}", ${encodeExpr(f.type, access)})');
					} else {
						var inner = unwrapNullable(f.type);
						parts.push('JsonField("${f.name}", $access == null ? JsonValue.Null : ${encodeExpr(inner, access)})');
					}
				}
				'JsonValue.Object(JsonObject.of([${parts.join(", ")}]))';
		};
	}

	static function decodeExpr(t:SchemaType, expr:String):String {
		return switch t {
			case TStr, TRaw: '__asString($expr)';
			case TBool: '__asBool($expr)';
			case TInt: '__asInt($expr)';
			case TFloat: '__asFloat($expr)';
			case TVoid: "null";
			case TNullable(inner):
				'(switch $expr { case Null: null; default: ${decodeExpr(inner, expr)}; })';
			case TArray(item):
				'[for (__el in __asArray($expr)) ${decodeExpr(item, "__el")}]';
			case TObject(name, fields):
				var assigns:Array<String> = [];
				for (f in fields) {
					var fieldExpr = '__field($expr, "${f.name}")';
					var decodedField = f.required
						? decodeExpr(f.type, fieldExpr)
						: decodeExpr(TNullable(unwrapNullable(f.type)), fieldExpr);
					assigns.push('${f.name}: $decodedField');
				}
				'({${assigns.join(", ")}}:$name)';
		};
	}

	static function usesComplexCodec(t:SchemaType):Bool {
		return switch t {
			case TNullable(_), TArray(_), TObject(_, _): true;
			default: false;
		};
	}

	static function readRequiredSet(obj:JsonObject):Map<String, Bool> {
		var set = Map<String, Bool>();
		var req = obj.array("required");
		if (req != null) {
			for (item in req) {
				var name = item.asText();
				if (name != null)
					set.set(name, true);
			}
		}
		return set;
	}

	static function claimTypeName(hint:String, used:Map<String, Bool>):String {
		var base = hint.isEmpty() ? "PluginRecord" : hint;
		if (!used.exists(base)) {
			used.set(base, true);
			return base;
		}
		var idx = 2;
		while (used.exists('$base$idx'))
			idx++;
		var chosen = '$base$idx';
		used.set(chosen, true);
		return chosen;
	}

	static function sanitizeIdentifier(name:String):String {
		var afterDot = name.splitOnceLast(".")?.after ?? name;
		return afterDot.replace("-", "_");
	}

	static function toPascalCase(name:String):String {
		var cleaned = name.replace(".", "_").replace("-", "_");
		var parts = cleaned.split("_");
		var out = "";
		for (part in parts) {
			if (part.isEmpty())
				continue;
			var start = part.startIndex();
			var next = part.indexAfter(start);
			out += part.slice(start, next).toUpperCase() + part.slice(next);
		}
		return out.isEmpty() ? "Record" : out;
	}
}
