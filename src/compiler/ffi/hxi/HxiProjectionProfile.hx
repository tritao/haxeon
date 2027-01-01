package compiler.ffi.hxi;

import compiler.core.InternalError;
import compiler.core.JsonValues;
import std.json.JsonObject;
import std.json.JsonValue;

typedef HxiResultErrorProjection = {
	final successValue:String;
	final diagnosticFunction:Null<String>;
	/** The function a checked helper throws the result of, called as `failure(result, operation, diagnostic)`. */
	final failure:String;
	final checkedSuffix:String;
}

/**
 * Haxe-facing naming policy layered on top of a generated HXI ABI model.
 *
 * This deliberately contains presentation names only. Native symbols,
 * layouts, and pointer contracts remain owned by HXI.
 */
class HxiProjectionProfile {
	public final interfaceName:Null<String>;
	public final packageName:Null<String>;
	public final functionModule:Null<String>;
	public final typeModule:Null<String>;
	public final constantModule:Null<String>;
	public final dependencyModules:Map<String, String>;
	public final dependencyTypeModules:Map<String, String>;
	public final typePrefix:Null<String>;
	public final functionPrefix:Null<String>;
	public final functionCase:String;
	public final fieldCase:String;
	public final constantPrefix:Null<String>;
	public final constantCase:String;
	public final callbackErrorType:Null<String>;
	public final enumValuePrefixes:Array<String>;
	public final typeNames:Map<String, String>;
	public final enumNames:Map<String, String>;
	public final enumValueNames:Map<String, Map<String, String>>;
	public final functionNames:Map<String, String>;
	public final fieldNames:Map<String, String>;
	public final constantNames:Map<String, String>;
	public final resultPolicies:Map<String, HxiResultErrorProjection>;

	public function new(?interfaceName:String, ?typePrefix:String, ?enumValuePrefixes:Array<String>,
			?typeNames:Map<String, String>,
			?enumNames:Map<String, String>, ?enumValueNames:Map<String, Map<String, String>>,
			?functionNames:Map<String, String>,
			?fieldNames:Map<String, String>, ?constantNames:Map<String, String>, ?functionPrefix:String,
			functionCase:String = "preserve",
			fieldCase:String = "preserve", ?constantPrefix:String, constantCase:String = "preserve",
			?resultPolicies:Map<String, HxiResultErrorProjection>, ?callbackErrorType:String,
			?packageName:String, ?functionModule:String,
			?typeModule:String, ?constantModule:String, ?dependencyModules:Map<String, String>,
			?dependencyTypeModules:Map<String, String>) {
		this.interfaceName = interfaceName;
		this.packageName = packageName;
		this.functionModule = functionModule == null ? interfaceName : functionModule;
		this.typeModule = typeModule;
		this.constantModule = constantModule;
		this.dependencyModules = dependencyModules == null ? [] : dependencyModules;
		this.dependencyTypeModules = dependencyTypeModules == null ? [] : dependencyTypeModules;
		this.typePrefix = typePrefix;
		this.functionPrefix = functionPrefix;
		this.functionCase = validateCase(functionCase);
		this.fieldCase = validateCase(fieldCase);
		this.constantPrefix = constantPrefix;
		this.constantCase = validateCase(constantCase);
		this.callbackErrorType = callbackErrorType;
		this.enumValuePrefixes = enumValuePrefixes == null ? [] : enumValuePrefixes;
		this.typeNames = typeNames == null ? [] : typeNames;
		this.enumNames = enumNames == null ? [] : enumNames;
		this.enumValueNames = enumValueNames == null ? [] : enumValueNames;
		this.functionNames = functionNames == null ? [] : functionNames;
		this.fieldNames = fieldNames == null ? [] : fieldNames;
		this.constantNames = constantNames == null ? [] : constantNames;
		this.resultPolicies = resultPolicies == null ? [] : resultPolicies;
	}

	public static function empty():HxiProjectionProfile
		return new HxiProjectionProfile();

