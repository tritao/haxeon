package compiler.backend.wasm.gc;

import compiler.backend.wasm.EnumStringDescriptors;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRuntimeFailure;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.core.InternalError;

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
	final failureMessages:Map<String, Int> = [];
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
		if (enumTagAdapters == null) {
			enumTagAdapters = [];
			for (fn in plan.program.functions)
				switch fn.kind {
					case EnumTagAdapter(EnumTag(type), isBox):
						var entry = enumTagAdapters.get(type);
						if (entry == null) {
							entry = {box: null, unbox: null};
							enumTagAdapters.set(type, entry);
						}
						if (isBox)
							entry.box = fn.name;
						else
							entry.unbox = fn.name;
					default:
				}
		}
		var entry = enumTagAdapters.get(name),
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

	/** Literals are immutable, so every evaluation can share one rooted value per module. */
	/**
	 * The string literal `value` into local `destination` (of the bytes type): each literal is allocated once, lazily, so
	 * repeated evaluations reuse its rooted value.
	 */
	public function stringLiteral(value:String, destination:Int):Array<WasmInstruction> {
		var length = haxe.io.Bytes.ofString(value).length,
			global = stringGlobal(value);
		return [
			GlobalGet(global),
			LocalTee(destination),
			RefIsNull,
			If(null),
			I32Const(0),
			I32Const(length),
			ArrayNewData(plan.byteArrayTypeIndex, stringSegment(value)),
			I32Const(0),
			I32Const(length),
			I32Const(value.length),
			StructNew(plan.bytesTypeIndex),
			LocalTee(destination),
			GlobalSet(global),
			End
		];
	}

	/**
	 * Fails a runtime check with `failure`: throws its message with the exception tag `tag`, or traps when the function has
	 * none. The message comes from a function made on first use, so each site costs a call.
	 */
	public function failure(failure:WasmRuntimeFailure, tag:Null<Int>):Array<WasmInstruction>
		return tag == null ? [Unreachable] : [Call(failureMessage(failure)), Throw(tag)];

	/** The function that returns `failure`'s message, made on first use. */
	public function failureMessage(failure:WasmRuntimeFailure):Int {
		var existing = failureMessages.get(failure);
		if (existing != null)
			return existing;
		var bytes:WasmValueType = Ref({nullable: true, heap: Type(plan.bytesTypeIndex)}),
			index = module.addFunction(new WasmFunction("$runtime-failure:" + failure, {
				parameters: [],
				results: [bytes]
			},
				[{type: bytes}], stringLiteral(failure, 0).concat([LocalGet(0)])));
		failureMessages.set(failure, index);
		return index;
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
