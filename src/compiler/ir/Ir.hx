package compiler.ir;

import compiler.core.Symbol.SymbolId;
import runtime.DynamicAccess;

/** Backend-oriented value types carried by the SSA intermediate representation. */
enum IrType {
	Void;
	I32;
	I64;
	Bool;
	F32;
	F64;
	Bytes;

	/**
	 * Integers kept at a width other than their compute type's, or read unsigned: storage types, only an array's element
	 * (ADR 0024 decision 7), and so an iterator's over it. A value read from one is held in its compute type, `I64` for `U64` and `I32` for the others,
	 * sign- or zero-extended as the type says; a value stored into one is already in its range.
	 */
	I8;
	U8;
	I16;
	U16;
	U32;
	U64;

	/** Unmanaged address carried in one target pointer register. */
	RawPtr;

	/** GC-managed byte storage used by haxe.io.Bytes and projected HXI structs. */
	ManagedBytes;

	Dyn;

	/**
	 * A `@:generic` class's shared reference (`runtime.SharedReference`, `GenericSpecializationPolicy.SHARED_REFERENCE`), held as a
	 * `Dyn` is (`dyn` on HashLink and HashLink/C, `anyref` on Wasm GC, a pointer on wasm32): a class or interface instance, a
	 * String or an array as a shared class's argument, and any value a built-in `Map` does not store as itself
	 * (`RuntimeType.mapStoredValue`), a box among them. Unlike an array of `Dyn`, an array of it is never a view of an array of
	 * numbers or values: a shared class's array of it is its caller's array of references, a map's its own. It is therefore no view
	 * of other storage (`IrTypeTools.mayViewOtherStorage`), and where a target's reference storage is uniform its elements are
	 * read and written in place (`TargetProfile.uniformReferenceStorage`). A value converts to it with `ToDyn` and from it with
	 * `SafeCast`, as with `Dyn`.
	 */
	SharedRef;

	/**
	 * A boxed primitive that may be null (`Null<Int>`, `Null<Float>`, `Null<Bool>`, `Null<Int64>`). It has the
	 * representation of `Dyn` and converts to and from it freely, but records which primitive it holds: HashLink gives it
	 * a `HNull` register type, so the JIT can read the value without a runtime cast. `IrTypeTools.erase` turns it back
	 * into `Dyn` for the backends that have no use for the distinction.
	 */
	Nullable(element:IrType);

	TypeRef;
	Array(element:IrType);
	Enum(symbol:SymbolId);

	/** Payload-free enum storage: constructor index + 1 in I32; zero is the null value. */
	EnumTag(symbol:SymbolId);

	Obj(symbol:SymbolId);
	Abstract(symbol:SymbolId);
	Virtual(symbol:SymbolId);

	/**
	 * A structure value (docs/design/STRUCTURE_VALUES.md): the object it was made from or converted from, held as any object is
	 * (`dyn` on HashLink, the object root reference on Wasm GC, a pointer on wasm32), so every structure slot has one physical type.
	 * `symbol` is the structure's exact shape, the `$anon:` record class a literal of it makes. A field access reads the object as
	 * that record (IrStructureAccess).
	 */
	Structure(symbol:SymbolId);

	Iterator(element:IrType);
	Function(arguments:Array<IrType>, result:IrType);
}

/** Immutable SSA definition with a function-local numeric identity. */
class IrValue {
	public final id:Int;

	/** The source local or parameter behind the value, or `""` for a temporary; text and diagnostics show `%id` instead. */
	public final name:String;

	public final type:IrType;

	public function new(id, name, type) {
		this.id = id;
		this.name = name;
		this.type = type;
	}
}

/** Value contributed by one predecessor to an SSA phi definition. */
typedef IrPhiInput = {
	final block:Int;
	final value:IrValue;
}

/** Runtime-native function required by an IR program. */
typedef IrNative = {
	final name:String;
	final library:String;
	final symbol:String;
	final arguments:Array<IrType>;
	final result:IrType;

	/** Functions referenced by backend-generated lowering for this native call. */
	@:optional final generatedFunctionDependencies:Null<Array<String>>;
}