	/** The interface the projection manifest in `source` projects, without reading the rest of it. */
	public static function interfaceOf(path:String, source:String):String
		return requiredString(object(path, source), "interface", path);

	static function object(path:String, source:String):JsonObject {
		var value:JsonValue;
		try {
			value = JsonValues.parse(source);
		} catch (error:Exception) {
			throw new InternalError('Invalid Haxe projection profile "$path": ${error}');
		}
		var fields = value.asObject();
		if (fields == null)
			throw new InternalError('Invalid Haxe projection profile "$path": expected a JSON object');
		return fields;
	}

	/** Parses the stable, Haxe-specific projection manifest format. */
	public static function parse(path:String, source:String):HxiProjectionProfile {
		var value = object(path, source);

		var interfaceName = requiredString(value, "interface", path),
			packageName = optionalString(value, "package", path),
			typePrefix = optionalString(value, "typePrefix", path),
			functionPrefix = optionalString(value, "functionPrefix", path),
			functionCase = optionalCase(value, "functionCase", path),
			fieldCase = optionalCase(value, "fieldCase", path),
			constantPrefix = optionalString(value, "constantPrefix", path),
			constantCase = optionalCase(value, "constantCase", path),
			callbackErrorType = optionalString(value, "callbackErrorType", path),
			enumValuePrefixes = stringArray(value, "enumValuePrefixes", path),
			typeNames = stringMap(value, "typeNames", path),
			enumNames = stringMap(value, "enumNames", path),
			enumValueNames = nestedStringMap(value, "enumValueNames", path),
			functionNames = stringMap(value, "functionNames", path),
			fieldNames = nestedStringMap(value, "fieldNames", path),
			constantNames = stringMap(value, "constantNames", path),
			resultPolicies = resultPolicyMap(value, "resultPolicies", path),
			functionModule = optionalString(value, "functionModule", path),
			typeModule = optionalString(value, "typeModule", path),
			constantModule = optionalString(value, "constantModule", path),
			dependencyModules = stringMap(value, "dependencyModules", path),
			dependencyTypeModules = stringMap(value, "dependencyTypeModules", path);
		if (value.has("modules")) {
			var modules = value.object("modules");
			if (modules == null)
				throw new InternalError('Invalid Haxe projection profile "$path": "modules" must be an object');
			var configuredFunctions = moduleString(modules, "functions", path),
				configuredTypes = moduleString(modules, "types", path),
				configuredConstants = moduleString(modules, "constants", path);
			if (configuredFunctions != null)
				functionModule = configuredFunctions;
			if (configuredTypes != null)
				typeModule = configuredTypes;
			if (configuredConstants != null)
				constantModule = configuredConstants;
		}
		if (functionModule == null)
			functionModule = interfaceName;
		return new HxiProjectionProfile(interfaceName, typePrefix, enumValuePrefixes, typeNames, enumNames,
			enumValueNames, functionNames,
			flattenFieldNames(fieldNames), constantNames, functionPrefix, functionCase, fieldCase, constantPrefix,
			constantCase, resultPolicies,
			callbackErrorType, packageName, functionModule, typeModule, constantModule, dependencyModules,
			dependencyTypeModules);
	}

	static function moduleString(value:JsonObject, field:String, path:String):Null<String> {
		var result = JsonValues.get(value, field);
		if (result == null)
			return null;
		var text = result.asText();
		if (text == null || text.isEmpty())
			throw new InternalError('Invalid Haxe projection profile "$path": "modules.$field" must be a non-empty string');
		return text;
	}

