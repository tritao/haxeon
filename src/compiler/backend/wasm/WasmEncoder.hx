package compiler.backend.wasm;

import compiler.core.InternalError;
import std.bytes.Bytes;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModule.WasmGlobal;
import compiler.backend.wasm.WasmModule.WasmExport;
import compiler.backend.wasm.WasmModule.WasmDataSegment;
import compiler.backend.wasm.WasmModule.WasmCustomSection;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.WasmIndexPlan.WasmElementRun;
import std.bytes.BytesBuffer;

/**
 * Encodes the small Wasm module model into standard WebAssembly binary format. A module is written in one contiguous `BytesBuffer`: each
 * section, and each function's body in the code section, is written in place and then given its size (`BytesBuffer.insertSize`).
 */
@:allow(compiler.backend.wasm.incremental.WasmUnitCache)
class WasmEncoder {
	/** Export name of the module's exception tag. */
	public static inline final EXCEPTION_TAG_EXPORT = "__haxeon_exception";

	/**
	 * The module's binary, written in `scratch`, a contiguous sink whose content is dropped, or in one of its own; with the
	 * functions and types `plan` keeps, in its order.
	 */
	public static function encode(module:WasmModule, ?scratch:BytesBuffer, ?plan:WasmIndexPlan):Bytes {
		WasmValidator.validate(module);
		for (imported in module.imports)
			module.importTypeIndex(imported.type);
		for (fn in module.functions)
			module.signatureIndex(fn);
		var tableMin = plan == null || plan.needsTable ? module.tableMin : null,
			memoryMin = module.memoryMin,
			tagType = module.exceptionTagType,
			startFunction = module.start,
			customName = module.customName;
		var output = scratch ?? new BytesBuffer();
		output.reset();
		var estimate = 1024 + module.functions.length * 48 + module.types.length * 24;
		for (fn in module.functions)
			if (fn.encodedBody != null)
				estimate += fn.encodedBody.length + 5;
		for (segment in module.data)
			estimate += segment.bytes.length + 16;
		for (section in module.customSections)
			estimate += section.bytes.length + section.name.byteLength() + 16;
		output.ensure(estimate);
		output.writeInt32(0x6D736100); // The magic: a zero byte, then "asm".
		output.writeInt32(1);
		var start = beginSection(output, 1);
		writeTypeGroups(output, plan == null ? module.types : plan.types, plan);
		output.insertSize(start);
		if (module.imports.length > 0 || module.importMemory) {
			start = beginSection(output, 2);
			writeImports(output, module, plan);
			output.insertSize(start);
		}
		start = beginSection(output, 3);
		writeFunctionTypes(output, module, plan);
		output.insertSize(start);
		if (tableMin != null) {
			start = beginSection(output, 4);
			writeTableLimits(output, tableMin);
			output.insertSize(start);
		}
		if (memoryMin != null && !module.importMemory) {
			start = beginSection(output, 5);
			writeMemoryLimits(output, memoryMin);
			output.insertSize(start);
		}
		if (tagType != null) {
			start = beginSection(output, 13);
			writeTags(output, typeOf(tagType, plan));
			output.insertSize(start);
		}
		if (module.globals.length > 0) {
			start = beginSection(output, 6);
			writeGlobals(output, module.globals, plan);
			output.insertSize(start);
		}
		var exports = module.exports.copy();
		if (module.exportMemory)
			exports.push({name: "memory", functionIndex: -1});
		if (module.exportTable)
			exports.push({name: "table", functionIndex: -2});
		// The host throws haxeon.wasm.HostError with the guest's own tag, so Haxe catches it (haxeon-host.js).
		if (tagType != null)
			exports.push({name: EXCEPTION_TAG_EXPORT, functionIndex: -3});
		if (exports.length > 0) {
			start = beginSection(output, 7);
			writeExports(output, exports, module.exportMemory, module.exportTable, plan);
			output.insertSize(start);
		}
		if (startFunction != null) {
			start = beginSection(output, 8);
			writeStart(output, functionOf(startFunction, plan));
			output.insertSize(start);
		}
		if (tableMin != null) {
			var runs = plan == null ? (module.tableElements.length == 0 ? [] : [{
				offset: 0,
				functions: module.tableElements
			}])
				: plan.elementRuns;
			if (runs.length > 0) {
				start = beginSection(output, 9);
				writeElements(output, runs);
				output.insertSize(start);
			}
		}
		// Instructions that name a data segment require the data count section before the code.
		if (module.data.any(segment -> segment.passive == true)) {
			start = beginSection(output, 12);
			writeDataCount(output, module.data.length);
			output.insertSize(start);
		}
		start = beginSection(output, 10);
		writeCode(output, module, plan);
		output.insertSize(start);
		if (module.data.length > 0) {
			start = beginSection(output, 11);
			writeData(output, module.data);
			output.insertSize(start);
		}
		if (customName != null) {
			start = beginSection(output, 0);
			writeName(output, customName, module, plan);
			output.insertSize(start);
		}
		for (section in module.customSections) {
			start = beginSection(output, 0);
			writeCustom(output, section);
			output.insertSize(start);
		}
		return output.takeBytes();
	}

