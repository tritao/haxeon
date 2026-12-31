package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import runtime.ValueText;
import std.bytes.Bytes;
import std.text.StringBuilder;

typedef WasmDataSegment = {
	final offset:Int;
	final bytes:std.bytes.Bytes;

	/** Passive segments are not copied into memory; instructions such as `array.new_data` read them. */
	@:optional final passive:Bool;
	/** Diagnostic origin of this segment; not serialized. */
	@:optional final censusCategory:String;
}

typedef WasmImport = {
	final module:String;
	final name:String;
	final type:WasmFunctionType;
}

typedef WasmLocal = {
	final type:WasmValueType;
}

/** Where a body already in binary form names a function, or a type: the module's index, and the position of its encoding. */
typedef WasmEncodedReference = {
	final at:Int;
	final index:Int;
	final type:Bool;
}

class WasmFunction {
	public final type:WasmFunctionType;
	public final locals:Array<WasmLocal>;
	public final body:Array<WasmInstruction>;
	public final name:String;

	/**
	 * A body already in binary form (locals, code and its `end`), as linked from a precompiled module
	 * (WasmRuntimeLinker). Passes that rewrite instructions leave such a function alone.
	 */
	public final encodedBody:Null<std.bytes.Bytes>;

	/** Every function and type `encodedBody` names, in order; null when nobody recorded them. */
	public final encodedReferences:Null<Array<WasmEncodedReference>>;

	/** The index of `type` once `WasmModule.signatureIndex` looked it up, which takes a key of its own, or -1. */
	public var signature = -1;

	public function new(name:String, type:WasmFunctionType, ?locals:Array<WasmLocal>, ?body:Array<WasmInstruction>,
			?encodedBody:std.bytes.Bytes, ?encodedReferences:Array<WasmEncodedReference>) {
		this.name = name;
		this.type = type;
		this.locals = locals == null ? [] : locals;
		this.body = body == null ? [] : body;
		this.encodedBody = encodedBody;
		this.encodedReferences = encodedReferences;
	}
}

typedef WasmGlobal = {
	final type:WasmValueType;
	final mutable:Bool;
	final init:Array<WasmInstruction>;
}

typedef WasmExport = {
	final name:String;
	final functionIndex:Int;
}

typedef WasmCustomSection = {
	final name:String;
	final bytes:std.bytes.Bytes;
}

/** In-memory Wasm module, kept separate from Haxeon lowering and byte encoding. */
class WasmModule {
	/** Runtime type IDs belong to this module, not to the compiler process. */
	public var runtimeTypeIds:Null<WasmTypeIdPlan>;

	/**
	 * The static data address of the classes' stable hashes, an I32 for each class id (`WasmTypeIdPlan.classHashes`), which
	 * `__dynamic_object_type_id` reads for a class's type id; 0 without classes.
	 */
	public var classHashTable = 0;

	/**
	 * The static data address of each class's subtree end, an I32 for each class id, after the hashes: a class with id `c` is under the
	 * class with id `t` when `t <= c < end[t]` (`IrClassIdState.subtrees`). The runtime type test reads it (`WasmModuleSupport.classIdTests`);
	 * -1 unless the ids number the class tree.
	 */
	public var classSubtreeEnds = -1;

	public function runtimeTypeId(type:compiler.ir.Ir.IrType):Int {
		if (runtimeTypeIds == null) throw new InternalError("Wasm module has no runtime type ID plan");
		return runtimeTypeIds.id(type);
	}

	/** Type-section entries. Indices address the flattened subtype sequence across groups. */
	public final types:Array<WasmTypeGroup> = [];

	public final imports:Array<WasmImport> = [];
	public final functions:Array<WasmFunction> = [];
	public final globals:Array<WasmGlobal> = [];
	public final exports:Array<WasmExport> = [];
	public final data:Array<WasmDataSegment> = [];
	public final customSections:Array<WasmCustomSection> = [];
	public var start:Null<Int>;
	public var tableMin:Null<Int>;
	public final tableElements:Array<Int> = [];

	/** `types` flattened by subtype index, and each function signature's first index; `types` is only appended to. */
	final flatTypes:Array<WasmSubtype> = [];

	final functionTypeIndices:Map<String, Int> = [];
	final standaloneFunctionTypeIndices:Map<String, Int> = [];
	var flattenedGroups = 0;

	public var memoryMin:Null<Int>;
	public var importMemory:Bool;
	public var sharedMemory:Bool = false;
	public var memoryMax:Null<Int>;
	public var exceptionTagType:Null<Int>;
	public var exportMemory:Bool;
	public var exportTable:Bool;
	public var customName:Null<String>;

	public function new(?customName:String) {
		this.customName = customName;
		memoryMin = null;
		importMemory = false;
		exceptionTagType = null;
		exportMemory = false;
		exportTable = false;
		tableMin = null;
		start = null;
	}

	public function typeIndex(type:WasmFunctionType):Int {
		flatten();
		var index = functionTypeIndices.get(functionTypeKey(type));
		return index != null ? index : addType({finalType: true, supertypes: [], composite: Func(type)});
	}

	/** `typeIndex` of the type of `fn`, one of this module's functions, which keeps it: a type never changes its index. */
	public function signatureIndex(fn:WasmFunction):Int {
		if (fn.signature < 0)
			fn.signature = typeIndex(fn.type);
		return fn.signature;
	}

