package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.StdlibNames;

/** Module-lifetime configuration and indices for native Wasm GC lowering. */
@:nullSafety(Strict)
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
	final stringPoolIds:Map<String, Int> = [];
	final stringPoolEntries:Array<{bytes:haxe.io.Bytes, offset:Int}> = [];
	var stringPoolAllAscii:Bool = true;
	var stringPoolBytesLength:Int = 0;
	var stringPoolFn:Int = -1;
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
					case EnumTagAdapter(EnumTag(type), isBox):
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

	/**
	 * The string literal `value` into local `destination` (of the bytes type): each literal is allocated once, lazily,
	 * through a shared module string-pool helper so repeated call sites emit only a constant index and call.
	 */
	public function stringLiteral(value:String, destination:Int):Array<WasmInstruction> {
		stringLiteralTouches++;
		var id = stringPoolIds.get(value);
		if (id == null) {
			var utf8 = haxe.io.Bytes.ofString(value);
			id = stringPoolEntries.length;
			stringPoolIds.set(value, id);
			stringPoolEntries.push({
				bytes: utf8,
				offset: stringPoolBytesLength
			});
			if (utf8.length != value.length)
				stringPoolAllAscii = false;
			stringPoolBytesLength += utf8.length;
		}
		if (stringPoolFn < 0)
			stringPoolFn = module.addFunction(new WasmFunction("__haxeon_string_literal",
				plan.wasmFunctionType([I32], Bytes)));
		return [
			I32Const(id),
			Call(stringPoolFn),
			LocalSet(destination)
		];
	}

	/**
	 * Packs all collected string literals into one passive UTF-8 segment and one metadata table, populates the shared
	 * `__haxeon_string_literal` helper, and returns the start instructions that initialize its globals (or null if unused).
	 */
	public function finalizeStringPool():Null<Array<WasmInstruction>> {
		if (stringPoolFn < 0 || stringPoolEntries.length == 0)
			return null;
		var count = stringPoolEntries.length;
		var bytesBlob = haxe.io.Bytes.alloc(stringPoolBytesLength);
		var narrow = stringPoolBytesLength <= 0xFFFF;
		var metaBlob = haxe.io.Bytes.alloc((count + 1) * (narrow ? 2 : 4));
		for (index in 0...count) {
			var entry = stringPoolEntries[index];
			if (entry.bytes.length > 0)
				bytesBlob.blit(entry.offset, entry.bytes, 0, entry.bytes.length);
			if (narrow)
				metaBlob.setUInt16(index * 2, entry.offset);
			else
				metaBlob.setInt32(index * 4, entry.offset);
		}
		if (narrow)
			metaBlob.setUInt16(count * 2, stringPoolBytesLength);
		else
			metaBlob.setInt32(count * 4, stringPoolBytesLength);
		var bytesSegment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: bytesBlob,
			passive: true,
			censusCategory: "strings"
		});
		var metaSegment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: metaBlob,
			passive: true,
			censusCategory: "strings"
		});
		var metaType = narrow
			? module.addType({finalType: true, supertypes: [], composite: Array({type: I16, mutable: false})})
			: (plan.staticDataTypeIndex >= 0 ? plan.staticDataTypeIndex
			: module.addType({finalType: true, supertypes: [], composite: Array({type: Value(I32), mutable: false})}));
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
		if (stringPoolAllAscii) {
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
				LocalSet(6),
				I32Const(0),
				LocalSet(7),
				I32Const(0),
				LocalSet(8),
				Block(null),
				Loop(null),
				LocalGet(3),
				LocalGet(7),
				I32LeU,
				BrIf(1),
				LocalGet(6),
				LocalGet(7),
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalTee(9),
				I32Const(0xC0),
				I32And,
				I32Const(0x80),
				I32Eq,
				I32Eqz,
				If(null),
				LocalGet(8),
				I32Const(1),
				I32Const(0xF0),
				LocalGet(9),
				I32LeU,
				I32Add,
				I32Add,
				LocalSet(8),
				End,
				LocalGet(7),
				I32Const(1),
				I32Add,
				LocalSet(7),
				Br(0),
				End,
				End,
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
			])
				body.push(instruction);
		}
		body.push(End);
		body.push(LocalGet(1));
		body.push(Return);
		module.setFunction(stringPoolFn,
			new WasmFunction("__haxeon_string_literal", plan.wasmFunctionType([I32], Bytes), locals, body));
		return [
			I32Const(0),
			I32Const(count + 1),
			ArrayNewData(metaType, metaSegment),
			GlobalSet(metaGlobal),
			I32Const(count),
			ArrayNewDefault(cacheType),
			GlobalSet(cacheGlobal)
		];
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
