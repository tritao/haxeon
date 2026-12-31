package compiler.backend.wasm.linear;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.codec.IrTypeCodec;
import std.bytes.Bytes;
import std.bytes.BytesWriter;

typedef WasmSafepoint = {
	final block:Int;
	final instruction:Int;
	final liveReferences:Array<Int>;
}

typedef WasmAnalysisVisitor = (IrFunction, Array<WasmSafepoint>) -> Void;

/**
 * Computes precise managed-reference roots from SSA liveness at safepoints. What a handler reads is live all through its try, in
 * every block the handler is active in: an exception enters it from any call there.
 */
class WasmGcRoots {
	public static inline final SECTION_VERSION:Int = 1;

	public static function analyze(fn:IrFunction, ?program:IrProgram):Array<WasmSafepoint>
		return analyzeWithFields(fn.encodedBody(), allocatingFields(program), false, null);

	/**
	 * The references live before each row but the terminator, by block id and instruction index. A runtime check can fail in
	 * any row that is no safepoint, and raising allocates: a row under a handler roots these on its failing path.
	 */
	public static function liveBeforeRows(body:IrBody):Map<Int, Map<Int, Array<Int>>> {
		var result:Map<Int, Map<Int, Array<Int>>> = [];
		for (point in analyzeWithFields(body, [], true, null)) {
			var block = result.get(point.block);
			if (block == null)
				result.set(point.block, block = []);
			block.set(point.instruction, point.liveReferences);
		}
		return result;
	}