	/**
	 * The type an imported function is declared with: a final function type outside any recursion group.
	 * Wasm GC links a Wasm-exported function only to an import of the same canonical type, and a function
	 * type inside a recursion group is distinct from the same signature declared on its own, as every
	 * C function the host compiles is.
	 */
	public function importTypeIndex(type:WasmFunctionType):Int {
		flatten();
		var index = standaloneFunctionTypeIndices.get(functionTypeKey(type));
		return index != null ? index : addType({finalType: true, supertypes: [], composite: Func(type)});
	}

	/** Adds one type and returns its flattened type index. */
	public function addType(type:WasmSubtype):Int {
		var index = typeCount();
		types.push(Single(type));
		return index;
	}

	/** Replaces the declaration of type `index`, which keeps its index and its place in its group. */
	public function replaceType(index:Int, type:WasmSubtype):Void {
		flatten();
		var first = 0;
		for (position in 0...types.length)
			switch types[position] {
				case Single(_):
					if (first++ == index)
						types[position] = Single(type);
				case RecGroup(members):
					if (index >= first && index < first + members.length)
						members[index - first] = type;
					first += members.length;
			}
		flatTypes[index] = type;
	}

	/** Adds a mutually recursive type group and returns the index of its first type. */
	public function addRecGroup(group:Array<WasmSubtype>):Int {
		var index = typeCount();
		types.push(RecGroup(group));
		return index;
	}

	/** Flattens any newly appended type groups so read-only `known*` accessors are safe from parallel workers. */
	public function ensureFlattened():Void
		flatten();

	public function knownTypeCount():Int
		return flatTypes.length;

	public function knownTypeAt(index:Int):WasmSubtype {
		if (index < 0 || index >= flatTypes.length)
			throw new InternalError('Unknown Wasm type index $index');
		return flatTypes[index];
	}

	public function knownFunctionTypeAt(typeIndex:Int):WasmFunctionType {
		return switch knownTypeAt(typeIndex).composite {
			case Func(type): type;
			default: throw new InternalError('Wasm type index $typeIndex does not identify a function type');
		};
	}

	/** Read-only number of fields of struct type `typeIndex` after `ensureFlattened()`, or -1 when not a struct. */
	public function knownStructFieldCount(typeIndex:Int):Int {
		return switch knownTypeAt(typeIndex).composite {
			case Struct(fields): fields.length;
			default: -1;
		};
	}

	public function typeCount():Int {
		flatten();
		return flatTypes.length;
	}

	public function typeAt(index:Int):WasmSubtype {
		flatten();
		if (index < 0 || index >= flatTypes.length)
			throw new InternalError('Unknown Wasm type index $index');
		return flatTypes[index];
	}

	function flatten():Void
		while (flattenedGroups < types.length) {
			switch types[flattenedGroups++] {
				case Single(type):
					indexType(type, type.finalType && type.supertypes.length == 0);
				case RecGroup(groupTypes):
					for (type in groupTypes)
						indexType(type, false);
			}
		}

	function indexType(type:WasmSubtype, standalone:Bool):Void {
		switch type.composite {
			case Func(functionType):
				var key = functionTypeKey(functionType);
				if (!functionTypeIndices.exists(key))
					functionTypeIndices.set(key, flatTypes.length);
				if (standalone && !standaloneFunctionTypeIndices.exists(key))
					standaloneFunctionTypeIndices.set(key, flatTypes.length);
			default:
		}
		flatTypes.push(type);
	}

	public function functionTypeAt(typeIndex:Int):WasmFunctionType {
		return switch typeAt(typeIndex).composite {
			case Func(type): type;
			default: throw new InternalError('Wasm type index $typeIndex does not identify a function type');
		};
	}

	/** Number of fields of struct type `typeIndex`, or -1 when `typeIndex` is not a struct. */
	public function structFieldCount(typeIndex:Int):Int {
		return switch typeAt(typeIndex).composite {
			case Struct(fields): fields.length;
			default: -1;
		};
	}

	public function addFunction(fn:WasmFunction):Int {
		functions.push(fn);
		return imports.length + functions.length - 1;
	}

	public function addImport(module:String, name:String, type:WasmFunctionType):Int {
		// Imports take the first function indices, so one added now would renumber the defined functions.
		if (functions.length != 0)
			throw new InternalError('Wasm import $module.$name added after defined functions');
		imports.push({module: module, name: name, type: type});
		return imports.length - 1;
	}

	public function functionCount():Int
		return imports.length + functions.length;

	public function functionType(index:Int):WasmFunctionType {
		if (index < 0 || index >= functionCount())
			throw new InternalError('Unknown Wasm function index $index');
		return index < imports.length ? imports[index].type : functions[index - imports.length].type;
	}

	public function functionAt(index:Int):WasmFunction {
		if (index < imports.length || index >= functionCount())
			throw new InternalError('Wasm function index $index is not a defined function');
		return functions[index - imports.length];
	}

	public function setFunction(index:Int, fn:WasmFunction):Void {
		if (index < imports.length || index >= functionCount())
			throw new InternalError('Wasm function index $index is not a defined function');
		functions[index - imports.length] = fn;
	}

	static function functionTypeKey(type:WasmFunctionType):String {
		var key = new StringBuilder();
		for (parameter in type.parameters)
			key.append(valueTypeKey(parameter));
		key.append("->");
		for (result in type.results)
			key.append(valueTypeKey(result));
		return key.toString();
	}

	public static function valueTypeKey(type:WasmValueType):String
		return switch type {
			case I32: "i";
			case I64: "l";
			case F32: "f";
			case F64: "d";
			case Ref(reference): (reference.nullable ? "?" : "!") + heapTypeKey(reference.heap) + ";";
		};

	static function heapTypeKey(heap:WasmTypes.WasmHeapType):String
		return switch heap {
			case Type(index): '$index';
			default: ValueText.of(heap);
		};
}
