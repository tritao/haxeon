package compiler.ffi.hxi;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.HaxeProjectionModel.ProjectedEnum;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiDocumentation;
import compiler.ffi.hxi.HxiModel.HxiEnumValue;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.ffi.hxi.HxiProjectionProfile.HxiResultErrorProjection;

/** Identifier/path/keyword validation, projected naming, and declaration lookup helpers for HXI emission. */
class HxiNameValidator {
	public static function declarationName(declaration:HxiDeclaration):String
		return switch declaration {
			case Opaque(name, _) | Alias(name, _, _) | Handle(name, _, _, _) | Constant(name, _, _) | Structure(name, _,
				_) | Enumeration(name, _, _, _, _) | Callback(name, _, _, _, _) | Function(name, _, _, _, _, _, _,
				_): name;
		};

	public static function projectedEnumValueName(value:ProjectedEnum, nativeName:String):String {
		var projected = Lambda.find(value.values, entry -> entry.nativeName == nativeName);
		return projected == null
			? throw new InternalError('Missing projected enum value "${value.nativeName}.$nativeName"')
			: projected.name;
	}

	public static function functionNameForSymbol(declarations:Array<HxiDeclaration>, symbol:String):String {
		return switch functionDeclarationForSymbol(declarations, symbol) {
			case Function(name, _, _, _, _, _, _, _): name;
			case _: throw new InternalError('Native symbol "$symbol" is not an HXI function');
		};
	}

	public static function functionDeclarationForSymbol(declarations:Array<HxiDeclaration>,
			symbol:String):HxiDeclaration {
		for (declaration in declarations)
			switch declaration {
				case Function(name, _, _, declaredSymbol, _, _, _,
					_) if ((declaredSymbol == null ? name : declaredSymbol) == symbol):
					return declaration;
				case _:
			}
		throw new InternalError('Missing HXI function for native symbol "$symbol"');
	}

	public static function sortedKeys<T>(values:Map<String, T>):Array<String> {
		var result = [for (name in values.keys()) name];
		result.sort(Reflect.compare);
		return result;
	}

	public static function isProjectedType(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Opaque(_, _) | Handle(_, _, _, _) | Structure(_, _, _) | Enumeration(_, _, _, _, _) | Callback(_,
				_, _, _, _): true;
			case _: false;
		};

	public static function isEnumeration(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Enumeration(_, _, _, _, _): true;
			case _: false;
		};

	public static function isFunction(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Function(_, _, _, _, _, _, _, _): true;
			case _: false;
		};

	public static function isConstant(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Constant(_, _, _): true;
			case _: false;
		};

	public static function validateTypePath(path:String, entry:String, projected:String, isLocal:Bool):Void {
		var parts:Array<String> = projected == null ? [] : projected.split(".");
		if (parts.length == 0 || (isLocal && parts.length != 1))
			profileError(path, '$entry must be an unqualified type name for a declaration emitted by this interface');
		for (part in parts)
			if (!isHaxeTypeIdentifier(part))
				profileError(path, '$entry projects to invalid Haxe type name "$projected"');
	}

	/** A function named by its full path (`pack.Type.function`), as a result policy's `failure` is. */
	public static function validateFunctionPath(path:String, entry:String, projected:String):Void {
		var parts:Array<String> = projected == null ? [] : projected.split(".");
		if (parts.length < 2)
			profileError(path, '$entry must name a function by its type or module, as "pack.Type.function"');
		for (part in parts)
			if (!isHaxeIdentifier(part))
				profileError(path, '$entry names invalid Haxe function path "$projected"');
	}

	public static function validateIdentifier(path:String, entry:String, projected:String):Void
		if (!isHaxeIdentifier(projected) || isHaxeBuiltinTypeName(projected))
			profileError(path, '$entry projects to invalid Haxe identifier "$projected"');

	public static function validateEnumValueIdentifier(path:String, entry:String, projected:String):Void
		if (!isHaxeIdentifier(projected))
			profileError(path, '$entry projects to invalid Haxe identifier "$projected"');

