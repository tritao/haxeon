package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmStringPool;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.StdlibNames;

/** Module-lifetime configuration and indices for native Wasm GC lowering. */
class WasmGcContext {
	public final module:WasmModule;
	public final plan:WasmGcTypePlan;

	public final functions:Map<String, Int>;
	public final globals:Map<String, Int>;
	public final methods:Map<String, String>;
	public var tableSlots:Map<String, Int> = [];
	public var enumStringDescriptors:Null<EnumStringDescriptors>;
	public var enumStringTable:Null<{
		segment:Int,
		words:Int,
		names:Int,
		dataGlobal:Int,
		cacheGlobal:Int,
		dataTypeIndex:Int,
		cacheTypeIndex:Int,
		narrow:Bool
	}>;

	/** Generated adapter targets whose static closures are only receiver-query markers. */
	public final closureProbeTargets:Map<String, Bool> = [];

	public final closureProbeQueryTargets:Map<String, String> = [];

	final stringSegments:Map<String, Int> = [];
	final stringGlobals:Map<String, Int> = [];
	final stringPool:WasmStringPool = new WasmStringPool();
	var stringPoolFn:Int = -1;
	var classNameTable:Null<{
		global:Int,
		count:Int,
		arrayType:Int,
		narrow:Bool,
		segment:Int
	}> = null;
	var enumNameTable:Null<{
		global:Int,
		count:Int,
		arrayType:Int,
		narrow:Bool
	}> = null;
	var enumTypeIdTable:Null<{
		global:Int,
		count:Int,
		arrayType:Int
	}> = null;
	final sparseNameTables:Array<{
		global:Int,
		count:Int,
		arrayType:Int,
		segment:Int
	}> = [];
	final sparseIdSets:Array<{
		global:Int,
		count:Int,
		arrayType:Int,
		segment:Int
	}> = [];
	final passiveArrayTables:Array<{
		global:Int,
		count:Int,
		arrayType:Int,
		segment:Int
	}> = [];
	var extraI8ArrayType:Int = -1;
	var extraI16ArrayType:Int = -1;
	var extraI32ArrayType:Int = -1;
	public var stringLiteralTouches(default, null):Int = 0;
	final staticClosureGlobals:Map<String, Int> = [];
	final enumCaseGlobals:Map<String, Int> = [];
	var enumTagAdapters:Null<Map<String, {box:Null<String>, unbox:Null<String>}>>;

	public function new(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>, globals:Map<String, Int>,
			methods:Map<String, String>) {
		this.module = module;
		this.plan = plan;
		this.functions = functions;
		this.globals = globals;
		this.methods = methods;
	}

	public function enumTagAdapter(name:String, box:Bool):String {
		var adapters = enumTagAdapters;
		if (adapters == null) {
			adapters = [];
			for (fn in plan.program.functions)
				switch fn.kind {
					case EnumTagAdapter(EnumTag(typeSym), isBox): var type = typeSym.name();
						var entry = adapters.get(type);
						if (entry == null) {
							entry = {box: null, unbox: null};
							adapters.set(type, entry);
						}
						if (isBox)
							entry.box = fn.name;
						else
							entry.unbox = fn.name;
					default:
				}
			enumTagAdapters = adapters;
		}
		var entry = adapters.get(name),
			result = entry == null ? null : (box ? entry.box : entry.unbox);
		if (result == null)
			throw new InternalError('Missing enum tag adapter for $name');
		return result;
	}

	/** The passive data segment holding a string literal's UTF-8 bytes, shared by every use of that literal. */
	public function stringSegment(value:String):Int {
		var segment = stringSegments.get(value);
		if (segment == null) {
			segment = module.data.length;
			module.data.push({
				offset: 0,
				bytes: haxe.io.Bytes.ofString(value),
				passive: true,
				censusCategory: "strings"
			});
			stringSegments.set(value, segment);
		}
		return segment;
	}

	/** Interns `value` in the shared string pool and reserves `__haxeon_string_literal` if needed. */
	public function internStringPool(value:String):Int {
		stringLiteralTouches++;
		var id = stringPool.intern(value);
		if (stringPoolFn < 0)
			stringPoolFn = module.addFunction(new WasmFunction("__haxeon_string_literal",
				plan.wasmFunctionType([I32], Bytes)));
		return id;
	}

