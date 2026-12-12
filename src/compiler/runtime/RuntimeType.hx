package compiler.runtime;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;

/**
 * Names shared by the compiler-owned runtime ABI.
 *
 * Keeping these specializations in one place prevents the typer, IR builder,
 * and native registration table from silently drifting apart as collections
 * grow. Every new specialization has to be added here, typed, lowered, and
 * covered by an end-to-end runtime test.
 */
class RuntimeType {
	/** An intrinsic `Std`'s body calls (`Std.int` of a Float), registered with the compiler's other intrinsics or not at all. */
	static inline final STD_INTRINSIC = "__std_int_f64";

	/**
	 * The modules every program that has them includes from the start, because typing can make a body call them although no
	 * source names them, and whether it does is only known once bodies are typed: Dynamic values reach every program (the
	 * stdlib's own signatures take them), and so do Floats, and every class named as a value or a receiver is a `Class<T>`. With these and `companionModules`, the graph has every module typing
	 * calls before anything is typed (`RuntimeDependencyTracker` records the calls; the frontend checks them). A module is only
	 * one where what it calls exists: `runtime.ValueText`, `runtime.DynamicOps` and `runtime.DynamicAccess` need the compiler's intrinsics,
	 * which `hasNative` tells.
	 */
	public static function programModules(wasm:Bool, hasNative:String->Bool):Array<String> {
		var intrinsics = hasNative(STD_INTRINSIC);
		var modules = [
			for (module in [
				StdlibNames.HASH_MAP,
				StdlibNames.DYNAMIC_OPS,
				StdlibNames.DYNAMIC_ACCESS,
				StdlibNames.VALUE_TEXT,
				StdlibNames.FLOAT_BITS,
				StdlibNames.INT64,
				StdlibNames.CLASS,
				StdlibNames.ENUM,
				StdlibNames.TYPE_VALUE,
				StdlibNames.TYPE_DESCRIPTOR
			])
				if (intrinsics || (module != StdlibNames.DYNAMIC_OPS && module != StdlibNames.DYNAMIC_ACCESS
				&& module != StdlibNames.VALUE_TEXT)) module
		];
		// Only targets without native dynamic objects allocate the stdlib's class for a Dynamic object literal.
		if (wasm)
			modules.push(StdlibNames.DYNAMIC_OBJECT);
		return modules;
	}

	/**
	 * The modules that come with `module` in the graph, because typing a use of what it declares makes a call into them that no
	 * source names. For built-in types without source modules, the dependency scan adds companions where source syntax can
	 * select them. Typing records the actual selections.
	 */
	public static function companionModules(module:String):Array<String>
		return switch module {
			case StdlibNames.OBSERVABLE: [StdlibNames.OBSERVABLE_SOURCE, StdlibNames.REACTIVE_RUNTIME];
			// `Std.isOfType(value, type)` with `type` held in a variable tests through it.
			case StdlibNames.STD: [StdlibNames.TYPE_TEST];
			case "KeyValueIterable": [StdlibNames.ARRAY_METHODS, StdlibNames.MAP_METHODS];
			case "Map": [StdlibNames.OBJECT_MAP];
			default: PlatformAbi.implementationModules(module);
		};

	/** The implicit ObjectMap implementation uses Std, which requires the compiler intrinsics. */
	public static function hasCompanion(module:String, hasNative:String->Bool):Bool
		return module != StdlibNames.OBJECT_MAP || hasNative(STD_INTRINSIC);

	/**
	 * Whether the graph adds `module` before typing when typing can call it: a program module, a companion, `haxe.StringCodes`, which
	 * the dependency scan adds where a source names `String.fromCharCode`, or `haxe.EnumTools`, which it adds where a source calls
	 * a name of an enum value's extensions. Typing may call no other module the source does not name.
	 */
	public static function isTypedDependency(module:String):Bool {
		if (module == StdlibNames.STRING_CODES || module == StdlibNames.ENUM_TOOLS
			|| programModules(true, _ -> true).indexOf(module) >= 0)
			return true;
		// A built-in type's methods written in Haxe: the scanner loads the module when a source calls one of them.
		for (entry in BuiltinMethods.MODULES)
			if (entry.module == module)
				return true;
		for (owner in [StdlibNames.OBSERVABLE, StdlibNames.BYTES, StdlibNames.STD, "KeyValueIterable", "Map"])
			if (companionModules(owner).indexOf(module) >= 0)
				return true;
		return false;
	}