	static function resultPolicyMap(value:JsonObject, field:String, path:String):Map<String, HxiResultErrorProjection> {
		if (!value.has(field))
			return [];
		var raw = value.object(field);
		if (raw == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" must be an object');
		var result:Map<String, HxiResultErrorProjection> = [];
		for (entry in raw) {
			var resultType = entry.name, item = entry.value.asObject();
			if (item == null)
				throw new InternalError('Invalid Haxe projection profile "$path": "$field.$resultType" must be an object');
			var policyPath = '$field.$resultType',
				successValue = requiredPolicyString(item, "successValue", policyPath, path),
				diagnosticFunction = optionalPolicyString(item, "diagnosticFunction", policyPath, path),
				failure = requiredPolicyString(item, "failure", policyPath, path),
				checkedSuffix = optionalPolicyString(item, "checkedSuffix", policyPath, path);
			result.set(resultType, {
				successValue: successValue,
				diagnosticFunction: diagnosticFunction,
				failure: failure,
				checkedSuffix: checkedSuffix == null ? "_checked" : checkedSuffix
			});
		}
		return result;
	}

	static function requiredPolicyString(value:JsonObject, field:String, policyPath:String, path:String):String {
		var result = optionalPolicyString(value, field, policyPath, path);
		if (result == null || result.isEmpty())
			throw new InternalError('Invalid Haxe projection profile "$path": "$policyPath.$field" is required');
		return result;
	}

	static function optionalPolicyString(value:JsonObject, field:String, policyPath:String, path:String):Null<String> {
		var result = JsonValues.get(value, field);
		if (result == null)
			return null;
		var text = result.asText();
		if (text == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$policyPath.$field" must be a string');
		return text;
	}

	static function optionalCase(value:JsonObject, field:String, path:String):String {
		var result = optionalString(value, field, path);
		return result == null ? "preserve" : result;
	}

	static function validateCase(value:String):String {
		if (value != "preserve" && value != "camel")
			throw new InternalError('Invalid Haxe projection case "$value"; expected "preserve" or "camel"');
		return value;
	}

	static function flattenFieldNames(value:Map<String, Map<String, String>>):Map<String, String> {
		var result:Map<String, String> = [];
		for (typeName => fields in value)
			for (fieldName => projected in fields)
				result.set(typeName + "." + fieldName, projected);
		return result;
	}

	static function requiredString(value:JsonObject, field:String, path:String):String {
		var result = optionalString(value, field, path);
		if (result == null || result.isEmpty())
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" is required');
		return result;
	}

	static function optionalString(value:JsonObject, field:String, path:String):Null<String> {
		var result = JsonValues.get(value, field);
		if (result == null)
			return null;
		var text = result.asText();
		if (text == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" must be a string');
		return text;
	}

	static function stringArray(value:JsonObject, field:String, path:String):Array<String> {
		if (!value.has(field))
			return [];
		var items = value.array(field);
		if (items == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" must be an array');
		var result:Array<String> = [];
		for (item in items) {
			var text = item.asText();
			if (text == null)
				throw new InternalError('Invalid Haxe projection profile "$path": "$field" must contain only strings');
			result.push(text);
		}
		return result;
	}

	static function stringMap(value:JsonObject, field:String, path:String):Map<String, String> {
		if (!value.has(field))
			return [];
		return stringEntries(value.field(field), field, path);
	}

	/** The strings of the table `value`, which errors call `field`. */
	static function stringEntries(value:Null<JsonValue>, field:String, path:String):Map<String, String> {
		var raw = value == null ? null : value.asObject();
		if (raw == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" must be an object');
		var result:Map<String, String> = [];
		for (entry in raw) {
			var key = entry.name, text = entry.value.asText();
			if (text == null)
				throw new InternalError('Invalid Haxe projection profile "$path": "$field.$key" must be a string');
			result.set(key, text);
		}
		return result;
	}

	static function nestedStringMap(value:JsonObject, field:String, path:String):Map<String, Map<String, String>> {
		if (!value.has(field))
			return [];
		var raw = value.object(field);
		if (raw == null)
			throw new InternalError('Invalid Haxe projection profile "$path": "$field" must be an object');
		var result:Map<String, Map<String, String>> = [];
		// An inner table's errors have always called it "value".
		for (entry in raw)
			result.set(entry.name, stringEntries(entry.value, "value", path));
		return result;
	}
}