	/** Function index of `__haxeon_string_literal`, reserving it on first use. */
	public function stringPoolFunction():Int {
		if (stringPoolFn < 0)
			stringPoolFn = module.addFunction(new WasmFunction("__haxeon_string_literal",
				plan.wasmFunctionType([I32], Bytes)));
		return stringPoolFn;
	}

	/**
	 * The string literal `value` into local `destination` (of the bytes type): each literal is allocated once, lazily,
	 * through a shared module string-pool helper so repeated call sites emit only a constant index and call.
	 */
	public function stringLiteral(value:String, destination:Int):Array<WasmInstruction> {
		var id = internStringPool(value);
		return [
			I32Const(id),
			Call(stringPoolFn),
			LocalSet(destination)
		];
	}

	/**
	 * Whether `object` is an internal compiler/backend synthetic helper (closure capture/adapter environments,
	 * value/enum/scalar wrappers) that never reaches user-visible `Std.string` or dynamic-array diagnostics.
	 */
	public static function isSyntheticRuntimeObject(object:compiler.ir.Ir.IrObject):Bool {
		if (compiler.backend.wasm.WasmModuleSupport.isSyntheticRuntimeObject(object))
			return true;
		var name = object.name;
		return StringTools.startsWith(name, "$wasm:closure-escape:")
			|| StringTools.startsWith(name, "$wasm:closure-restored:")
			|| StringTools.startsWith(name, "$scalar-closure:environment:")
			|| StringTools.startsWith(name, "$scalar-closure:restored-environment:")
			|| name == "__haxeon_varargs_capture";
	}

