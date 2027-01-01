package compiler.backend.wasm.runtime;

import compiler.core.Symbol.SymbolTable;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmTypes;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModule;

private typedef Entry = {
	final id:Int;
	final slot:Int;
}

/** Static class entries indexed by existing class IDs, with at most two table branches per lookup. */
class WasmTypedInterfaceTables {
	static function hash(id:Int, seed:Int, bits:Int):Int return bits == 0 ? 0 : (id * seed) >>> (32 - bits);
	static function bits(size:Int):Int {
		var n = 0;
		while ((1 << n) < size) n++;
		return n;
	}
	static function seed(attempt:Int):Int return (attempt * 0x9e3779b9) | 1;

	static function lookup(name:String, entries:Array<Entry>):WasmFunction {
		var firstBits = bits(entries.length),
			firstSize = 1 << firstBits,
			firstSeed = 1,
			buckets:Array<Array<Entry>>= [];
		var attempt = 0;
		while (true) {
			firstSeed = seed(++attempt);
			buckets = [for (_ in 0...firstSize) []];
			for (entry in entries) buckets[hash(entry.id, firstSeed, firstBits)].push(entry);
			var total = 0;
			for (bucket in buckets) total += bucket.length * bucket.length;
			if (total <= 4 * entries.length) break;
			if (attempt > 10000) throw new InternalError("Cannot construct primary typed method table");
		}
		var body:Array<WasmInstruction>= [];
		// A block per bucket: br_table selects its code directly, without testing preceding buckets.
		body.push(Block(null));
		for (_ in buckets) body.push(Block(null));
		body = body.concat([LocalGet(0), I32Const(firstSeed), I32Mul]);
		if (firstBits == 0) body = body.concat([Drop, I32Const(0)]);
		else body = body.concat([I32Const(32 - firstBits), I32ShrU]);
		body.push(BrTable([for (i in 0...firstSize) i], firstSize));
		for (bucket in buckets) {
			body.push(End);
			if (bucket.length == 0) body = body.concat([I32Const(-1), Return]);
			else if (bucket.length == 1) body = body.concat(checkedEntry(bucket[0]));
			else {
				var secondBits = bits(bucket.length * bucket.length),
					size = 1 << secondBits,
					slots:Array<Null<Entry>>= [],
					secondSeed = 1,
					trial = 0;
				while (true) {
					secondSeed = seed(++trial);
					slots = [for (_ in 0...size) null];
					var collision = false;
					for (entry in bucket) {
						var index = hash(entry.id, secondSeed, secondBits);
						if (slots[index] != null) {
							collision = true;
							break;
						}
						slots[index] = entry;
					}
					if (!collision) break;
					if (trial > 100000) throw new InternalError("Cannot construct secondary typed method table");
				}
				body.push(Block(null));
				for (_ in slots) body.push(Block(null));
				body = body.concat([
					LocalGet(0),
					I32Const(secondSeed),
					I32Mul,
					I32Const(32 - secondBits),
					I32ShrU,
					BrTable([for (i in 0...size) i], size)
				]);
				for (entry in slots) {
					body.push(End);
					body = body.concat(entry == null ? [I32Const(-1), Return] : checkedEntry(entry));
				}
				body = body.concat([End, I32Const(-1), Return]);
			}
		}
		body = body.concat([End, I32Const(-1), Return]);
		return new WasmFunction(name, {parameters: [I32], results: [I32]}, [], body);
	}
	static function checkedEntry(entry:Entry):Array<WasmInstruction>
		return [LocalGet(0), I32Const(entry.id), I32Eq, If(I32), I32Const(entry.slot), Else, I32Const(-1), End, Return];