/** Ordinary C ABI symbol required by an IR program. */
enum IrCNativeArgumentMode {
	Value;
	BytesInput(lengthArgument:Int);
	BytesInputOutput(lengthArgument:Int);
	BytesOutput(lengthArgument:Int);
	BytesSize;
	Output;
	InputOutput;
	FixedInput(size:Int, alignment:Int, pointerFree:Bool);
	FixedValue(size:Int, alignment:Int, pointerFree:Bool);
	FixedOutput(size:Int, alignment:Int, pointerFree:Bool);
	FixedInputOutput(size:Int, alignment:Int, pointerFree:Bool);
}

typedef IrCNativeFixedLayout = {
	final size:Int;
	final alignment:Int;
	final pointerFree:Bool;
}

typedef IrCNative = {
	final name:String;
	final library:String;
	final symbol:String;
	final signature:String;
	final pointerOwnership:String;
	final pointerRelease:Null<String>;
	final pointerLength:Null<String>;
	final pointerNullable:Bool;
	@:optional final pointerSize:Null<Int>;
	@:optional final fixedResult:Null<IrCNativeFixedLayout>;
	final arguments:Array<IrType>;
	final argumentModes:Array<IrCNativeArgumentMode>;
	final result:IrType;

	/**
	 * Whether a direct call runs in the GC's blocking mode, as every C function's does unless it is declared `@nonBlocking`:
	 * one that returns promptly without waiting on another thread. Any other may wait on a thread that needs a collection.
	 */
	final blocking:Bool;
}

/** C-compatible placement metadata for one field in an inferred Flat record. */
typedef IrObjectFieldNativeLayout = {
	final offset:Int;
	final size:Int;
	final alignment:Int;
	final signed:Bool;
	final inlineRecord:Bool;
}

/** C-compatible payload layout for a Flat record on the active ABI. */
typedef IrObjectNativeLayout = {
	final target:String;
	final size:Int;
	final alignment:Int;
}

/** Width and signedness of a stored scalar, as a field's declaration states it (`IrFieldStorage`). */
typedef IrScalarStorage = {
	final size:Int;
	final signed:Bool;
}

/** Runtime-visible field in an IR object layout. */
typedef IrObjectField = {
	final name:String;
	final type:IrType;
	@:optional final nativeLayout:Null<IrObjectFieldNativeLayout>;
	@:optional final nonNull:Bool;
}

/** Method name and implementing function attached to an IR object; the function by symbol, as a call names it. */
typedef IrObjectMethod = {
	final name:String;
	final functionName:IrSymbol;
}

/** Object layout and dispatch metadata required by backend lowering. */
typedef IrObject = {
	final name:String;
	final isValue:Bool;
	@:optional final nativeLayout:Null<IrObjectNativeLayout>;
	final base:Null<String>;
	final interfaces:Array<String>;
	final fields:Array<IrObjectField>;
	final methods:Array<IrObjectMethod>;

	/** Value class this generated reference box wraps (`IrValueInterfaceBoxes`), or null for ordinary objects. */
	@:optional final boxedValue:Null<String>;

	/** Enum this generated value record stores inline (`IrInlineEnumLayout`), or null for ordinary objects. */
	@:optional final inlineEnum:Null<String>;

	/**
	 * Optional value class whose scalar components this generated value carries, one field per slot (`IrOptionalScalarFlow`'s
	 * components wrapper), or null for ordinary objects.
	 */
	@:optional final optionalComponents:Null<String>;

	/**
	 * Scalar whose split nullable result this generated value returns as its flag and payload (`IrNullableScalarFlow`'s result
	 * pair), or null for ordinary objects.
	 */
	@:optional final nullableResult:Null<IrType>;

	/**
	 * The optional fields of a structure's record, by name, or null for any other object. Reflection and printing treat one that
	 * holds null as absent, as Haxe treats an optional field that was never written.
	 */
	@:optional final optionalFields:Null<Array<String>>;
}

