package compiler.runtime;

import compiler.core.StdlibNames;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** Host types whose implementation is supplied by the HashLink/Haxe platform. */
class PlatformAbi {
	static final types:Map<String, Bool> = [
		StdlibNames.ENCODING => true,
		StdlibNames.JSON => true,
		StdlibNames.FILE => true,
		"Type.ValueType" => true
	];

	/**
	 * The stdlib module a platform method or field getter is written in, or null for a runtime native (named `__...`): a
	 * use must load that module, which its callers may not otherwise name.
	 */
	public static function sourceModule(target:String):Null<String> {
		if (StringTools.startsWith(target, "__"))
			return null;
		var dot = target.findLast(".");
		return dot == null || dot == target.startIndex() ? null : target.slice(target.startIndex(), dot);
	}

	/**
	 * The stdlib modules that implement methods of the platform types `module` declares, which a call of one adds to the program.
	 * They come with the declaring module, so the typer finds them loaded: the graph has them before any call is typed.
	 */
	public static function implementationModules(module:String):Array<String> {
		if (module != StdlibNames.BYTES)
			return [];
		var modules:Map<String, Bool> = [];
		var nativeNames = [StdlibNames.BYTES_OUTSIDE_BOUNDS].concat([for (method in bytesMethods) method.nativeName]);
		for (nativeName in nativeNames) {
			var implementation = sourceModule(nativeName);
			if (implementation != null)
				modules.set(implementation, true);
		}
		var sorted = [for (implementation in modules.keys()) implementation];
		sorted.sort(Reflect.compare);
		return sorted;
	}

	public static function isType(name:String):Bool
		return types.exists(name);

	/** Whether a platform-owned type may carry a compile-time native ABI tag. */
	public static function acceptsNativeTag(name:String):Bool
		return name == StdlibNames.NATIVE_HANDLE || name == StdlibNames.HL_ABSTRACT;

	public static function constructorArguments(name:String):Null<Array<CompilerType>>
		return switch name {
			default: null;
		};

	public static function valueType(name:String):CompilerType
		return switch name {
			default: CompilerType.TInstance(NominalKind.Class, DeclarationId.of(name), []);
		};

	public static function constructorNative(name:String):Null<String>
		return switch name {
			default: null;
		};

	public static function field(type:CompilerType, name:String):Null<{type:CompilerType, get:String, set:Null<String>}>
		return switch type {
			case CompilerType.TString:
				name == "bytes" ? {
					type: CompilerType.THlBytes,
					get: "__string_bytes",
					set: null
				} : null;
			case CompilerType.TBytes: name == "length" ? {
				type: CompilerType.TInt, get: "__bytes_length", set: null
			} : null;
			// Haxe source in the stdlib (haxe/Int64.hx), the same on every target.
			case CompilerType.TInt64: name == "low" ? {
				type: CompilerType.TInt, get: StdlibNames.INT64_LOW, set: null
			} : name == "high" ? {
				type: CompilerType.TInt, get: StdlibNames.INT64_HIGH, set: null
			} : null;
			case CompilerType.TAbstract(_, _, underlying): field(underlying, name);
			default: null;
		};

	public static function method(type:CompilerType, name:String):Null<PlatformMethod>
		return switch type {
			case CompilerType.TBytes: bytesMethods.get(name);
			case CompilerType.THlBytes:
				name == "ucs2Length" ? {
					arguments: [CompilerType.TInt], result: CompilerType.TInt, nativeName: "__hl_bytes_ucs2_length"
				} : null;
			case CompilerType.TAbstract(_, _, underlying): method(underlying, name);
			default: null;
		};

	/** The methods of `std.bytes.Bytes` the platform implements, by name. */
	static final bytesMethods:Map<String, PlatformMethod> = [
		"getData" => platformMethod([], THlBytes, "__bytes_get_data"),
		// Haxe source in the stdlib (std/bytes/BytesBounds.hx): the check, then the runtime's read.
		"get" => platformMethod([TInt], TInt, StdlibNames.BYTES_GET),
		"getInt32" => platformMethod([TInt], TInt, StdlibNames.BYTES_GET_INT32),
		"getFloat" => platformMethod([TInt], TFloat, StdlibNames.BYTES_GET_FLOAT),
		"getDouble" => platformMethod([TInt], TFloat, StdlibNames.BYTES_GET_DOUBLE),
		"set" => platformMethod([TInt, TInt], TVoid, "__bytes_try_set"),
		"setInt32" => platformMethod([TInt, TInt], TVoid, StdlibNames.BYTES_SET_INT32),
		"setFloat" => platformMethod([TInt, TFloat], TVoid, StdlibNames.BYTES_SET_FLOAT),
		"setDouble" => platformMethod([TInt, TFloat], TVoid, StdlibNames.BYTES_SET_DOUBLE),
		"blit" => platformMethod([TInt, TBytes, TInt, TInt], TVoid, "__bytes_try_blit"),
		"compare" => platformMethod([TBytes], TInt, StdlibNames.BYTES_COMPARE),
		"toString" => platformMethod([], TString, "__bytes_to_string"),
		// Haxe source in the stdlib (std/bytes/BytesBounds.hx), the same on every target.
		"sub" => platformMethod([TInt, TInt], TBytes, StdlibNames.BYTES_SUB),
		"getString" => platformMethod([TInt, TInt], TString, StdlibNames.BYTES_GET_STRING),
		// Haxe source in the stdlib (std/bytes/BytesAccess.hx), the same on every target.
		"fill" => platformMethod([TInt, TInt, TInt], TVoid, StdlibNames.BYTES_FILL),
		"getUInt16" => platformMethod([TInt], TInt, StdlibNames.BYTES_GET_UINT16),
		"setUInt16" => platformMethod([TInt, TInt], TVoid, StdlibNames.BYTES_SET_UINT16),
		"getInt64" => platformMethod([TInt], TInt64, StdlibNames.BYTES_GET_INT64),
		"setInt64" => platformMethod([TInt, TInt64], TVoid, StdlibNames.BYTES_SET_INT64),
		"view" => platformMethod([TInt, TInt],
			TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.BYTES_VIEW_TYPE), []),
			StdlibNames.BYTES_VIEW),
		// Haxe source in the stdlib (std/bytes/BytesHex.hx), the same on every target.
		"toHex" => platformMethod([], TString, StdlibNames.BYTES_TO_HEX)
	];

	/**
	 * Whether a platform method's native returns whether its range was inside the bytes, where the method throws
	 * (`BYTES_OUTSIDE_BOUNDS`) when it was not: the call is typed as the method's result, after that check.
	 */
	public static function signalsOutsideBounds(nativeName:String):Bool
		return switch nativeName {
			case "__bytes_try_set", "__bytes_try_blit": true;
			default: false;
		};

	static function platformMethod(arguments:Array<CompilerType>, result:CompilerType, nativeName:String):PlatformMethod
		return {arguments: arguments, result: result, nativeName: nativeName};
}

/** A method of a platform type: its signature, and the native or stdlib function a call of it calls. */
typedef PlatformMethod = {
	arguments:Array<CompilerType>,
	result:CompilerType,
	nativeName:String
}