	/**
	 * Gives each typed dispatcher of `program` (`IrTypedDispatch.dispatcherOf`, also as a copy in another ABI) that `functions`
	 * holds a table of the class entries that declare it (`IrTypedDispatch.entryOf`) and `tableSlots` holds with its Wasm type.
	 */
	public static function lower(module:WasmModule, program:IrProgram, functions:Map<String, Int>,
			tableSlots:Map<String, Int>, ?gcRoot:Int):Void {
		var dispatchers:Map<String, String> = [];
		var byDispatch:Map<String, Array<{name:String, object:String}>> = [];
		for (fn in program.functions) {
			var dispatch = IrTypedDispatch.dispatcherOf(fn.kind);
			if (dispatch != null) {
				if (functions.exists(fn.name))
					dispatchers.set(fn.name, IrFunction.copyPath(fn.kind) + dispatch);
				continue;
			}
			var entry = IrTypedDispatch.entryOf(fn.kind);
			if (entry != null && tableSlots.exists(fn.name)) {
				var key = IrFunction.copyPath(fn.kind) + entry.dispatch;
				var bucket = byDispatch.get(key);
				if (bucket == null) {
					bucket = [];
					byDispatch.set(key, bucket);
				}
				bucket.push({name: fn.name, object: entry.object});
			}
		}
		var names = [for (name in dispatchers.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			var index = functions.get(name);
			if (index == null) throw new InternalError("Missing typed dispatcher");
			var dispatchName = dispatchers.get(name);
			var bucket = dispatchName == null ? null : byDispatch.get(dispatchName);
			if (bucket == null || bucket.length == 0) continue;
			bucket.sort((a, b) -> std.Comparison.compare(a.name, b.name));
			var original = module.functionAt(index),
				originalTypeIndex = module.typeIndex(original.type),
				entries:Array<Entry> = [],
				seen:Map<String, Bool> = [];
			for (candidate in bucket) {
				if (seen.exists(candidate.object)) continue;
				var targetIndex = functions.get(candidate.name);
				if (targetIndex == null) throw new InternalError("Missing typed class entry");
				if (originalTypeIndex != module.typeIndex(module.functionType(targetIndex))) continue;
				var targetSlot = tableSlots.get(candidate.name);
				if (targetSlot == null) throw new InternalError("Missing typed method table slot");
				var slotIndex:Int = targetSlot;
				seen.set(candidate.object, true);
				entries.push({id: module.runtimeTypeId(Obj(SymbolTable.intern(candidate.object))), slot: slotIndex});
			}
			if (entries.length == 0) continue;
			var query = entries.length == 1
				? -1 : module.addFunction(lookup("$typed-interface-table:" + name, entries)),
				fallback = module.addFunction(new WasmFunction("$typed-interface-fallback:" + name, original.type,
					original.locals, original.body)),
				slot = original.type.parameters.length;
			var body:Array<WasmInstruction> = [];
			// Preserve the verified throwing path for a null or non-class receiver.
			if (gcRoot == null) body = body.concat([LocalGet(0), I32Eqz, If(null)]);
			else body = body.concat([LocalGet(0), RefTest({nullable: false, heap: Type(gcRoot)}), I32Eqz, If(null)]);
			body = body.concat(forward(original.type)).concat([Call(fallback), Return, End, LocalGet(0)]);
			if (gcRoot == null) body.push(I32Load(0));
			else body = body.concat([RefCast({nullable: false, heap: Type(gcRoot)}), StructGet(gcRoot, 0)]);
			// A closed contract with one entry can call it directly after checking the full class ID.
			if (entries.length == 1) {
				body = body.concat([I32Const(entries[0].id), I32Eq, If(null)]).concat(forward(original.type))
					.concat([Call(module.tableElements[entries[0].slot]), Return,
					End]).concat(forward(original.type)).concat([
						Call(fallback),
						Return
					]);
			} else {
				body = body.concat([Call(query), LocalTee(slot), I32Const(-1), I32Eq,
					If(null)]).concat(forward(original.type)).concat([
						Call(fallback),
						Return,
						End
					]);
				body = body.concat(forward(original.type)).concat([
					LocalGet(slot),
					CallIndirect(originalTypeIndex),
					Return
				]);
			}
			module.setFunction(index,
				new WasmFunction(name, original.type, entries.length == 1 ? [] : [{type: I32}], body));
		}
	}
	static function forward(type:WasmFunctionType):Array<WasmInstruction> return [for (i in 0...type.parameters.length)
		LocalGet(i)];
}