/** Copies of an IR object that change one part and carry every other field over, including ones added later. */
class IrObjectTools {
	public static function withMethods(object:IrObject, methods:Array<IrObjectMethod>):IrObject
		return {
			name: object.name,
			isValue: object.isValue,
			nativeLayout: object.nativeLayout,
			base: object.base,
			interfaces: object.interfaces,
			fields: object.fields,
			methods: methods,
			boxedValue: object.boxedValue,
			inlineEnum: object.inlineEnum,
			optionalComponents: object.optionalComponents,
			nullableResult: object.nullableResult,
			optionalFields: object.optionalFields
		};

	public static function withFields(object:IrObject, fields:Array<IrObjectField>):IrObject
		return {
			name: object.name,
			isValue: object.isValue,
			nativeLayout: object.nativeLayout,
			base: object.base,
			interfaces: object.interfaces,
			fields: fields,
			methods: object.methods,
			boxedValue: object.boxedValue,
			inlineEnum: object.inlineEnum,
			optionalComponents: object.optionalComponents,
			nullableResult: object.nullableResult,
			optionalFields: object.optionalFields
		};

	/** Whether two objects declare the same generated role (`boxedValue`, `inlineEnum`, `optionalComponents`, `nullableResult`). */
	public static function sameRole(left:IrObject, right:IrObject):Bool {
		if (left.boxedValue != right.boxedValue || left.inlineEnum != right.inlineEnum
			|| left.optionalComponents != right.optionalComponents)
			return false;
		var leftResult = left.nullableResult, rightResult = right.nullableResult;
		if (leftResult == null || rightResult == null)
			return leftResult == null && rightResult == null;
		return compiler.ir.IrTypeIdentity.same(leftResult, rightResult);
	}

	/**
	 * Whether two objects declare the same name, kind, native layout, base, interfaces, fields (names, types and layouts)
	 * and methods (names and the functions they name): what the whole-program walks and steps read of an object (`IrWalkTables`).
	 */
	public static function sameShape(left:IrObject, right:IrObject):Bool {
		if (left == right)
			return true;
		if (left.fields.length != right.fields.length || !sameOptionalFields(left.optionalFields, right.optionalFields)
			|| !sameShapeBesideFields(left, right))
			return false;
		for (index in 0...left.fields.length) {
			var a = left.fields[index], b = right.fields[index];
			if (a.name != b.name || !compiler.ir.IrTypeIdentity.same(a.type, b.type)
				|| !sameFieldLayout(a.nativeLayout, b.nativeLayout))
				return false;
		}
		return true;
	}

	/** `sameShape` but for the classes' fields: their names, kind, base, role, interfaces, layout as a whole and methods. */
	public static function sameShapeBesideFields(left:IrObject, right:IrObject):Bool {
		var gained = left.methods.length == right.methods.length ? gainedMethods(left, right) : null;
		return gained != null && gained.length == 0;
	}

	/** `sameShape` but for the classes' method tables: name, kind, base, role, interfaces, native layout, optional fields and fields. */
	public static function sameShapeBesideMethods(left:IrObject, right:IrObject):Bool {
		if (left == right)
			return true;
		if (left.name != right.name || left.isValue != right.isValue || left.base != right.base
			|| !sameRole(left, right) || !sameNames(left.interfaces, right.interfaces)
			|| !sameNativeLayout(left.nativeLayout, right.nativeLayout)
			|| left.fields.length != right.fields.length
			|| !sameOptionalFields(left.optionalFields, right.optionalFields))
			return false;
		for (index in 0...left.fields.length) {
			var a = left.fields[index], b = right.fields[index];
			if (a.name != b.name || !compiler.ir.IrTypeIdentity.same(a.type, b.type)
				|| !sameFieldLayout(a.nativeLayout, b.nativeLayout))
				return false;
		}
		return true;
	}