	/** Nullary enum keys use their existing integer representation in the generic map. */
	public static function specializedMapKey(key:CompilerType):CompilerType
		return switch key {
			case TAbstract(_, _, representation): specializedMapKey(representation);
			case TInstance(NominalKind.Enum, _, _): TInt;
			default: key;
		};

	/**
	 * Whether a map hashes `key` without a `Hashable` conformance of the key's own: a `String`, an `Int`, or a nullary enum's
	 * index (`specializedMapKey`).
	 */
	public static function isBuiltinMapKey(key:CompilerType):Bool
		return switch key {
			case TAbstract(_, _, representation): isBuiltinMapKey(representation);
			case TString, TInt, TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	/**
	 * The value type a `HashMap`-owned map of `value` entries stores them as: a scalar or a value class (`isValueClass`) as
	 * itself, any other value as `runtime.SharedReference`. Every map of references is then one map of its key, as the
	 * runtime's maps of references were: a shared generic body's `Map<String, T>` (`Map<String, Dynamic>`) is the map its
	 * callers read as a `Map<String, Info>`, and an entry read is cast to the value type where it is read. A `Dynamic` or a
	 * nullable scalar is stored there boxed: the map's arrays are its own, never a view of another array's storage, so a box
	 * is a reference like any other there.
	 */
	public static function mapStoredValue(value:CompilerType, isValueClass:CompilerType->Bool):CompilerType
		return switch value {
			case TAbstract(_, _, representation): mapStoredValue(representation, isValueClass);
			case TMonomorph(cell) if (cell.bound != null): mapStoredValue(cell.bound, isValueClass);
			case TInt, TInt64, TFloat, TBool, TNativeScalar(_): value;
			case TNullable(element) if (isValueClass(TypeRelations.abstractRepresentation(element))): value;
			default: isValueClass(value) ? value : GenericSpecializationPolicy.SHARED_REFERENCE;
		};

	public static function arrayName(element:CompilerType):Null<String>
		return switch element {
			case TAbstract(_, _, representation): arrayName(representation);
			case TInt: "i32";
			case TInt64: "i64";
			case TFloat: "f64";
			// A sized scalar's array is a kind of its width (ADR 0024 decision 7).
			case TNativeScalar(tag = "f32" | "i8" | "u8" | "i16" | "u16" | "u32" | "u64"): tag;
			case TBool: "bool";
			case TString: "bytes";
			// IrGenerator lowers a nullable reference to the reference itself, so Array<Null<String>> holds strings.
			case TNullable(TString): "bytes";
			case TNullable(_): "ref";
			default: isRuntimeReference(element) ? "ref" : null;
		};

	public static function arrayNative(element:CompilerType, operation:String):String {
		var name = requireArrayName(element);
		return '__array_${operation}_$name';
	}

	public static function requireArrayName(element:CompilerType):String {
		var name = arrayName(element);
		if (name == null)
			throw new InternalError('Unsupported compiler array ABI for $element');
		return name;
	}

	public static function mapName(key:CompilerType, value:CompilerType):Null<String>
		return switch key {
			case TAbstract(_, _, representation): mapName(representation, value);
			case TString: mapValueName("map_string_", value);
			case TInt: mapValueName("map_int_", value);
			case TInstance(NominalKind.Enum, _, _): mapValueName("map_int_", value);
			default: null;
		};

	static function mapValueName(prefix:String, value:CompilerType):Null<String>
		return switch value {
			case TAbstract(_, _, representation): mapValueName(prefix, representation);
			case TNullable(element): nullableMapValueName(prefix, element);
			case TInt: prefix + "i32";
			case TInt64: prefix + "i64";
			case TBool: prefix + "bool";
			case TFloat: prefix + "f64";
			case TString: prefix + "bytes";
			default: isRuntimeReference(value) ? prefix + "ref" : null;
		};

	static function nullableMapValueName(prefix:String, element:CompilerType):Null<String>
		return switch element {
			case TAbstract(_, _, representation): nullableMapValueName(prefix, representation);
			case TString: prefix + "bytes";
			case TInt, TInt64, TBool, TFloat: prefix + "ref";
			default: isRuntimeReference(element) ? prefix + "ref" : null;
		};

	public static function mapKeyType(name:String):Null<CompilerType>
		return StringTools.startsWith(name, "map_int_") ? CompilerType.TInt : CompilerType.TString;

	/**
	 * The walk record of a loop over a map (ADR 0029), an opaque runtime value every map keeps the same way: the IR type
	 * `Abstract(MAP_WALK)`, `std.collections.MapWalkRecord` to the standard library's own maps.
	 */
	public static inline final MAP_WALK = "map_walk";

	/**
	 * The runtime's walk record operations, `__walk_<operation>`: `new`; `moved(record, dropped)`, which records that a
	 * map dropped `dropped` positions and gives the successor; `drop(record, index, position)`, which fills them in;
	 * `cleared(record)`, which records that every position was dropped and gives the successor; `translate(record,
	 * position)`, where a position before the recorded move is after it; and `successor(record)`.
	 */
	public static inline final WALK_PREFIX = "__walk_";

	public static inline final WALK_TRANSLATE = "__walk_translate";
	public static inline final WALK_SUCCESSOR = "__walk_successor";

	/** The walk record operation `symbol` names, or null. */
	public static function walkOperation(symbol:String):Null<String>
		return StringTools.startsWith(symbol, WALK_PREFIX) ? symbol.substr(WALK_PREFIX.length) : null;

	public static function mapNative(key:CompilerType, value:CompilerType, operation:String):String {
		var name = requireMapName(key, value);
		return '__${name}_$operation';
	}

	public static function requireMapName(key:CompilerType, value:CompilerType):String {
		var name = mapName(key, value);
		if (name == null)
			throw new InternalError('Unsupported compiler map ABI for ${key} -> ${value}');
		return name;
	}

	public static function mapValueType(name:String):Null<CompilerType>
		return switch name {
			case "map_string_i32": CompilerType.TInt;
			case "map_string_i64": CompilerType.TInt64;
			case "map_string_bool": CompilerType.TBool;
			case "map_string_f64": CompilerType.TFloat;
			case "map_string_bytes": CompilerType.TString;
			case "map_int_i32": CompilerType.TInt;
			case "map_int_i64": CompilerType.TInt64;
			case "map_int_bool": CompilerType.TBool;
			case "map_int_f64": CompilerType.TFloat;
			case "map_int_bytes": CompilerType.TString;
			default: null;
		};

	/**
	 * True for a map of Int, Int64, Bool or Float values, which the runtime keeps unboxed. Such a map has no `get`
	 * native for compiled code: a lookup is `index` (the entry holding the key, or -1), then `value` of that entry.
	 */
	public static function hasScalarValues(name:String):Bool
		return switch mapValueType(name) {
			case TInt, TInt64, TBool, TFloat: true;
			default: false;
		};

	static function isRuntimeReference(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isRuntimeReference(representation);
			case TBytes, THlBytes, TDynamic, TNativeAbstract(_), TAnonymous(_, _), TArray(_), TIterator(_), TMap(_, _),
				TFunction(_, _, _), TKeyPath(_, _, _): true;
			case TInstance(kind, _, _): kind != NominalKind.NativeValue;
			case TNullable(element): isRuntimeReference(element);
			// A type parameter left unsubstituted is erased to a boxed reference. Only a body typed for its signature in its own
			// type parameters (`DeclarationTypeTable`) sees one, and no code is generated from it.
			case TTypeParameter(_, _): true;
			default: false;
		};
}