	/**
	 * Dense passive table mapping `classId -> stringPoolId + 1` (0 when absent) shared by `__std_string` and
	 * `__haxeon_value_type_name`, replacing per-class Wasm code arms with one O(1) array lookup.
	 */
	public function ensureClassNameTable():Null<{
		global:Int,
		count:Int,
		arrayType:Int,
		narrow:Bool,
		segment:Int
	}> {
		if (classNameTable != null)
			return classNameTable;
		var count = plan.runtimeTypeIds.classHashes.length;
		if (count == 0)
			return null;
		var program = plan.program,
			classIds = program.classIds.ids,
			live = compiler.backend.wasm.WasmRuntimeSupport.collectLiveRuntimeTypes(program,
				fn -> functions.exists(fn.name));
		var liveClass:Map<String, Bool> = [];
		for (object in program.objects)
			if (!object.isValue && plan.hasObjectType(object.name)
				&& !isSyntheticRuntimeObject(object)
				&& (live.reflects || live.objects.exists(object.name)))
				liveClass.set(object.name, true);
		var bases:Map<String, Null<String>> = [for (object in program.objects) object.name => object.base];
		var entries = [for (_ in 0...count) 0], maxEntry = 0, any = false;
		for (name => id in classIds) {
			if (id < 0 || id >= count)
				continue;
			var printed:Null<String> = name;
			while (printed != null && !liveClass.exists(printed))
				printed = bases.get(printed);
			if (printed != null) {
				var entry = internStringPool(compiler.backend.wasm.WasmModuleSupport.runtimeClassName(printed)) + 1;
				entries[id] = entry;
				if (entry > maxEntry)
					maxEntry = entry;
				any = true;
			}
		}
		if (!any)
			return null;
		var narrow = maxEntry <= 0xFFFF,
			bytes = haxe.io.Bytes.alloc(count * (narrow ? 2 : 4));
		if (narrow)
			for (i in 0...count)
				bytes.setUInt16(i * 2, entries[i]);
		else
			for (i in 0...count)
				bytes.setInt32(i * 4, entries[i]);
		var segment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: bytes,
			passive: true,
			censusCategory: "class names"
		});
		// Keep table types outside the program's recursive group so nominal type identity is unchanged.
		var arrayType = narrow ? immutableI16ArrayType() : immutableI32ArrayType();
		var global = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(arrayType)}),
			mutable: true,
			init: [RefNull(Type(arrayType))]
		});
		classNameTable = {
			global: global,
			count: count,
			arrayType: arrayType,
			narrow: narrow,
			segment: segment
		};
		return classNameTable;
	}

	/** Emits an O(1) lookup of `classIdLocal` in the shared dense class-name table into `outputLocal`. */
	public function emitClassNameLookup(classIdLocal:Int, entryLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var table = ensureClassNameTable();
		if (table == null)
			return [];
		var read:WasmInstruction = table.narrow ? ArrayGetUnsigned(table.arrayType) : ArrayGet(table.arrayType);
		return [
			LocalGet(classIdLocal),
			I32Const(table.count),
			I32LtU,
			If(null),
			GlobalGet(table.global),
			LocalGet(classIdLocal),
			read,
			LocalTee(entryLocal),
			If(null),
			LocalGet(entryLocal),
			I32Const(1),
			I32Sub,
			Call(stringPoolFunction()),
			LocalSet(outputLocal),
			End,
			End
		];
	}

	/**
	 * Dense passive table mapping `enumId -> stringPoolId + 1` (0 when absent) used by `__haxeon_value_type_name`,
	 * replacing per-enum `ref.test` ladders with one O(1) array lookup.
	 */
	public function ensureEnumNameTable():Null<{
		global:Int,
		count:Int,
		arrayType:Int,
		narrow:Bool
	}> {
		if (enumNameTable != null)
			return enumNameTable;
		var active = plan.activeEnums, count = active.length;
		if (count == 0 || plan.enumRootTypeIndex < 0)
			return null;
		var live = compiler.backend.wasm.WasmRuntimeSupport.collectLiveRuntimeTypes(plan.program,
			fn -> functions.exists(fn.name));
		var entries = [for (_ in 0...count) 0], maxEntry = 0, any = false;
		for (id in 0...count) {
			var enumDecl = active[id];
			if (live.reflects || live.enums.exists(enumDecl.name)) {
				var entry = internStringPool(enumDecl.name) + 1;
				entries[id] = entry;
				if (entry > maxEntry)
					maxEntry = entry;
				any = true;
			}
		}
		if (!any)
			return null;
		var narrow = maxEntry <= 0xFFFF,
			bytes = haxe.io.Bytes.alloc(count * (narrow ? 2 : 4));
		if (narrow)
			for (i in 0...count)
				bytes.setUInt16(i * 2, entries[i]);
		else
			for (i in 0...count)
				bytes.setInt32(i * 4, entries[i]);
		var arrayType = narrow ? immutableI16ArrayType() : immutableI32ArrayType(),
			global = addPassiveArrayTable(bytes, count, arrayType, "enum names");
		enumNameTable = {
			global: global,
			count: count,
			arrayType: arrayType,
			narrow: narrow
		};
		return enumNameTable;
	}

	/** Emits an O(1) lookup of `enumIdLocal` in the shared dense enum-name table into `outputLocal`. */
	public function emitEnumNameLookup(enumIdLocal:Int, entryLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var table = ensureEnumNameTable();
		if (table == null)
			return [];
		var read:WasmInstruction = table.narrow ? ArrayGetUnsigned(table.arrayType) : ArrayGet(table.arrayType);
		return [
			LocalGet(enumIdLocal),
			I32Const(table.count),
			I32LtU,
			If(null),
			GlobalGet(table.global),
			LocalGet(enumIdLocal),
			read,
			LocalTee(entryLocal),
			If(null),
			LocalGet(entryLocal),
			I32Const(1),
			I32Sub,
			Call(stringPoolFunction()),
			LocalSet(outputLocal),
			End,
			End
		];
	}

	/**
	 * Dense passive `i32` table mapping `enumId -> runtimeTypeIds.id(Enum(name))`, shared by O(1) enum type tests
	 * (`__std_is_of_type`, `__std_is_exact_type`, `__haxeon_array_accepts_ref`).
	 */
	public function ensureEnumTypeIdTable():Null<{
		global:Int,
		count:Int,
		arrayType:Int
	}> {
		if (enumTypeIdTable != null)
			return enumTypeIdTable;
		var active = plan.activeEnums, count = active.length;
		if (count == 0 || plan.enumRootTypeIndex < 0)
			return null;
		var bytes = haxe.io.Bytes.alloc(count * 4);
		for (i in 0...count)
			bytes.setInt32(i * 4,
				plan.runtimeTypeIds.id(Enum(compiler.core.Symbol.SymbolTable.intern(active[i].name))));
		var arrayType = immutableI32ArrayType(),
			global = addPassiveArrayTable(bytes, count, arrayType, "enum type ids");
		enumTypeIdTable = {
			global: global,
			count: count,
			arrayType: arrayType
		};
		return enumTypeIdTable;
	}

	/**
	 * Emits an O(1) enum type check for `valueLocal` against `typeLocal`, returning immediately (`1` or `0`) when
	 * `valueLocal` is any enum instance.
	 */
	public function emitEnumTypeTest(valueLocal:Int, typeLocal:Int):Array<WasmInstruction> {
		var table = ensureEnumTypeIdTable();
		if (table == null)
			return [];
		var root = plan.enumRootTypeIndex;
		return [
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(root)}),
			If(null),
			GlobalGet(table.global),
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, WasmGcTypePlan.ENUM_META_FIELD),
			I32Const(1),
			I32ShrU,
			ArrayGet(table.arrayType),
			LocalGet(typeLocal),
			I32Eq,
			Return,
			End
		];
	}

	/**
	 * Emits a lookup of `typeIdLocal` against sorted `(runtimeTypeId, name)` pairs into `outputLocal`, using direct
	 * comparisons for tiny sets and a passive `i32` binary-search table for larger ones (O(1) code size).
	 */
	public function emitSparseObjectNameLookup(typeIdLocal:Int, entries:Array<{id:Int, name:String}>,
			allocateLocal:(WasmValueType) -> Int, outputLocal:Int):Array<WasmInstruction> {
		if (entries.length == 0)
			return [];
		entries.sort((left, right) -> left.id < right.id ? -1 : left.id > right.id ? 1 : 0);
		if (entries.length <= 4) {
			var body:Array<WasmInstruction> = [];
			for (entry in entries) {
				body.push(LocalGet(typeIdLocal));
				body.push(I32Const(entry.id));
				body.push(I32Eq);
				body.push(If(null));
				for (ins in stringLiteral(entry.name, outputLocal))
					body.push(ins);
				body.push(End);
			}
			return body;
		}
		var count = entries.length,
			bytes = haxe.io.Bytes.alloc(count * 8);
		for (i in 0...count) {
			bytes.setInt32(i * 8, entries[i].id);
			bytes.setInt32(i * 8 + 4, internStringPool(entries[i].name));
		}
		var segment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: bytes,
			passive: true,
			censusCategory: "class names"
		});
		var arrayType = plan.staticDataTypeIndex >= 0 ? plan.staticDataTypeIndex
			: module.addType({finalType: true, supertypes: [], composite: Array({type: Value(I32), mutable: false})});
		var global = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(arrayType)}),
			mutable: true,
			init: [RefNull(Type(arrayType))]
		});
		sparseNameTables.push({
			global: global,
			count: count,
			arrayType: arrayType,
			segment: segment
		});
		var low = allocateLocal(I32),
			high = allocateLocal(I32),
			mid = allocateLocal(I32),
			key = allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(low),
			I32Const(count),
			LocalSet(high),
			Block(null),
			Loop(null),
			LocalGet(low),
			LocalGet(high),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(low),
			LocalGet(high),
			I32Add,
			I32Const(1),
			I32ShrU,
			LocalSet(mid),
			GlobalGet(global),
			LocalGet(mid),
			I32Const(1),
			I32Shl,
			ArrayGet(arrayType),
			LocalTee(key),
			LocalGet(typeIdLocal),
			I32Eq,
			If(null),
			GlobalGet(global),
			LocalGet(mid),
			I32Const(1),
			I32Shl,
			I32Const(1),
			I32Add,
			ArrayGet(arrayType),
			Call(stringPoolFunction()),
			LocalSet(outputLocal),
			Br(2),
			End,
			LocalGet(key),
			LocalGet(typeIdLocal),
			I32LtS,
			If(null),
			LocalGet(mid),
			I32Const(1),
			I32Add,
			LocalSet(low),
			Else,
			LocalGet(mid),
			LocalSet(high),
			End,
			Br(0),
			End,
			End
		];
	}

	/**
	 * Emits a membership test of `idLocal` against `ids` into `outputLocal` (0 or 1), using direct comparisons for
	 * small sets and a sorted passive `i32` binary-search table for larger sets (O(1) code size).
	 */
	public function emitSparseIdSetTest(idLocal:Int, ids:Array<Int>, allocateLocal:(WasmValueType) -> Int,
			outputLocal:Int):Array<WasmInstruction> {
		var unique:Array<Int> = [], seen:Map<Int, Bool> = [];
		for (id in ids)
			if (!seen.exists(id)) {
				seen.set(id, true);
				unique.push(id);
			}
		if (unique.length == 0)
			return [I32Const(0), LocalSet(outputLocal)];
		unique.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		if (unique.length <= 8) {
			var body:Array<WasmInstruction> = [];
			for (i in 0...unique.length) {
				body.push(LocalGet(idLocal));
				body.push(I32Const(unique[i]));
				body.push(I32Eq);
				if (i > 0)
					body.push(I32Or);
			}
			body.push(LocalSet(outputLocal));
			return body;
		}
		var count = unique.length,
			bytes = haxe.io.Bytes.alloc(count * 4);
		for (i in 0...count)
			bytes.setInt32(i * 4, unique[i]);
		var segment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: bytes,
			passive: true,
			censusCategory: "reflection"
		});
		var arrayType = plan.staticDataTypeIndex >= 0 ? plan.staticDataTypeIndex
			: module.addType({finalType: true, supertypes: [], composite: Array({type: Value(I32), mutable: false})});
		var global = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(arrayType)}),
			mutable: true,
			init: [RefNull(Type(arrayType))]
		});
		sparseIdSets.push({
			global: global,
			count: count,
			arrayType: arrayType,
			segment: segment
		});
		var low = allocateLocal(I32),
			high = allocateLocal(I32),
			mid = allocateLocal(I32),
			key = allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(outputLocal),
			I32Const(0),
			LocalSet(low),
			I32Const(count),
			LocalSet(high),
			Block(null),
			Loop(null),
			LocalGet(low),
			LocalGet(high),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(low),
			LocalGet(high),
			I32Add,
			I32Const(1),
			I32ShrU,
			LocalSet(mid),
			GlobalGet(global),
			LocalGet(mid),
			ArrayGet(arrayType),
			LocalTee(key),
			LocalGet(idLocal),
			I32Eq,
			If(null),
			I32Const(1),
			LocalSet(outputLocal),
			Br(2),
			End,
			LocalGet(key),
			LocalGet(idLocal),
			I32LtS,
			If(null),
			LocalGet(mid),
			I32Const(1),
			I32Add,
			LocalSet(low),
			Else,
			LocalGet(mid),
			LocalSet(high),
			End,
			Br(0),
			End,
			End
		];
	}

	/** Returns an immutable `(array i8)` type outside the recursive group. */
	public function immutableI8ArrayType():Int {
		if (extraI8ArrayType < 0)
			extraI8ArrayType = module.addType({
				finalType: true,
				supertypes: [],
				composite: Array({type: I8, mutable: false})
			});
		return extraI8ArrayType;
	}

	/** Returns an immutable `(array i16)` type outside the recursive group. */
	public function immutableI16ArrayType():Int {
		if (extraI16ArrayType < 0)
			extraI16ArrayType = module.addType({
				finalType: true,
				supertypes: [],
				composite: Array({type: I16, mutable: false})
			});
		return extraI16ArrayType;
	}

	/** Returns an immutable `(array i32)` type outside the recursive group, reusing `staticDataTypeIndex` if planned. */
	public function immutableI32ArrayType():Int {
		if (plan.staticDataTypeIndex >= 0)
			return plan.staticDataTypeIndex;
		if (extraI32ArrayType < 0)
			extraI32ArrayType = module.addType({
				finalType: true,
				supertypes: [],
				composite: Array({type: Value(I32), mutable: false})
			});
		return extraI32ArrayType;
	}

	/**
	 * Registers a passive data segment materialized into a module-wide immutable GC array during `__haxeon_start`,
	 * returning the global index that holds the array.
	 */
	public function addPassiveArrayTable(bytes:haxe.io.Bytes, elementCount:Int, arrayType:Int,
			censusCategory:String):Int {
		var segment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: bytes,
			passive: true,
			censusCategory: censusCategory
		});
		var global = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(arrayType)}),
			mutable: true,
			init: [RefNull(Type(arrayType))]
		});
		passiveArrayTables.push({
			global: global,
			count: elementCount,
			arrayType: arrayType,
			segment: segment
		});
		return global;
	}

	/**
	 * Packs all collected string literals into one passive UTF-8 segment and one metadata table, populates the shared
	 * `__haxeon_string_literal` helper, and returns the start instructions that initialize its globals (or null if unused).
	 */
	public function finalizeStringPool():Null<Array<WasmInstruction>> {
		var hasStrings = stringPoolFn >= 0 && stringPool.count > 0;
		if (!hasStrings && classNameTable == null && sparseNameTables.length == 0 && sparseIdSets.length == 0
			&& passiveArrayTables.length == 0)
			return null;
		var init:Array<WasmInstruction> = [];
		if (hasStrings) {
			var packed = stringPool.pack(),
				count = packed.count,
				narrow = packed.narrow;
			var bytesSegment = module.data.length;
			module.data.push({
				offset: 0,
				bytes: packed.bytes,
				passive: true,
				censusCategory: "strings"
			});
			var metaSegment = module.data.length;
			module.data.push({
				offset: 0,
				bytes: packed.offsets,
				passive: true,
				censusCategory: "strings"
			});
			var metaType = narrow
				? module.addType({finalType: true, supertypes: [], composite: Array({type: I16, mutable: false})})
				: (plan.staticDataTypeIndex >= 0 ? plan.staticDataTypeIndex
				: module.addType({finalType: true, supertypes: [],
				composite: Array({type: Value(I32), mutable: false})}));
			var cacheType = module.addType({
				finalType: true,
				supertypes: [],
				composite: Array({type: Value(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})), mutable: true})
			});
			var metaGlobal = module.globals.length;
			module.globals.push({
				type: Ref({nullable: true, heap: Type(metaType)}),
				mutable: true,
				init: [RefNull(Type(metaType))]
			});
			var cacheGlobal = module.globals.length;
			module.globals.push({
				type: Ref({nullable: true, heap: Type(cacheType)}),
				mutable: true,
				init: [RefNull(Type(cacheType))]
			});
			var readOffset:WasmInstruction = narrow ? ArrayGetUnsigned(metaType) : ArrayGet(metaType);
			// Locals: 0=id, 1=result, 2=offset, 3=length, 4=meta, 5=cache (+ 6=rawBytes, 7=cursor, 8=utf16Length, 9=byte when !allAscii)
			var locals:Array<WasmLocal> = [
				{type: Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})},
				{type: I32},
				{type: I32},
				{type: Ref({nullable: true, heap: Type(metaType)})},
				{type: Ref({nullable: true, heap: Type(cacheType)})}
			];
			var body:Array<WasmInstruction> = [
				GlobalGet(cacheGlobal),
				LocalTee(5),
				LocalGet(0),
				ArrayGet(cacheType),
				LocalTee(1),
				RefIsNull,
				If(null),
				GlobalGet(metaGlobal),
				LocalTee(4),
				LocalGet(0),
				readOffset,
				LocalSet(2),
				LocalGet(4),
				LocalGet(0),
				I32Const(1),
				I32Add,
				readOffset,
				LocalGet(2),
				I32Sub,
				LocalSet(3)
			];
			if (packed.allAscii) {
				for (instruction in [
					LocalGet(5),
					LocalGet(0),
					LocalGet(2),
					LocalGet(3),
					ArrayNewData(plan.byteArrayTypeIndex, bytesSegment),
					I32Const(0),
					LocalGet(3),
					LocalGet(3),
					StructNew(plan.bytesTypeIndex),
					LocalTee(1),
					ArraySet(cacheType)
				])
					body.push(instruction);
			} else {
				locals.push({type: Ref({nullable: true, heap: Type(plan.byteArrayTypeIndex)})});
				locals.push({type: I32});
				locals.push({type: I32});
				locals.push({type: I32});
				for (instruction in [
					LocalGet(2),
					LocalGet(3),
					ArrayNewData(plan.byteArrayTypeIndex, bytesSegment),
					LocalSet(6)
				].concat(WasmStringPool.utf16LengthLoop(3, 7, 8, 9,
					[LocalGet(6), LocalGet(7), ArrayGetUnsigned(plan.byteArrayTypeIndex)])).concat([
						LocalGet(5),
						LocalGet(0),
						LocalGet(6),
						RefCast({nullable: false, heap: Type(plan.byteArrayTypeIndex)}),
						I32Const(0),
						LocalGet(3),
						LocalGet(8),
						StructNew(plan.bytesTypeIndex),
						LocalTee(1),
						ArraySet(cacheType)
					]))
					body.push(instruction);
			}
			body.push(End);
			body.push(LocalGet(1));
			body.push(Return);
			module.setFunction(stringPoolFn,
				new WasmFunction("__haxeon_string_literal", plan.wasmFunctionType([I32], Bytes), locals, body));
			for (ins in [
				I32Const(0),
				I32Const(count + 1),
				ArrayNewData(metaType, metaSegment),
				GlobalSet(metaGlobal),
				I32Const(count),
				ArrayNewDefault(cacheType),
				GlobalSet(cacheGlobal)
			])
				init.push(ins);
		}
		var classTable = classNameTable;
		if (classTable != null) {
			init.push(I32Const(0));
			init.push(I32Const(classTable.count));
			init.push(ArrayNewData(classTable.arrayType, classTable.segment));
			init.push(GlobalSet(classTable.global));
		}
		for (sparse in sparseNameTables) {
			init.push(I32Const(0));
			init.push(I32Const(sparse.count * 2));
			init.push(ArrayNewData(sparse.arrayType, sparse.segment));
			init.push(GlobalSet(sparse.global));
		}
		for (set in sparseIdSets) {
			init.push(I32Const(0));
			init.push(I32Const(set.count));
			init.push(ArrayNewData(set.arrayType, set.segment));
			init.push(GlobalSet(set.global));
		}
		for (table in passiveArrayTables) {
			init.push(I32Const(0));
			init.push(I32Const(table.count));
			init.push(ArrayNewData(table.arrayType, table.segment));
			init.push(GlobalSet(table.global));
		}
		return init;
	}

	/**
	 * Fails a runtime check with `failure`: calls `std.RuntimeError.raise`, which throws (ADR 0033), where the function can
	 * throw (`tag`), or traps.
	 */
	public function failure(failure:WasmRuntimeFailure, tag:Null<Int>):Array<WasmInstruction> {
		var raise = tag == null ? null : raiseFailure(failure);
		return raise == null ? [Unreachable] : raise.concat([Unreachable]);
	}

	/** The call of `raise` with `failure`'s kind and no message, or null when the program has no `raise`. */
	public function raiseFailure(failure:WasmRuntimeFailure):Null<Array<WasmInstruction>> {
		var raise = functions.get(StdlibNames.RUNTIME_ERROR_RAISE);
		return raise == null ? null : [I32Const(failure.kind()), RefNull(Type(plan.bytesTypeIndex)), Call(raise)];
	}

	public function stringGlobal(value:String):Int {
		var existing = stringGlobals.get(value);
		if (existing != null)
			return existing;
		var index = module.globals.length,
			heap:WasmHeapType = Type(plan.bytesTypeIndex);
		module.globals.push({type: Ref({nullable: true, heap: heap}), mutable: true, init: [RefNull(heap)]});
		stringGlobals.set(value, index);
		return index;
	}

	/**
	 * The global holding the closure of the static function `name` at the closure signature `signature`, made on first use and
	 * shared by every use after it, as a Wasm32 static closure is one descriptor in static data.
	 */
	public function staticClosureGlobal(name:String, signature:Int):Int {
		var key = name + "\u0001" + signature, existing = staticClosureGlobals.get(key);
		if (existing != null)
			return existing;
		var index = module.globals.length,
			heap:WasmHeapType = Type(plan.closureTypeIndex);
		module.globals.push({type: Ref({nullable: true, heap: heap}), mutable: true, init: [RefNull(heap)]});
		staticClosureGlobals.set(key, index);
		return index;
	}

	/** Immutable nullary cases share one managed root per constructor in this module. */
	public function enumCaseGlobal(name:String, constructor:Int):Int {
		var key = compiler.backend.wasm.WasmModuleSupport.enumCaseKey(name, constructor),
			existing = enumCaseGlobals.get(key);
		if (existing != null)
			return existing;
		var index = module.globals.length,
			heap:WasmHeapType = Type(plan.enumType(name));
		module.globals.push({type: Ref({nullable: true, heap: heap}), mutable: true, init: [RefNull(heap)]});
		enumCaseGlobals.set(key, index);
		return index;
	}
}