	/**
	 * When `now` has the same shape as `held` except for its `methods` list, appends methods added in `now` to `added` and
	 * methods removed from `held` to `removed`, returning true. Returns false if anything beside `methods` differs or if a
	 * surviving method changed its implementing function name.
	 */
	public static function methodChanges(held:IrObject, now:IrObject,
			added:Array<{object:IrObject, method:IrObjectMethod}>,
			removed:Array<{object:IrObject, method:IrObjectMethod}>):Bool {
		if (!sameShapeBesideMethods(held, now))
			return false;
		var heldByName:Map<String, IrObjectMethod> = [for (m in held.methods) m.name => m];
		var seen:Map<String, Bool> = [];
		for (m in now.methods) {
			var prev = heldByName.get(m.name);
			if (prev == null)
				added.push({object: now, method: m});
			else if (prev.functionName.name != m.functionName.name)
				return false;
			else
				seen.set(m.name, true);
		}
		for (m in held.methods)
			if (!seen.exists(m.name))
				removed.push({object: held, method: m});
		return true;
	}

	/**
	 * The methods `now` has and `held` does not, when `now` is `held` but for its fields and those: the methods of `held` are all
	 * there, in the same order and naming the same functions. Null when anything else differs.
	 */
	public static function gainedMethods(held:IrObject, now:IrObject):Null<Array<IrObjectMethod>> {
		if (held.name != now.name || held.isValue != now.isValue || held.base != now.base || !sameRole(held, now)
			|| !sameNames(held.interfaces, now.interfaces) || !sameNativeLayout(held.nativeLayout, now.nativeLayout))
			return null;
		var gained:Array<IrObjectMethod> = [], at = 0;
		for (method in now.methods) {
			var known = at < held.methods.length ? held.methods[at] : null;
			if (known != null && known.name == method.name && known.functionName.name == method.functionName.name)
				at++;
			else
				gained.push(method);
		}
		return at == held.methods.length ? gained : null;
	}

	static function sameNativeLayout(left:Null<IrObjectNativeLayout>, right:Null<IrObjectNativeLayout>):Bool
		return left == null || right == null ? left == right : left.target == right.target && left.size == right.size
			&& left.alignment == right.alignment;

	static function sameFieldLayout(left:Null<IrObjectFieldNativeLayout>, right:Null<IrObjectFieldNativeLayout>):Bool
		return left == null || right == null ? left == right : left.offset == right.offset && left.size == right.size
			&& left.alignment == right.alignment && left.signed == right.signed
			&& left.inlineRecord == right.inlineRecord;

	/**
	 * Whether two objects are the same to a reader that takes a class's fields one by one, by name (`sameShapeBesideFields`,
	 * and which fields are optional).
	 */
	public static function sameBesideFields(left:IrObject, right:IrObject):Bool
		return sameShapeBesideFields(left, right) && sameOptionalFields(left.optionalFields, right.optionalFields);

	/** The field `name` that `object` declares itself, or null. */
	public static function declaredField(object:Null<IrObject>, name:String):Null<IrObjectField> {
		if (object != null)
			for (field in object.fields)
				if (field.name == name)
					return field;
		return null;
	}

	/** Whether two objects name the same optional fields (`IrObject.optionalFields`), none and an empty list alike. */
	public static function sameOptionalFields(left:Null<Array<String>>, right:Null<Array<String>>):Bool
		return sameNames(left ?? [], right ?? []);

	/** Whether two lists of names are equal. */
	public static function sameNames(left:std.collections.ReadonlyArray<String>,
			right:std.collections.ReadonlyArray<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}

/** Callable contract required by an IR interface. */
typedef IrInterfaceMethod = {
	final name:String;
	final arguments:Array<IrType>;
	final result:IrType;
}

/** Interface inheritance and method contracts required by backend lowering. */
typedef IrInterface = {
	final name:String;
	final bases:Array<String>;
	final methods:Array<IrInterfaceMethod>;
}

/** Ordered payload types of one IR enum constructor. */
typedef IrEnumCase = {
	final name:String;
	final params:Array<IrType>;
}

/** Enum layout required by backend lowering. */
typedef IrEnum = {
	final name:String;
	final cases:Array<IrEnumCase>;
	final ?isRecursive:Bool;

	/** Private value record used by typed storage; the public enum descriptor remains nominal. */
	final ?inlineStorage:String;

	/** Base enum declaration name when this enum is a concrete generic specialization; null for base declarations. */
	final ?declaration:String;
}

/** Module-level storage slot required by an IR program. */
typedef IrStaticField = {
	final name:String;
	final type:IrType;

	/** True when declared non-nullable with an initializer in a `@:nullSafety(Strict)` class (ADR 0041). */
	final ?nonNull:Bool;
}

/**
 * The value a call that leaves out an optional parameter passes for it, when it is a literal (`IrProgram.parameterDefaults`).
 * Callers fill in defaults, so the function itself never sees whether an argument was given.
 */
enum IrDefault {
	NullDefault;
	IntDefault(value:Int);
	FloatDefault(value:Float);
	BoolDefault(value:Bool);
}

/** Complete register-independent program assembled into a HashLink module. */
class IrProgram {
	public var natives:Array<IrNative> = [];
	public var cNatives:Array<IrCNative> = [];

