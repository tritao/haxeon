package compiler.backend.wasm;

import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.ir.IrValueId;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmRepresentation.WasmValueRepresentation;
import compiler.core.InternalError;
import compiler.ir.Ir.IrType;

private typedef WasmInterval = {
	final valueId:Int;
	final type:WasmValueType;
	final start:Int;
	final end:Int;
}

private typedef WasmLocalInterval = {
	final local:Int;
	var end:Int;
	final type:WasmValueType;
}

/** First value-placement pass: stable SSA values become coalescible Wasm locals. */
class WasmValuePlacement {
	public final values:Map<Int, Int> = [];
	public final locals:Array<WasmLocal> = [];

	final representation:WasmValueRepresentation;

	var nextLocal:Int;

	public function new(body:IrBody, representation:WasmValueRepresentation) {
		this.representation = representation;
		var intervals:Array<WasmInterval> = [], starts:Map<Int, Int> = [], ends:Map<Int, Int> = [], position = 0;
		var uses:Map<Int, Int> = [];
		for (index in 0...body.argumentCount())
			values.set(body.argument(index), index);
		nextLocal = body.argumentCount();
		// Linear intervals cannot represent values that remain live across CFG
		// edges or phi operands. Keep blockful functions uncoalesced until a
		// CFG-aware interference analysis can prove those values do not overlap.
		if (body.blockCount() > 1) {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var output = body.output(row);
					if (output.exists() && !body.valueType(output).match(Void) && !values.exists(output)) {
						values.set(output, nextLocal++);
						locals.push({type: representation.valueType(body.valueType(output))});
					}
					row = body.nextRow(row);
				}
			}
			return;
		}
		for (index in 0...body.argumentCount()) {
			starts.set(body.argument(index), 0);
			ends.set(body.argument(index), 0);
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				// A phi's inputs end where it is, whatever their type; another row's end there unless they are Void.
				var phi = body.opcode(row) == IrOpcode.Phi;
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index), type = body.valueType(input);
					uses.set(input, (uses.get(input) ?? 0) + 1);
					if (phi || WasmTarget.isReference(type) || !type.match(Void))
						ends.set(input, position);
				}
				var output = body.output(row);
				if (output.exists() && !body.valueType(output).match(Void) && !starts.exists(output)) {
					starts.set(output, position);
					ends.set(output, position);
				}
				position++;
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists() && !body.valueType(output).match(Void) && starts.exists(output))
					intervals.push({
						valueId: output,
						type: representation.valueType(body.valueType(output)),
						start: requiredPosition(starts, output),
						end: requiredPosition(ends, output)
					});
				row = body.nextRow(row);
			}
		}
		intervals.sort((left, right) -> left.start == right.start
			? left.valueId - right.valueId : left.start - right.start);
		var active:Array<WasmLocalInterval> = [];
		for (interval in intervals) {
			var reusable:Null<WasmLocalInterval> = null;
			// An integer read once keeps a slot to itself, so that `WasmOptimizer` can leave it on the stack at its read, which it does
			// for a local written once; `WasmLocalCoalescing` shares the slots left after that. References share here, as above.
			var single = uses.get(interval.valueId) == 1
				&& body.valueType(IrValueId.of(interval.valueId)).match(I32 | Bool);
			for (candidate in active)
				if (!single && candidate.end < interval.start
					&& WasmTypeEquality.valueTypes(candidate.type, interval.type)
					&& (reusable == null || candidate.end < reusable.end))
					reusable = candidate;
			var local:Int;
			if (reusable != null) {
				local = reusable.local;
				reusable.end = interval.end;
			} else {
				local = nextLocal++;
				locals.push({type: interval.type});
				if (!single)
					active.push({local: local, end: interval.end, type: interval.type});
			}
			values.set(interval.valueId, local);
		}
	}

	public function allocate(type:WasmValueType):Int {
		var result = nextLocal++;
		locals.push({type: type});
		return result;
	}

	public function local(valueId:Int):Int {
		if (!values.exists(valueId))
			throw new InternalError('Wasm value $valueId has no placement');
		return requiredPosition(values, valueId);
	}

	static function requiredPosition(values:Map<Int, Int>, valueId:Int):Int {
		var position = values.get(valueId);
		if (position == null)
			throw new InternalError('Missing Wasm value placement for $valueId');
		return position;
	}

}