	static inline function functionOf(index:Int, plan:Null<WasmIndexPlan>):Int
		return plan == null ? index : plan.functionIndex(index);

	static inline function typeOf(index:Int, plan:Null<WasmIndexPlan>):Int
		return plan == null ? index : plan.typeIndex(index);

	/** The defined functions in the order they are written. */
	static function functionsOf(module:WasmModule, plan:Null<WasmIndexPlan>):Array<WasmFunction>
		return plan == null ? module.functions : [for (position in plan.functions) module.functions[position]];

	static function writeCustom(body:BytesBuffer, section:WasmCustomSection):Void {
		writeString(body, section.name);
		body.add(section.bytes);
	}

	static function writeTypeGroups(body:BytesBuffer, types:Array<WasmTypeGroup>, ?plan:WasmIndexPlan):Void {
		writeU32(body, types.length);
		for (group in types)
			switch group {
				case Single(type):
					writeSubtype(body, type, plan);
				case RecGroup(groupTypes):
					body.writeByte(0x4e);
					writeU32(body, groupTypes.length);
					for (type in groupTypes)
						writeSubtype(body, type, plan);
			}
	}

	static function writeSubtype(output:BytesBuffer, type:WasmSubtype, plan:Null<WasmIndexPlan>):Void {
		if (!type.finalType || type.supertypes.length != 0) {
			output.writeByte(type.finalType ? 0x4f : 0x50);
			writeU32(output, type.supertypes.length);
			for (supertype in type.supertypes)
				writeU32(output, typeOf(supertype, plan));
		}
		writeCompositeType(output, type.composite, plan);
	}

	static function writeCompositeType(output:BytesBuffer, type:WasmCompositeType, plan:Null<WasmIndexPlan>):Void {
		switch type {
			case Func(functionType):
				output.writeByte(0x60);
				writeTypes(output, functionType.parameters, plan);
				writeTypes(output, functionType.results, plan);
			case Struct(fields):
				output.writeByte(0x5f);
				writeU32(output, fields.length);
				for (field in fields)
					writeFieldType(output, field, plan);
			case Array(field):
				output.writeByte(0x5e);
				writeFieldType(output, field, plan);
		}
	}

	static function writeFieldType(output:BytesBuffer, field:WasmFieldType, plan:Null<WasmIndexPlan>):Void {
		writeStorageType(output, field.type, plan);
		output.writeByte(field.mutable ? 1 : 0);
	}

	static function writeStorageType(output:BytesBuffer, type:WasmStorageType, plan:Null<WasmIndexPlan>):Void {
		switch type {
			case Value(value):
				writeValueType(output, value, plan);
			case I8:
				output.writeByte(0x78);
			case I16:
				output.writeByte(0x77);
		}
	}

	static function writeFunctionTypes(body:BytesBuffer, module:WasmModule, plan:Null<WasmIndexPlan>):Void {
		var functions = functionsOf(module, plan);
		writeU32(body, functions.length);
		for (fn in functions)
			writeU32(body, typeOf(module.signatureIndex(fn), plan));
	}

	static function writeImports(body:BytesBuffer, module:WasmModule, plan:Null<WasmIndexPlan>):Void {
		writeU32(body, module.imports.length + (module.importMemory ? 1 : 0));
		for (imported in module.imports) {
			writeString(body, imported.module);
			writeString(body, imported.name);
			body.writeByte(0);
			writeU32(body, typeOf(module.importTypeIndex(imported.type), plan));
		}
		if (module.importMemory) {
			writeString(body, "env");
			writeString(body, "memory");
			body.writeByte(2);
			body.writeByte(module.sharedMemory ? 3 : 0);
			writeU32(body, module.memoryMin == null ? 0 : module.memoryMin);
			if (module.sharedMemory) {
				if (module.memoryMax == null)
					throw new InternalError("Shared memory requires a maximum");
				writeU32(body, module.memoryMax);
			}
		}
	}

	static function writeGlobals(body:BytesBuffer, globals:Array<WasmGlobal>, ?plan:WasmIndexPlan):Void {
		writeU32(body, globals.length);
		for (global in globals) {
			writeValueType(body, global.type, plan);
			body.writeByte(global.mutable ? 1 : 0);
			writeInstructions(body, global.init, plan);
			body.writeByte(0x0b);
		}
	}

	static function writeMemoryLimits(body:BytesBuffer, minimum:Int):Void {
		writeU32(body, 1);
		body.writeByte(0);
		writeU32(body, minimum);
	}

	static function writeTableLimits(body:BytesBuffer, minimum:Int):Void {
		writeU32(body, 1);
		body.writeByte(0x70);
		body.writeByte(0);
		writeU32(body, minimum);
	}