	/**
	 * After the inliner stage each function is its frozen body (`IrFunction.ofBody`): the HashLink backend reads the bodies, and a
	 * function's blocks are decoded from its body only when something reads them, once.
	 */
	public var functions:Array<IrFunction> = [];
	public var objects:Array<IrObject> = [];
	public var interfaces:Array<IrInterface> = [];
	public var enums:Array<IrEnum> = [];
	public var staticFields:Array<IrStaticField> = [];
	public var entryPoint:String;

	/**
	 * The code fingerprint (`IrBodyCodec.codeFingerprint`) of every positionally named function (`PositionalName`), when
	 * the build records them.
	 */
	public var positionalFingerprints:Map<String, String> = [];

	/**
	 * For a live build: the literal defaults of a function's optional parameters, by parameter name, or null for none. A function
	 * whose signature changes leaves an adapter in its old slot for the closures that hold it (`HlModuleAssembler`), and the
	 * adapter passes these for the parameters the old calls lack; only those functions are asked.
	 */
	public var parameterDefaults:(String) -> Null<Map<String, IrDefault>> = noParameterDefaults;

	/**
	 * Where each positionally named function's code starts in its source (`PositionalName.place`), and the text of each file
	 * named there, by path: an edit's text diff then tells which edited lambda is which (`LambdaAlignment`).
	 */
	public var positionalPlaces:Map<String, String> = [];

	public var positionalSources:Map<String, String> = [];

	/**
	 * The dense class id of every class that has one (`ClassId`), assigned by `IrClassIds`: a class keeps its id for a whole live session, a new class
	 * takes the next one, and the id of a removed class is never reused, so it stays listed. The session's assignment: read it, never
	 * write it.
	 */
	public var classIds:IrClassIdState = {ids: [], next: 0, ofProgram: false, parents: null, subtrees: null};

	/** The functions the early prune (`IrEntryPrune`) removed, for its check mode: no later pass may call one. Empty without the prune. */
	public var prunedFunctions:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>();

	/**
	 * The functions the early prune gave a declaration stub in place of their body: methods nothing can receive, and in a live
	 * layout every method nothing reaches (`IrEntryPrune.run`). Empty without the prune.
	 */
	public var stubbedFunctions:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>();

	/**
	 * The statics the program does not initialize, though they have an initializer: nothing reached reads them, and the early prune
	 * removed their stores (`IrEntryPrune.run`). Empty without the prune.
	 */
	public var uninitializedGlobals:Map<String, Bool> = [];

	/**
	 * Lookups the passes share over this program (`IrProgramIndex.of`, and `IrMethodResolution.of` on it), each made again when the
	 * declaration arrays it was made from change. They are the program's own, so they go with it; a program made from another's
	 * facts (`keepFacts`, `copy`) starts with an index of its own that takes what holds of the other's (`IrProgramIndex.adopt`).
	 */
	public var index:Null<compiler.ir.IrProgramIndex> = null;

	/** The fields of the final program never null once constructed (`IrNonNullFields.of`). */
	public var nonNullFields:Null<compiler.ir.analysis.IrNonNullFields> = null;

	/** The HaxeonHost C function each runtime native calls on Wasm, by native name (`WasmModuleSupport.hostCNative`). */
	public var hostCNatives:Null<Map<String, IrCNative>> = null;

	/**
	 * Names of the natives that reached code calls, from the walk from the entry (`IrEntryPrune`) of every build but a live HashLink one; null in
	 * that one, where every declared native counts. A decision about what the program does at run time (does it reflect?) reads this, not the declared natives of every loaded module.
	 */
	public var reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;