	public static function isHaxeIdentifier(value:String):Bool {
		if (value == null || value.isEmpty())
			return false;
		var bytes = value.utf8Bytes();
		for (index in 0...bytes.length) {
			var code = bytes.get(index),
				letter = (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code);
			if (index == 0) {
				if (!letter && code != "_".code)
					return false;
			} else if (!letter && (code < "0".code || code > "9".code) && code != "_".code)
				return false;
		}
		return !isHaxeKeyword(value);
	}

	public static function isHaxeKeyword(value:String):Bool
		return switch value {
			case "abstract" | "break" | "case" | "cast" | "catch" | "class" | "continue" | "default" | "do" | "dynamic"
				| "else" | "enum" | "extends" | "extern" | "false" | "final" | "for" | "from" | "function" | "if"
				| "implements" | "import" | "in" | "inline" | "interface" | "macro" | "new" | "null" | "operator"
				| "overload" | "override" | "package" | "private" | "public" | "return" | "static" | "super" | "switch"
				| "this" | "throw" | "to" | "true" | "try" | "typedef" | "untyped" | "using" | "var" | "while": true;
			case _: false;
		};

	public static function isHaxeBuiltinTypeName(value:String):Bool
		return switch value {
			case "Bool" | "Float" | "Int" | "String" | "Void": true;
			case _: false;
		};

	public static function isHaxeTypeIdentifier(value:String):Bool
		return isHaxeIdentifier(value) && !isHaxeBuiltinTypeName(value);

	public static function addProjectedName(path:String, scope:String, projected:String, origin:String,
			names:Map<String, String>,
			allowBuiltinTypeName:Bool = false):Void {
		if (allowBuiltinTypeName)
			validateEnumValueIdentifier(path, '$scope.$origin', projected);
		else
			validateIdentifier(path, '$scope.$origin', projected);
		var previous = names.get(projected);
		if (previous != null)
			profileError(path, '$scope collision: $origin and $previous both project to "$projected"');
		names.set(projected, origin);
	}

	@:noReturn
	public static function profileError(path:String, message:String):Void
		throw new InternalError('Invalid Haxe projection profile "$path": $message');

	public static inline function emitDocumentation(output:StringBuilder, model:HxiInterface, name:String,
			indent:String = ""):Void
		emitDocumentationValue(output, model.documentation.get(name), indent);

	public static function emitDocumentationValue(output:StringBuilder, documentation:Null<HxiDocumentation>,
			indent:String = ""):Void {
		if (documentation == null || documentation.raw.isEmpty())
			return;
		if (indent.isEmpty())
			output.append(documentation.source);
		else if (indent == "\t")
			output.append(documentation.indentedSource);
		else {
			output.append(indent + "/**\n");
			for (line in documentation.lines)
				output.append(indent + " *" + (line.isEmpty() ? "" : " " + line) + "\n");
			output.append(indent + " */\n");
		}
	}

	public static inline function isOmitted(omitted:Null<Map<String, Bool>>, name:String):Bool
		return omitted != null && omitted.get(name) == true;

	public static function resultErrorProjection(type:HxiType,
			profile:Null<HxiProjectionProfile>):Null<HxiResultErrorProjection>
		return if (profile == null) null else switch type {
			case Named(name): profile.resultPolicies.get(name);
			case _: null;
		};

	public static function nativeFunctionResult(declarations:Array<HxiDeclaration>, name:String):HxiType {
		for (declaration in declarations)
			switch declaration {
				case Function(functionName, _, result, _, _, _, _, _) if (functionName == name):
					return result;
				case _:
			}
		throw new InternalError('Missing HXI function "$name"');
	}

	public static function resultSuccessMember(declarations:Map<String, HxiDeclaration>, enumName:String,
			nativeValue:String, profile:HxiProjectionProfile):String {
		switch declarations.get(enumName) {
			case Enumeration(name, _, _, values, _):
				var prefix = enumValuePrefix(values, profile, name);
				for (value in values)
					if (value.name == nativeValue)
						return enumValueName(value.name, prefix, name, profile);
			case _:
		}
		throw new InternalError('Missing success enum value "$enumName.$nativeValue"');
	}