	/** One active segment of table 0 for each run, whose functions are named as written. */
	static function writeElements(body:BytesBuffer, runs:Array<WasmElementRun>):Void {
		writeU32(body, runs.length);
		for (run in runs) {
			body.writeByte(0);
			body.writeByte(0x41);
			writeS32(body, run.offset);
			body.writeByte(0x0b);
			writeU32(body, run.functions.length);
			for (index in run.functions)
				writeU32(body, index);
		}
	}

	static function writeExports(body:BytesBuffer, exports:Array<WasmExport>, exportMemory:Bool,
			exportTable:Bool, plan:Null<WasmIndexPlan>):Void {
		writeU32(body, exports.length);
		for (entry in exports) {
			writeString(body, entry.name);
			if (exportMemory && entry.functionIndex == -1) {
				body.writeByte(0x02);
				writeU32(body, 0);
			} else if (exportTable && entry.functionIndex == -2) {
				body.writeByte(0x01);
				writeU32(body, 0);
			} else if (entry.functionIndex == -3) {
				body.writeByte(0x04);
				writeU32(body, 0);
			} else {
				body.writeByte(0x00);
				writeU32(body, functionOf(entry.functionIndex, plan));
			}
		}
	}

	static function writeStart(body:BytesBuffer, functionIndex:Int):Void {
		writeU32(body, functionIndex);
	}

	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	static function writeCode(output:BytesBuffer, module:WasmModule, plan:Null<WasmIndexPlan>):Void {
		var functions = functionsOf(module, plan);
		var count = functions.length;
		writeU32(output, count);
		var unencoded = 0;
		for (fn in functions)
			if (fn.encodedBody == null || plan != null)
				unencoded++;
		var threads = unencoded >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (fn in functions) {
				var held = plan == null ? fn.encodedBody : null;
				if (held != null) {
					writeU32(output, held.length);
					output.add(held);
				} else {
					var start = output.length;
					writeFunctionBody(output, fn, plan);
					output.insertSize(start);
				}
			}
			return;
		}
		// Each worker writes its functions one after another in a sink of its own; where each lies is kept for the copy in order.
		var sinks:Array<Null<BytesBuffer>> = [for (_ in 0...count) null],
			starts = [for (_ in 0...count) 0],
			ends = [for (_ in 0...count) 0];
		compiler.core.Parallel.forEachWith(count, threads, () -> new BytesBuffer(), (index, sink) -> {
			starts[index] = sink.length;
			var fn = functions[index];
			// A body that is bytes already is copied from there, unless its indices change.
			if (fn.encodedBody == null || plan != null)
				writeFunctionBody(sink, fn, plan);
			ends[index] = sink.length;
			sinks[index] = sink;
		}, 16);
		var total = 0;
		for (index in 0...count) {
			var held = plan == null ? functions[index].encodedBody : null;
			total += 5 + (held == null ? ends[index] - starts[index] : held.length);
		}
		output.ensure(total);
		for (index in 0...count) {
			var held = plan == null ? functions[index].encodedBody : null, sink = sinks[index];
			if (sink == null)
				throw new InternalError('Missing encoded Wasm function body at index $index');
			if (held != null) {
				writeU32(output, held.length);
				output.add(held);
			} else {
				var length = ends[index] - starts[index];
				writeU32(output, length);
				output.addBytes(sink.rawBytes(), starts[index], length);
			}
		}
	}

	/** The code-section payload for one function, excluding its length prefix; written in `scratch`, as `encode` writes. */
	public static function encodeFunctionBody(fn:WasmFunction, ?scratch:BytesBuffer, ?plan:WasmIndexPlan,
			selfFunctionIndex:Int = -1, selfSentinel:Int = -1):Bytes {
		if (fn.encodedBody != null && plan == null)
			return fn.encodedBody;
		var output = scratch ?? new BytesBuffer();
		output.reset();
		writeFunctionBody(output, fn, plan, false, selfFunctionIndex, selfSentinel);
		return output.takeBytes();
	}

	/**
	 * Writes what `encodeFunctionBody` encodes. With `constantsMasked` every `i32.const` is written as 0, so that functions which
	 * differ only in those constants are written alike. When `selfFunctionIndex >= 0`, direct self-calls (`Call(selfFunctionIndex)`)
	 * are written with `selfSentinel` so structurally identical self-recursive functions encode alike for folding.
	 */
	public static function writeFunctionBody(output:BytesBuffer, fn:WasmFunction, ?plan:WasmIndexPlan,
			constantsMasked = false, selfFunctionIndex:Int = -1, selfSentinel:Int = -1):Void {
		var held = fn.encodedBody;
		if (held != null) {
			if (plan == null)
				output.add(held);
			else
				writeRenumbered(output, fn, held, plan);
			return;
		}
		var conversionLocal = -1;
		var locals = fn.locals;
		for (instruction in fn.body)
			if (instruction == I32FromF64 || instruction == I64FromF64) {
				conversionLocal = fn.type.parameters.length + locals.length;
				locals = locals.concat([{type: F64}]);
				break;
			}
		writeLocals(output, locals, plan);
		writeInstructions(output, fn.body, plan, conversionLocal, constantsMasked, plan != null, selfFunctionIndex,
			selfSentinel);
		output.writeByte(0x0b);
	}

	/** Copies the body `held` of `fn`, but for the functions and types it names, whose indices `plan` changes. */
	static function writeRenumbered(output:BytesBuffer, fn:WasmFunction, held:Bytes, plan:WasmIndexPlan):Void {
		var references = fn.encodedReferences, copied = 0;
		if (references == null)
			throw new InternalError('The encoded Wasm function ${fn.name} does not say which indices it uses');
		for (reference in references) {
			output.addBytes(held, copied, reference.at - copied);
			writeU32(output, reference.type ? plan.typeIndex(reference.index) : plan.functionIndex(reference.index));
			copied = reference.at;
			while (held.get(copied++) & 0x80 != 0) {}
		}
		output.addBytes(held, copied, held.length - copied);
	}

	static function writeData(body:BytesBuffer, data:Array<WasmDataSegment>):Void {
		var hasPassive = data.any(segment -> segment.passive == true);
		var segments = hasPassive ? data : coalesceActiveData(data);
		writeU32(body, segments.length);
		for (segment in segments) writeDataSegment(body, segment);
	}

	/** Merges adjacent active data segments (including tiny <= 8-byte alignment gaps) to cut framing overhead. */
	static function coalesceActiveData(data:Array<WasmDataSegment>):Array<WasmDataSegment> {
		if (data.length <= 1) return data;
		var merged:Array<WasmDataSegment> = [];
		var index = 0;
		while (index < data.length) {
			var first = data[index];
			var end = first.offset + first.bytes.length;
			var last = index;
			while (last + 1 < data.length) {
				var next = data[last + 1];
				var gap = next.offset - end;
				if (gap < 0 || gap > 8) break;
				end = next.offset + next.bytes.length;
				last++;
			}
			if (last == index) {
				merged.push(first);
			} else {
				var combined = Bytes.alloc(end - first.offset);
				for (i in index...(last + 1)) {
					var seg = data[i];
					combined.blit(seg.offset - first.offset, seg.bytes, 0, seg.bytes.length);
				}
				merged.push({offset: first.offset, bytes: combined});
			}
			index = last + 1;
		}
		return merged;
	}

	/** Segment bytes excluding the data vector count and section framing. */
	public static function encodedDataSegmentLength(segment:WasmDataSegment):Int {
		var body = new BytesBuffer();
		writeDataSegment(body, segment);
		return body.length;
	}

	static function writeDataSegment(body:BytesBuffer, segment:WasmDataSegment):Void {
		if (segment.passive == true)
			body.writeByte(1);
		else {
			body.writeByte(0);
			body.writeByte(0x41);
			writeS32(body, segment.offset);
			body.writeByte(0x0b);
		}
		writeU32(body, segment.bytes.length);
		body.add(segment.bytes);
	}

	static function writeDataCount(body:BytesBuffer, count:Int):Void {
		writeU32(body, count);
	}

	static function writeTags(body:BytesBuffer, typeIndex:Int):Void {
		writeU32(body, 1);
		body.writeByte(0);
		writeU32(body, typeIndex);
	}

	static function writeName(body:BytesBuffer, name:String, module:WasmModule, plan:Null<WasmIndexPlan>):Void {
		writeString(body, "name");
		body.writeByte(1);
		var start = body.length;
		var functions = functionsOf(module, plan);
		writeU32(body, module.imports.length + functions.length);
		for (index in 0...module.imports.length) {
			writeU32(body, index);
			writeString(body, module.imports[index].name);
		}
		for (index in 0...functions.length) {
			writeU32(body, module.imports.length + index);
			writeString(body, functions[index].name);
		}
		body.insertSize(start);
	}

	/** Starts the section `id`; answers where its content starts, for `BytesBuffer.insertSize` once it is written. */
	static function beginSection(output:BytesBuffer, id:Int):Int {
		output.writeByte(id);
		return output.length;
	}

	/** The locals in runs of one type. */
	static function writeLocals(output:BytesBuffer, locals:Array<WasmLocal>, plan:Null<WasmIndexPlan>):Void {
		var runs = 0;
		for (index in 0...locals.length)
			if (startsRun(locals, index))
				runs++;
		writeU32(output, runs);
		var index = 0;
		while (index < locals.length) {
			var end = index + 1;
			while (end < locals.length && !startsRun(locals, end))
				end++;
			writeU32(output, end - index);
			writeValueType(output, locals[index].type, plan);
			index = end;
		}
	}

	static inline function startsRun(locals:Array<WasmLocal>, index:Int):Bool
		return index == 0 || !WasmTypeEquality.valueTypes(locals[index - 1].type, locals[index].type);

	static function writeTypes(output:BytesBuffer, types:Array<WasmValueType>, plan:Null<WasmIndexPlan>):Void {
		writeU32(output, types.length);
		for (type in types)
			writeValueType(output, type, plan);
	}

	static function writeInstructions(output:BytesBuffer, instructions:Array<WasmInstruction>,
			?plan:WasmIndexPlan, conversionLocal:Int = -1, constantsMasked = false, shortConstants = false,
			selfFunctionIndex:Int = -1, selfSentinel:Int = -1):Void {
		// How many control frames are open, and how many were at the outermost open loop, whose constants are left whole: an engine's
		// baseline tier converts a short one each time round.
		var depth = 0, loopDepth = -1;
		var position = 0;
		while (position < instructions.length) {
			var instruction = instructions[position++];
			// An integer comparison that only feeds `i32.eqz` is the opposite comparison, one byte shorter. Floating point
			// comparisons have no opposite: both are false for a NaN.
			if (position < instructions.length && instructions[position] == I32Eqz) {
				var opposite = oppositeComparison(instruction);
				if (opposite >= 0) {
					output.writeByte(opposite);
					position++;
					continue;
				}
			}
			if (shortConstants)
				switch instruction {
					case Loop(_):
						if (loopDepth < 0)
							loopDepth = depth;
						depth++;
					case Block(_) | If(_) | Try(_) | TryTable(_, _): depth++;
					case End:
						if (--depth == loopDepth)
							loopDepth = -1;
					default:
				}
			switch instruction {
				case Unreachable:
					output.writeByte(0x00);
				case Nop:
					output.writeByte(0x01);
				case Block(result):
					output.writeByte(0x02);
					writeBlockType(output, result, plan);
				case Loop(result):
					output.writeByte(0x03);
					writeBlockType(output, result, plan);
				case Try(result):
					output.writeByte(0x06);
					writeBlockType(output, result, plan);
				case TryTable(result, catches):
					output.writeByte(0x1f);
					writeBlockType(output, result, plan);
					writeU32(output, catches.length);
					for (clause in catches)
						switch clause {
							case Tag(tag, label):
								output.writeByte(0x00);
								writeU32(output, tag);
								writeU32(output, label);
							case CatchAll(label):
								output.writeByte(0x02);
								writeU32(output, label);
						}
				case If(result):
					output.writeByte(0x04);
					writeBlockType(output, result, plan);
				case Else:
					output.writeByte(0x05);
				case Catch(tag):
					output.writeByte(0x07);
					writeU32(output, tag);
				case End:
					output.writeByte(0x0b);
				case Br(depth):
					output.writeByte(0x0c);
					writeU32(output, depth);
				case BrIf(depth):
					output.writeByte(0x0d);
					writeU32(output, depth);
				case BrTable(targets, defaultDepth):
					output.writeByte(0x0e);
					writeU32(output, targets.length);
					for (target in targets)
						writeU32(output, target);
					writeU32(output, defaultDepth);
				case Return:
					output.writeByte(0x0f);
				case Throw(tag):
					output.writeByte(0x08);
					writeU32(output, tag);
				case Call(index):
					output.writeByte(0x10);
					var target = selfFunctionIndex >= 0 && index == selfFunctionIndex ? selfSentinel : functionOf(index,
						plan);
					writeU32(output, target);
				case CallIndirect(typeIndex):
					output.writeByte(0x11);
					writeU32(output, typeOf(typeIndex, plan));
					output.writeByte(0);
				case MemoryCopy:
					output.writeByte(0xfc);
					writeU32(output, 10);
					writeU32(output, 0);
					writeU32(output, 0);
				case MemoryInit(dataIndex):
					output.writeByte(0xfc);
					writeU32(output, 8);
					writeU32(output, dataIndex);
					writeU32(output, 0);
				case DataDrop(dataIndex):
					output.writeByte(0xfc);
					writeU32(output, 9);
					writeU32(output, dataIndex);
				case MemoryFill:
					output.writeByte(0xfc);
					writeU32(output, 11);
					writeU32(output, 0);
				case MemorySize:
					output.writeByte(0x3f);
					output.writeByte(0);
				case MemoryGrow:
					output.writeByte(0x40);
					output.writeByte(0);
				case Drop:
					output.writeByte(0x1a);
				case LocalGet(index):
					output.writeByte(0x20);
					writeU32(output, index);
				case LocalSet(index):
					output.writeByte(0x21);
					writeU32(output, index);
				case LocalTee(index):
					output.writeByte(0x22);
					writeU32(output, index);
				case GlobalGet(index):
					output.writeByte(0x23);
					writeU32(output, index);
				case GlobalSet(index):
					output.writeByte(0x24);
					writeU32(output, index);
				case I32Load(offset):
					output.writeByte(0x28);
					writeU32(output, 2);
					writeU32(output, offset);
				case I32Load8S(offset):
					output.writeByte(0x2c);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Load8U(offset):
					output.writeByte(0x2d);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Load16S(offset):
					output.writeByte(0x2e);
					writeU32(output, 1);
					writeU32(output, offset);
				case I32Load16U(offset):
					output.writeByte(0x2f);
					writeU32(output, 1);
					writeU32(output, offset);
				case I32Store(offset), I32ScalarStore(offset):
					output.writeByte(0x36);
					writeU32(output, 2);
					writeU32(output, offset);
				case I32Store8(offset):
					output.writeByte(0x3a);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Store16(offset):
					output.writeByte(0x3b);
					writeU32(output, 1);
					writeU32(output, offset);
				case I64Load(offset):
					output.writeByte(0x29);
					writeU32(output, 3);
					writeU32(output, offset);
				case I64Store(offset), I64ScalarStore(offset):
					output.writeByte(0x37);
					writeU32(output, 3);
					writeU32(output, offset);
				case F32Load(offset):
					output.writeByte(0x2a);
					writeU32(output, 2);
					writeU32(output, offset);
				case F32Store(offset):
					output.writeByte(0x38);
					writeU32(output, 2);
					writeU32(output, offset);
				case F64Load(offset):
					output.writeByte(0x2b);
					writeU32(output, 3);
					writeU32(output, offset);
				case F64Store(offset):
					output.writeByte(0x39);
					writeU32(output, 3);
					writeU32(output, offset);
				case I32Const(value):
					output.writeByte(0x41);
					writeS32(output, constantsMasked ? 0 : value);
				case I64Const(value):
					output.writeByte(0x42);
					writeS64(output, value);
				case F32Const(value):
					output.writeByte(0x43);
					output.addFloat(value);
				case F64Const(value) if (shortConstants && loopDepth < 0 && isShortInteger(value)):
					output.writeByte(0x41);
					writeS32(output, Math.trunc(value));
					output.writeByte(0xb7);
				case F64Const(value):
					output.writeByte(0x44);
					output.writeDouble(value);
				case I32Add:
					output.writeByte(0x6a);
				case I32Sub:
					output.writeByte(0x6b);
				case I32Mul:
					output.writeByte(0x6c);
				case I32DivS:
					output.writeByte(0x6d);
				case I32RemS:
					output.writeByte(0x6f);
				case I32DivU:
					output.writeByte(0x6e);
				case I32RemU:
					output.writeByte(0x70);
				case I32LtU:
					output.writeByte(0x49);
				case I32LeU:
					output.writeByte(0x4d);
				case I64DivU:
					output.writeByte(0x80);
				case I64RemU:
					output.writeByte(0x82);
				case I64LeU:
					output.writeByte(0x58);
				case F64ConvertI32U:
					output.writeByte(0xb8);
				case F64ConvertI64U:
					output.writeByte(0xba);
				case I32And:
					output.writeByte(0x71);
				case I32Xor:
					output.writeByte(0x73);
				case I32Or:
					output.writeByte(0x72);
				case I32Shl:
					output.writeByte(0x74);
				case I32ShrS:
					output.writeByte(0x75);
				case I32ShrU:
					output.writeByte(0x76);
				case I32Eqz:
					output.writeByte(0x45);
				case I32Eq:
					output.writeByte(0x46);
				case I32LtS:
					output.writeByte(0x48);
				case I32LeS:
					output.writeByte(0x4c);
				case I64Add:
					output.writeByte(0x7c);
				case I64Sub:
					output.writeByte(0x7d);
				case I64Mul:
					output.writeByte(0x7e);
				case I64DivS:
					output.writeByte(0x7f);
				case I64RemS:
					output.writeByte(0x81);
				case I64And:
					output.writeByte(0x83);
				case I64Xor:
					output.writeByte(0x85);
				case I64Or:
					output.writeByte(0x84);
				case I64Shl:
					output.writeByte(0x86);
				case I64ShrS:
					output.writeByte(0x87);
				case I64ShrU:
					output.writeByte(0x88);
				case I64Eqz:
					output.writeByte(0x50);
				case I64Eq:
					output.writeByte(0x51);
				case I64LtS:
					output.writeByte(0x53);
				case I64LtU:
					output.writeByte(0x54);
				case I64LeS:
					output.writeByte(0x57);
				case F32Add:
					output.writeByte(0x92);
				case F32Sub:
					output.writeByte(0x93);
				case F32Mul:
					output.writeByte(0x94);
				case F32Abs:
					output.writeByte(0x8b);
				case F32Ceil:
					output.writeByte(0x8d);
				case F32Floor:
					output.writeByte(0x8e);
				case F32Trunc:
					output.writeByte(0x8f);
				case F32Nearest:
					output.writeByte(0x90);
				case F32Sqrt:
					output.writeByte(0x91);
				case F32Div:
					output.writeByte(0x95);
				case F64Add:
					output.writeByte(0xa0);
				case F64Sub:
					output.writeByte(0xa1);
				case F64Mul:
					output.writeByte(0xa2);
				case F64Div:
					output.writeByte(0xa3);
				case F64Ceil:
					output.writeByte(0x9b);
				case F64Floor:
					output.writeByte(0x9c);
				case F64Trunc:
					output.writeByte(0x9d);
				case F64Nearest:
					output.writeByte(0x9e);
				case F64Sqrt:
					output.writeByte(0x9f);
				case F64Abs:
					output.writeByte(0x99);
				case Select:
					output.writeByte(0x1b);
				case SelectTyped(type):
					output.writeByte(0x1c);
					writeU32(output, 1);
					writeValueType(output, type, plan);
				case F64Min:
					output.writeByte(0xa4);
				case F64Max:
					output.writeByte(0xa5);
				case F32Eq:
					output.writeByte(0x5b);
				case F32Lt:
					output.writeByte(0x5d);
				case F32Le:
					output.writeByte(0x5f);
				case F64Eq:
					output.writeByte(0x61);
				case F64Lt:
					output.writeByte(0x63);
				case F64Le:
					output.writeByte(0x65);
				case F64ConvertI32S:
					output.writeByte(0xb7);
				case F64ConvertI64S:
					output.writeByte(0xb9);
				case I64ExtendI32S:
					output.writeByte(0xac);
				case I64ExtendI32U:
					output.writeByte(0xad);
				case F64PromoteF32:
					output.writeByte(0xbb);
				case F32DemoteF64:
					output.writeByte(0xb6);
				case I32WrapI64:
					output.writeByte(0xa7);
				case I32FromF64, I64FromF64:
					writeSignedTruncation(output, conversionLocal, instruction == I64FromF64);
				case I32ReinterpretF32:
					output.writeByte(0xbc);
				case F32ReinterpretI32:
					output.writeByte(0xbe);
				case I64ReinterpretF64:
					output.writeByte(0xbd);
				case F64ReinterpretI64:
					output.writeByte(0xbf);
				case RefNull(heapType):
					output.writeByte(0xd0);
					writeHeapType(output, heapType, plan);
				case RefIsNull:
					output.writeByte(0xd1);
				case RefEq:
					output.writeByte(0xd3);
				case RefTest(type):
					output.writeByte(0xfb);
					writeU32(output, type.nullable ? 21 : 20);
					writeHeapType(output, type.heap, plan);
				case RefCast(type):
					output.writeByte(0xfb);
					writeU32(output, type.nullable ? 23 : 22);
					writeHeapType(output, type.heap, plan);
				case StructNew(typeIndex):
					writeGcOpcode(output, 0, typeOf(typeIndex, plan));
				case StructNewDefault(typeIndex):
					writeGcOpcode(output, 1, typeOf(typeIndex, plan));
				case StructGet(typeIndex, fieldIndex):
					writeGcOpcode(output, 2, typeOf(typeIndex, plan));
					writeU32(output, fieldIndex);
				case StructGetSigned(typeIndex, fieldIndex):
					writeGcOpcode(output, 3, typeOf(typeIndex, plan));
					writeU32(output, fieldIndex);
				case StructGetUnsigned(typeIndex, fieldIndex):
					writeGcOpcode(output, 4, typeOf(typeIndex, plan));
					writeU32(output, fieldIndex);
				case StructSet(typeIndex, fieldIndex):
					writeGcOpcode(output, 5, typeOf(typeIndex, plan));
					writeU32(output, fieldIndex);
				case ArrayNew(typeIndex):
					writeGcOpcode(output, 6, typeOf(typeIndex, plan));
				case ArrayNewDefault(typeIndex):
					writeGcOpcode(output, 7, typeOf(typeIndex, plan));
				case ArrayNewData(typeIndex, dataIndex):
					writeGcOpcode(output, 9, typeOf(typeIndex, plan));
					writeU32(output, dataIndex);
				case ArrayGet(typeIndex):
					writeGcOpcode(output, 11, typeOf(typeIndex, plan));
				case ArrayGetSigned(typeIndex):
					writeGcOpcode(output, 12, typeOf(typeIndex, plan));
				case ArrayGetUnsigned(typeIndex):
					writeGcOpcode(output, 13, typeOf(typeIndex, plan));
				case ArraySet(typeIndex):
					writeGcOpcode(output, 14, typeOf(typeIndex, plan));
				case ArrayLen:
					output.writeByte(0xfb);
					writeU32(output, 15);
				case ArrayCopy(destinationTypeIndex, sourceTypeIndex):
					output.writeByte(0xfb);
					writeU32(output, 17);
					writeU32(output, typeOf(destinationTypeIndex, plan));
					writeU32(output, typeOf(sourceTypeIndex, plan));
				case ArrayFill(typeIndex):
					writeGcOpcode(output, 16, typeOf(typeIndex, plan));
			}
		}
	}

	/** Whether `value` is an integer that an `i32.const` and a conversion give in fewer bytes than an `f64.const`; -0.0 is not one. */
	/** The opcode of the integer comparison that holds exactly when `instruction`'s does not, or -1 for any other instruction. */
	static function oppositeComparison(instruction:WasmInstruction):Int
		return switch instruction {
			case I32Eq: 0x47; // i32.ne
			case I32LtS: 0x4e; // i32.ge_s
			case I32LtU: 0x4f; // i32.ge_u
			case I32LeS: 0x4a; // i32.gt_s
			case I32LeU: 0x4b; // i32.gt_u
			case I64Eq: 0x52; // i64.ne
			case I64LtS: 0x59; // i64.ge_s
			case I64LtU: 0x5a; // i64.ge_u
			case I64LeS: 0x55; // i64.gt_s
			case I64LeU: 0x56; // i64.gt_u
			default: -1;
		};

	static function isShortInteger(value:Float):Bool
		return value > -134217728.0 && value < 134217728.0 && Math.trunc(value) == value
			&& (value != 0 || 1 / value > 0);

	static function writeSignedTruncation(output:BytesBuffer, local:Int, wide:Bool):Void {
		if (local < 0) throw new InternalError("Signed float truncation requires a function local");
		var limit = wide ? 9223372036854775808.0 : 2147483648.0;
		// Negative overflow already saturates to the desired minimum. The ordered comparison also rejects NaN.
		writeInstructions(output, [LocalTee(local), F64Const(-limit), LocalGet(local), F64Const(limit), F64Lt]);
		output.writeByte(0x1b); // select
		output.writeByte(0xfc);
		writeU32(output, wide ? 6 : 2);
	}

	static function writeGcOpcode(output:BytesBuffer, subopcode:Int, typeIndex:Int):Void {
		output.writeByte(0xfb);
		writeU32(output, subopcode);
		writeU32(output, typeIndex);
	}

	static function writeBlockType(output:BytesBuffer, type:Null<WasmValueType>, plan:Null<WasmIndexPlan>):Void {
		if (type == null)
			output.writeByte(0x40);
		else
			writeValueType(output, type, plan);
	}

	static function writeValueType(output:BytesBuffer, type:WasmValueType, plan:Null<WasmIndexPlan>):Void {
		switch type {
			case I32:
				output.writeByte(0x7f);
			case I64:
				output.writeByte(0x7e);
			case F32:
				output.writeByte(0x7d);
			case F64:
				output.writeByte(0x7c);
			case Ref(refType):
				writeRefType(output, refType, plan);
		}
	}

	static function writeRefType(output:BytesBuffer, type:WasmRefType, plan:Null<WasmIndexPlan>):Void {
		if (type.nullable) {
			switch type.heap {
				case Any, Eq, I31, Struct, Array, Func, Extern, None, NoExtern, NoFunc, Exn, NoExn:
					writeHeapType(output, type.heap, plan);
				default:
					output.writeByte(0x63);
					writeHeapType(output, type.heap, plan);
			}
		} else {
			output.writeByte(0x64);
			writeHeapType(output, type.heap, plan);
		}
	}

	static function writeHeapType(output:BytesBuffer, type:WasmHeapType, plan:Null<WasmIndexPlan>):Void {
		switch type {
			case Any:
				output.writeByte(0x6e);
			case Eq:
				output.writeByte(0x6d);
			case I31:
				output.writeByte(0x6c);
			case Struct:
				output.writeByte(0x6b);
			case Array:
				output.writeByte(0x6a);
			case Func:
				output.writeByte(0x70);
			case Extern:
				output.writeByte(0x6f);
			case None:
				output.writeByte(0x71);
			case NoExtern:
				output.writeByte(0x72);
			case NoFunc:
				output.writeByte(0x73);
			case Exn:
				output.writeByte(0x69);
			case NoExn:
				output.writeByte(0x74);
			case Type(index):
				writeS32(output, typeOf(index, plan));
		}
	}

	static function writeString(output:BytesBuffer, value:String):Void {
		writeU32(output, value.byteLength());
		output.writeUtf8(value);
	}

	static inline function writeU32(output:BytesBuffer, value:Int):Void
		output.writeVarUInt(value);

	static inline function writeS32(output:BytesBuffer, value:Int):Void
		output.writeVarInt(value);

	/** `value` as a signed LEB128, seven bits a byte from the lowest, until the rest is the sign of the last byte written. */
	static function writeS64(output:BytesBuffer, value:Int64):Void {
		var zero = std.Int64.ofInt(0), minusOne = std.Int64.ofInt(-1);
		while (true) {
			var byte = std.Int64.toInt(value) & 0x7f;
			value = std.Int64.shr(value, 7);
			var last = (std.Int64.compare(value, zero) == 0 && byte & 0x40 == 0)
				|| (std.Int64.compare(value, minusOne) == 0 && byte & 0x40 != 0);
			output.writeByte(last ? byte : byte | 0x80);
			if (last)
				return;
		}
	}
}