	/**
	 * The classes and structs reached code creates, from the dispatch walk of a build that walks from its entry (`IrTypeAwareWalk`),
	 * whether or not it prunes; null otherwise, where every declared one counts. A helper made for instances of a type (an
	 * interface box, a cast candidate) reads this: an uncreated struct has no instances, and its methods may be pruned or never
	 * typed (demand typing).
	 *
	 * It is taken before later stages generate code and is not updated after. That is sound because it only ever decides
	 * about a struct that implements an interface, and those are all declared in source, so the walk saw each one: the value
	 * objects later stages make (inline enum layouts, scalar replacements, optional scalars) implement none.
	 */
	public var createdClasses:Null<Map<String, Bool>> = null;

	/**
	 * The program's own entry function, the one `__entry` calls after the runtime error handler and `__init`
	 * (`IrRuntimeSurface.synthesizeEntry`): what a host that runs the initializers itself starts. Null in a program made without
	 * `__entry`.
	 */
	public var mainFunction:Null<String> = null;

	/** The generated helpers of this program, by what each serves (`IrProviders`); an index over `functions`, built when asked. */
	public function providers():Map<String, String>
		return IrProviders.rows(functions);

	public function new(entryPoint:String)
		this.entryPoint = entryPoint;

	static function noParameterDefaults(name:String):Null<Map<String, IrDefault>>
		return null;

	/**
	 * Takes `from`'s whole-program facts, everything but its tables, and what of its index holds for this program's tables: a pass
	 * that rebuilds a program from another's tables calls this, so a fact added here reaches every later stage and backend.
	 */
	public function keepFacts(from:IrProgram):IrProgram {
		positionalFingerprints = from.positionalFingerprints;
		parameterDefaults = from.parameterDefaults;
		positionalPlaces = from.positionalPlaces;
		positionalSources = from.positionalSources;
		prunedFunctions = from.prunedFunctions;
		stubbedFunctions = from.stubbedFunctions;
		uninitializedGlobals = from.uninitializedGlobals;
		reachedNatives = from.reachedNatives;
		createdClasses = from.createdClasses;
		classIds = from.classIds;
		mainFunction = from.mainFunction;
		var known = from.index;
		if (known != null)
			IrProgramIndex.of(this).adopt(known);
		return this;
	}

	/**
	 * Freezes every function's body as it is, for a program more than one stage reads: a stage that rewrites a function then
	 * edits a copy (`IrBody.forEditing`), and the others keep reading what was given. Nothing is compacted, so it costs nothing.
	 */
	public function freezeBodies():Void
		for (fn in functions)
			fn.encodedBody().freeze(false, null, true);

	/** A program with its own function and native lists, sharing everything else with this one. */
	public function copy():IrProgram {
		var result = new IrProgram(entryPoint);
		result.natives = natives.copy();
		result.cNatives = cNatives;
		result.functions = functions.copy();
		result.objects = objects;
		result.interfaces = interfaces;
		result.enums = enums;
		result.staticFields = staticFields;
		result.keepFacts(this);
		return result;
	}
}

/** The persistent class ids (`IrClassIds`): every id handed out in the session (also those of removed classes) and the next free one. */
typedef IrClassIdState = {
	final ids:Map<String, Int>;
	final next:Int;

	/**
	 * Whether the ids are a function of the program, as a build that keeps no running objects gives them (in preorder of the class
	 * tree, `IrClassIds.numberClasses`), rather than as a live session's history left them.
	 */
	final ofProgram:Bool;

	/** With `ofProgram`, each class's base by name ("" for none), which tells whether a later build has the same tree; else null. */
	final parents:Null<Map<String, String>>;

	/**
	 * With `ofProgram` and when numbered from the tree (not decoded), the ids of each class and the classes under it, by name: one
	 * range in a preorder numbering, also for a class that takes no id of its own; else null.
	 */
	final subtrees:Null<Map<String, IrClassRange>>;
}

/** The class ids from `first` to before `end`. */
typedef IrClassRange = {
	final first:Int;
	final end:Int;
}
