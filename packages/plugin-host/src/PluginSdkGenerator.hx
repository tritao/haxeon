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
}

/**
	Generates a typed Haxeon virtual SDK module directly from `ServiceDispatch.of<HostService>(...)` metadata,
	eliminating hand-written stringified `.hx` SDK blobs and keeping plugin-side signatures in lockstep with
	`@:service` host interfaces.
 **/
class PluginSdkGenerator {
	/** Generates Haxeon source for a typed plugin facade calling `methods` via `haxeon.PluginRpc`. */
	public static function generate(options:PluginSdkOptions, methods:ReadonlyArray<ServiceMethodInfo>):String {
		var lines:Array<String> = [];
		if (!options.packageName.isEmpty())
			lines.push('package ${options.packageName};');
		lines.push("import haxeon.PluginRpc;");
		lines.push("import std.json.Json;");
		lines.push("import std.json.JsonField;");
		lines.push("import std.json.JsonObject;");
		lines.push("import std.json.JsonValue;");
		lines.push('class ${options.className} {');
		if (options.apiVersion != null)
			lines.push('  public static inline final API_VERSION = ${options.apiVersion};');

		for (method in methods) {
			var methodIdent = sanitizeIdentifier(method.name);
			var params = extractParameters(method.inputSchema);
			var ret = returnKind(method.outputSchema);
			var sigParams = [for (p in params) '${p.name}:${p.haxeType}'].join(", ");
			var fieldExprs = [for (p in params) 'JsonField("${p.name}", ${p.encodeExpr})'].join(", ");
			var payloadExpr = params.length == 0
				? '"{}"'
				: 'Json.print(JsonValue.Object(JsonObject.of([$fieldExprs])))';
			var callExpr = switch ret.kind {
				case "String": 'PluginRpc.invokeString("${method.name}", $payloadExpr)';
				case "Bool": 'PluginRpc.invokeBool("${method.name}", $payloadExpr)';
				case "Int": 'PluginRpc.invokeInt("${method.name}", $payloadExpr)';
				case "Float": 'PluginRpc.invokeFloat("${method.name}", $payloadExpr)';
				case "Void": '_ = PluginRpc.invoke("${method.name}", $payloadExpr)';
				default: 'PluginRpc.invoke("${method.name}", $payloadExpr)';
			};
			if (ret.kind == "Void") {
				lines.push('  public static function $methodIdent($sigParams):Void { $callExpr; }');
			} else {
				lines.push('  public static function $methodIdent($sigParams):${ret.haxeType} return $callExpr;');
			}
		}

		if (options.includeGenericCall != false) {
			lines.push('  public static function callService(method:String, argsJson:String = "{}"):String return PluginRpc.invoke(method, argsJson);');
		}
		lines.push("}");
		return lines.join("\n") + "\n";
	}

	static function extractParameters(schema:JsonValue):Array<{name:String, haxeType:String, encodeExpr:String}> {
		var obj = schema.asObject();
		if (obj == null)
			return [];
		var propsValue = obj.field("properties");
		var props = propsValue?.asObject();
		if (props == null)
			return [];
		var out:Array<{name:String, haxeType:String, encodeExpr:String}> = [];
		for (field in props) {
			var propSchema = field.value.asObject();
			var kind = schemaType(propSchema);
			var haxeType = switch kind {
				case "string": "String";
				case "boolean": "Bool";
				case "integer": "Int";
				case "number": "Float";
				default: "String";
			};
			var encodeExpr = switch kind {
				case "string": 'JsonValue.Text(${field.name})';
				case "boolean": 'JsonValue.Bool(${field.name})';
				case "integer": 'JsonValue.Integer(${field.name})';
				case "number": 'JsonValue.Number(${field.name})';
				default: 'JsonValue.Text(${field.name})';
			};
			out.push({name: field.name, haxeType: haxeType, encodeExpr: encodeExpr});
		}
		return out;
	}

	static function returnKind(schema:JsonValue):{kind:String, haxeType:String} {
		var obj = schema.asObject();
		return switch schemaType(obj) {
			case "string": {kind: "String", haxeType: "String"};
			case "boolean": {kind: "Bool", haxeType: "Bool"};
			case "integer": {kind: "Int", haxeType: "Int"};
			case "number": {kind: "Float", haxeType: "Float"};
			case "null": {kind: "Void", haxeType: "Void"};
			default: {kind: "Raw", haxeType: "String"};
		};
	}

	static function schemaType(obj:Null<JsonObject>):String {
		if (obj == null)
			return "unknown";
		var direct = obj.string("type");
		if (direct != null)
			return direct;
		return "unknown";
	}

	static function sanitizeIdentifier(name:String):String {
		var afterDot = name.splitOnceLast(".")?.after ?? name;
		return afterDot.replace("-", "_");
	}
}