	public static function upperFirst(value:String):String {
		if (value.isEmpty())
			return value;
		var rest = value.indexAfter(value.startIndex());
		return value.slice(value.startIndex(), rest).toUpperCase() + value.slice(rest);
	}

	public static function lowerFirst(value:String):String {
		if (value.isEmpty())
			return value;
		var rest = value.indexAfter(value.startIndex());
		return value.slice(value.startIndex(), rest).toLowerCase() + value.slice(rest);
	}

	public static function projectedFunctionName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.functionNames.get(value);
		if (mapped != null)
			return mapped;
		var stripped = stripPrefix(value, profile.functionPrefix);
		return profile.functionCase == "camel" ? camelCase(stripped) : value;
	}

	public static function projectedConstantName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.constantNames.get(value);
		if (mapped != null)
			return mapped;
		var stripped = stripPrefix(value, profile.constantPrefix);
		return profile.constantCase == "camel" ? camelCase(stripped) : value;
	}

	public static function projectedFieldName(typeName:String, value:String,
			profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.fieldNames.get(typeName + "." + value);
		return mapped == null ? profile.fieldCase == "camel" ? camelCase(value) : value : mapped;
	}

	public static function scalarPropertyName(name:String, fields:Array<String>):String {
		// Stock Haxe abstracts share one namespace for instance properties and generated helpers.
		var accessor = StringTools.startsWith(name, "get_") || StringTools.startsWith(name, "set_"),
			accessed = accessor ? name.removePrefix(StringTools.startsWith(name, "get_") ? "get_" : "set_") : "";
		return (isHaxeKeyword(name)
			|| name == "byteSize"
			|| name == "arrayOf"
			|| (accessor && Lambda.exists(fields, field -> accessed == field || accessed == field + "_bytes"
			|| accessed == field + "_packed"))
			|| StringTools.startsWith(name, "__hxi_")) ? '__hxi_field_$name' : name;
	}

	static function stripPrefix(value:String, prefix:Null<String>):String
		return prefix == null ? value : value.removePrefix(prefix);

	public static function enumTypeName(value:String, ?profile:HxiProjectionProfile):String {
		if (profile != null) {
			var explicit = profile.enumNames.get(value);
			if (explicit != null)
				return explicit;
		}
		if (profile != null) {
			var mapped = profile.typeNames.get(value);
			if (mapped != null)
				return mapped;
		}
		if (!value.contains("_") && value.toLowerCase() != value && value.toUpperCase() != value)
			return value;
		var parts = value.split("_");
		if (profile != null && profile.typePrefix != null && StringTools.startsWith(value, profile.typePrefix))
			parts = value.removePrefix(profile.typePrefix).split("_");
		return pascalCase(parts);
	}

	public static function projectedTypeName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var explicit = profile.typeNames.get(value);
		if (explicit != null)
			return explicit;
		var prefix = profile.typePrefix;
		if (prefix == null || !StringTools.startsWith(value, prefix))
			return value;
		return pascalCase(value.removePrefix(prefix).split("_"));
	}

	public static function projectedTypeReferenceName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null
			|| profile.typeModule == null
			|| profile.packageName == null
			|| profile.typeModule == profile.functionModule)
			return value;
		var generic = value.find("<");
		if (generic != null && generic != value.startIndex() && StringTools.endsWith(value, ">")) {
			var wrapper = value.slice(value.startIndex(), generic),
				inner = value.slice(value.indexAfter(generic)).removeSuffix(">");
			return wrapper + "<" + projectedTypeReferenceName(inner, profile) + ">";
		}
		if (value.contains(".") || value.isEmpty())
			return value;
		var first = value.slice(value.startIndex(), value.indexAfter(value.startIndex()));
		if (first.toUpperCase() != first
			|| value == "Bool"
			|| value == "Float"
			|| value == "Int"
			|| value == "String"
			|| value == "Void")
			return value;
		return profile.packageName + "." + profile.typeModule + "." + value;
	}

	public static function ownedTypeName(value:String, profile:Null<HxiProjectionProfile>):String {
		var projected = projectedTypeName(value, profile),
			qualified = projected.splitOnceLast(".");
		return qualified == null ? "Owned" + projected : qualified.before + ".Owned" + qualified.after;
	}

	/**
	 * The words every value name starts with, which projected value names drop. When they would be a whole value name (a
	 * single value, or one value naming another's prefix), a configured prefix or else the words the value shares with the
	 * enum's own C name (`nkui_composite_mode` for `NKUI_COMPOSITE_SOURCE_OVER`) are dropped instead.
	 */
	public static function enumValuePrefix(values:Array<HxiEnumValue>, ?profile:HxiProjectionProfile,
			?enumName:String):Array<String> {
		if (values.length == 0)
			return [];
		var prefix = values[0].name.split("_");
		for (index in 1...values.length) {
			var parts = values[index].name.split("_"), length = 0;
			while (length < prefix.length && length < parts.length
				&& prefix[length].toUpperCase() == parts[length].toUpperCase())
				length++;
			prefix = prefix.slice(0, length);
		}
		if (prefix.length == values[0].name.split("_").length && profile != null)
			for (configured in profile.enumValuePrefixes) {
				var configuredParts = configured.split("_");
				if (configuredParts.length != 0 && configuredParts[configuredParts.length - 1].isEmpty())
					configuredParts.pop();
				if (configuredParts.length < prefix.length) {
					var matches = true;
					for (index in 0...configuredParts.length)
						if (configuredParts[index].toUpperCase() != prefix[index].toUpperCase())
							matches = false;
					if (matches) {
						prefix = prefix.slice(0, configuredParts.length);
						break;
					}
				}
			}
		if (prefix.length == values[0].name.split("_").length && enumName != null) {
			var typeParts = enumName.split("_"), length = 0;
			while (length < prefix.length - 1 && length < typeParts.length
				&& prefix[length].toUpperCase() == typeParts[length].toUpperCase())
				length++;
			if (length > 0)
				prefix = prefix.slice(0, length);
		}
		return prefix;
	}

	public static function enumValueName(value:String, prefix:Array<String>, ?enumName:String,
			?profile:HxiProjectionProfile):String {
		if (profile != null && enumName != null) {
			var values = profile.enumValueNames.get(enumName);
			if (values != null) {
				var explicit = values.get(value);
				if (explicit != null)
					return explicit;
			}
		}
		var parts = value.split("_"),
			start = prefix.length < parts.length ? prefix.length : 0,
			projected = pascalCase(parts.slice(start));
		if (projected.isEmpty())
			projected = pascalCase(parts);
		var firstCode = projected.isEmpty() ? -1 : projected.utf8Bytes().get(0);
		if (firstCode >= "0".code && firstCode <= "9".code)
			projected = "Value" + projected;
		return projected;
	}

	static function pascalCase(parts:Array<String>):String {
		var result = "";
		for (part in parts)
			if (!part.isEmpty()) {
				var hasLowerCase = false;
				for (code in part.codePoints()) {
					if (code >= "a".code && code <= "z".code) {
						hasLowerCase = true;
						break;
					}
				}
				var normalized = hasLowerCase ? part : part.toLowerCase();
				result += upperFirst(normalized);
			}
		return result;
	}

	static function camelCase(value:String):String {
		var parts = value.split("_");
		var first = parts.shift();
		if (first == null)
			return value;
		return first.toLowerCase() + pascalCase(parts);
	}

	public static function escape(value:String):String {
		if (!value.contains("\\") && !value.contains('"'))
			return value;
		return StringTools.replace(StringTools.replace(value, "\\", "\\\\"), '"', '\\"');
	}
}