	static function analyzeWithFields(body:IrBody, fields:Map<String, Bool>, everyRow:Bool,
			quiet:Null<SymbolMap<Bool>>):Array<WasmSafepoint> {
		var graph = new IrBodyGraph().reset(body, true),
			referenceIds:Array<Int> = [],
			seenReferences:Map<Int, Bool> = [];
		for (index in 0...body.argumentCount())
			addReferenceId(referenceIds, seenReferences, body, body.argument(index));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					addReferenceId(referenceIds, seenReferences, body, output);
				row = body.nextRow(row);
			}
		}
		referenceIds.sort((left, right) -> left - right);
		var referenceIndices:Map<Int, Int> = [];
		for (index in 0...referenceIds.length)
			referenceIndices.set(referenceIds[index], index);
		var wordCount = (referenceIds.length + 31) >> 5,
			liveIn:Map<Int, Array<Int>> = [],
			liveOut:Map<Int, Array<Int>> = [];
		for (id in graph.order) {
			liveIn.set(id, emptyBitSet(wordCount));
			liveOut.set(id, emptyBitSet(wordCount));
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (position in 0...graph.order.length) {
				var id = graph.order[graph.order.length - 1 - position],
					out = emptyBitSet(wordCount);
				for (edge in 0...graph.successorCount(id)) {
					var successor = graph.successor(id, edge);
					unionBitsInto(out, requireBitSet(liveIn, successor));
					addPhiEdgeReferences(out, body, graph.indexOf(successor), id, referenceIndices);
				}
				var current = out.copy(), block = graph.indexOf(id), row = body.lastRow(block);
				// Backwards over the block, the terminator first: an output stops being live above its row, and an operand
				// that is a reference is live there.
				while (row >= 0) {
					transfer(current, body, row, referenceIndices);
					row = body.previousRow(row);
				}
				if (!sameBitSet(out, requireBitSet(liveOut, id)) || !sameBitSet(current, requireBitSet(liveIn, id))) {
					liveOut.set(id, out);
					liveIn.set(id, current);
					changed = true;
				}
			}
		}
		var result:Array<WasmSafepoint> = [];
		for (id in graph.order) {
			var block = graph.indexOf(id),
				current = requireBitSet(liveOut, id).copy(),
				terminator = body.terminatorRow(block),
				count = 0,
				row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				count++;
				row = body.nextRow(row);
			}
			if (terminator >= 0)
				transfer(current, body, terminator, referenceIndices);
			var index = count;
			row = terminator >= 0 ? body.previousRow(terminator) : body.lastRow(block);
			while (row >= 0) {
				index--;
				transfer(current, body, row, referenceIndices);
				if (everyRow || isSafepoint(body, row, fields) && !isQuietCall(body, row, quiet))
					result.push({block: id, instruction: index,
						liveReferences: liveReferenceIds(current, referenceIds)});
				row = body.previousRow(row);
			}
		}
		result.sort((left, right) -> left.block == right.block
			? left.instruction - right.instruction : left.block - right.block);
		return result;
	}

	/**
	 * Row `row` taken back across in `current`: its output (a reference) is not live before it, its reference operands are. A
	 * phi's inputs are live on their edges only (`addPhiEdgeReferences`).
	 */
	static function transfer(current:Array<Int>, body:IrBody, row:Int, indices:Map<Int, Int>):Void {
		var output = body.output(row);
		if (output.exists() && WasmTarget.isReference(body.valueType(output)))
			clearBit(current, requiredIndex(indices, output));
		if (body.opcode(row) == IrOpcode.Phi)
			return;
		for (index in 0...body.operandCount(row)) {
			var input = body.operand(row, index);
			if (WasmTarget.isReference(body.valueType(input)))
				setBit(current, requiredIndex(indices, input));
		}
	}

	/** Stable root metadata consumed by a future precise Wasm collector. */
	public static function encode(program:IrProgram):Bytes
		return encodeAndVisit(program);

	/** Encodes root metadata and lets the caller consume each function analysis before moving on. */
	public static function encodeAndVisit(program:IrProgram, ?visit:WasmAnalysisVisitor, ?quiet:SymbolMap<Bool>):Bytes {
		var fields = allocatingFields(program), output = new BytesWriter();
		output.writeString("HGR");
		output.writeUInt8(SECTION_VERSION);
		output.writeInt32(program.functions.length);
		for (fn in program.functions) {
			IrTypeCodec.writeString(output, fn.name);
			var points = analyzeWithFields(fn.encodedBody(), fields, false, quiet);
			output.writeInt32(points.length);
			for (point in points) {
				output.writeInt32(point.block);
				output.writeInt32(point.instruction);
				output.writeInt32(point.liveReferences.length);
				for (value in point.liveReferences)
					output.writeInt32(value);
			}
			if (visit != null)
				visit(fn, points);
		}
		return output.toBytes();
	}

	/**
	 * The functions that cannot collect and return, by symbol id: every row that could is a call of another of them, so
	 * calling one is no safepoint and it needs no root frame. A failing check still raises, which allocates, but then
	 * nothing of a function without a handler is read again. `excluded` names functions whose bodies are not their IR's.
	 *
	 * Recursion is quiet unless some function of the cycle does something else that collects, so this starts from every
	 * function and takes out those that do, then their callers. Only for modules whose functions are never replaced.
	 */
	public static function nonCollecting(program:IrProgram, excluded:Array<String>):SymbolMap<Bool> {
		var fields = allocatingFields(program),
			quiet = new SymbolMap<Bool>();
		for (fn in program.functions)
			if (excluded.indexOf(fn.name) < 0)
				quiet.set(fn.symbol.symbolId(), true);
		var callers = new SymbolMap<Array<SymbolId>>(),
			collecting:Array<SymbolId> = [];
		for (fn in program.functions) {
			var id = fn.symbol.symbolId(),
				body = fn.encodedBody();
			if (!quiet.exists(id))
				continue;
			var block = 0,
				allocates = false;
			while (!allocates && block < body.blockCount()) {
				var row = body.firstRow(block++);
				while (!allocates && row >= 0) {
					if (isSafepoint(body, row, fields) && !isQuietCall(body, row, quiet))
						allocates = true;
					else if (body.opcode(row) == IrOpcode.Call && quiet.exists(body.symbol(row).symbolId())) {
						var callee = body.symbol(row).symbolId(),
							known = callers.get(callee);
						if (known == null)
							callers.set(callee, known = []);
						known.push(id);
					}
					row = body.nextRow(row);
				}
			}
			if (allocates)
				collecting.push(id);
		}
		while (collecting.length > 0) {
			var id = collecting[collecting.length - 1];
			collecting.truncate(collecting.length - 1);
			if (!quiet.remove(id))
				continue;
			var known = callers.get(id);
			if (known != null)
				for (caller in known)
					collecting.push(caller);
		}
		return quiet;
	}

	/** Whether `row` calls what cannot collect: a function of `quiet`, or a receiver check, which only raises. */
	static function isQuietCall(body:IrBody, row:Int, quiet:Null<SymbolMap<Bool>>):Bool
		return quiet != null && body.opcode(row) == IrOpcode.Call
			&& (quiet.exists(body.symbol(row).symbolId()) || body.symbol(row).intrinsic() == IrIntrinsic.ReceiverCheck);

	/** Inline-record reads allocate an owning view; live copies must remain rooted there. */
	static function allocatingFields(program:Null<IrProgram>):Map<String, Bool> {
		var result:Map<String, Bool> = [];
		if (program != null)
			for (object in program.objects)
				for (field in object.fields)
					if (field.nativeLayout != null && field.nativeLayout.inlineRecord)
						result.set(object.name + "." + field.name, true);
		return result;
	}

	// ValueInit is pure in IR, but a surviving non-scalar value can allocate when lowered.
	static function isSafepoint(body:IrBody, row:Int, fields:Map<String, Bool>):Bool
		return switch body.opcode(row) {
			case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.CallClosure, IrOpcode.MethodCall, IrOpcode.NewObject,
				IrOpcode.ValueInit, IrOpcode.InstanceClosure, IrOpcode.IteratorNew, IrOpcode.BeginTry: true;
			case IrOpcode.MakeEnum: !body.valueType(body.output(row)).match(EnumTag(_));
			case IrOpcode.FieldGet:
				switch body.valueType(body.operand(row, 0)) {
					case Obj(typeNameSym): var typeName = typeNameSym.name();
						fields.exists(typeName + "." + body.symbol(row).name);
					default: false;
				};
			case IrOpcode.ToDyn: WasmTarget.linearBoxSize(body.valueType(body.operand(row, 0))) > 0;
			// An iterator read as Dynamic boxes the element it takes from number storage (`__array_get_any`).
			case IrOpcode.IteratorNext: body.valueType(body.output(row)).match(Dyn | Structure(_));
			// A cast to a function type may allocate an adapter closure (WasmLinearClosureAdapters).
			case IrOpcode.SafeCast: body.valueType(body.output(row)).match(Function(_, _));
			default: false;
		};

	static function addReferenceId(ids:Array<Int>, seen:Map<Int, Bool>, body:IrBody, value:IrValueId):Void {
		if (WasmTarget.isReference(body.valueType(value)) && !seen.exists(value)) {
			seen.set(value, true);
			ids.push(value);
		}
	}

	/** The references the phis of block `block` (an index) take from `predecessor` (an id). */
	static function addPhiEdgeReferences(set:Array<Int>, body:IrBody, block:Int, predecessor:Int,
			indices:Map<Int, Int>):Void {
		var row = body.firstRow(block);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.Phi)
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index);
					if (body.auxInt(row, index) == predecessor && WasmTarget.isReference(body.valueType(input)))
						setBit(set, requiredIndex(indices, input));
				}
			row = body.nextRow(row);
		}
	}

	static function emptyBitSet(wordCount:Int):Array<Int>
		return [for (_ in 0...wordCount) 0];

	static function unionBitsInto(target:Array<Int>, source:Array<Int>):Void
		for (index in 0...target.length)
			target[index] |= source[index];

	static function sameBitSet(left:Array<Int>, right:Array<Int>):Bool {
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static inline function setBit(set:Array<Int>, index:Int):Void
		set[index >> 5] |= 1 << (index & 31);

	static inline function clearBit(set:Array<Int>, index:Int):Void
		set[index >> 5] &= ~(1 << (index & 31));

	static inline function hasBit(set:Array<Int>, index:Int):Bool
		return set[index >> 5] & (1 << (index & 31)) != 0;

	static function liveReferenceIds(set:Array<Int>, ids:Array<Int>):Array<Int> {
		var result = [];
		for (index in 0...ids.length)
			if (hasBit(set, index))
				result.push(ids[index]);
		return result;
	}

	static function requireBitSet(sets:Map<Int, Array<Int>>, blockId:Int):Array<Int> {
		var bits = sets.get(blockId);
		if (bits == null)
			throw new InternalError('Missing Wasm GC-root bitset for block $blockId');
		return bits;
	}

	static function requiredIndex(indices:Map<Int, Int>, valueId:Int):Int {
		var index = indices.get(valueId);
		if (index == null)
			throw new InternalError('Missing Wasm GC-root index for value $valueId');
		return index;
	}
}
