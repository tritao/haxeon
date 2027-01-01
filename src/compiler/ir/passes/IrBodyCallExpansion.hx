package compiler.ir.passes;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.pipeline.TargetProfile.InlineRecords;

/**
 * Inlining one call of a body in place, by the rows of a straight-line callee (`splice`) or by a copy of a branching one
 * (`expand`), and binding a callee's parameters to a call's operands: the inliner's, which value constructors share. One serves
 * many calls, in the functions one worker inlines into; its tables are reused.
 *
 * The rows it copies take the callee's name and the call's position into their positions (`IrPosition.inlinedInto`), and the
 * callee's variables go into the caller's body as inline bindings, which is what a debugger shows as the callee's frame (ADR
 * 0026, decision 4), each only as the target's `InlineRecords` asks. A callee that is a template of a pass's own making is no
 * function of the program and records neither (`Unrecorded`).
 */
class IrBodyCallExpansion {
	/** The tables of one expansion: by callee value id its value here, by callee block id its block id here. */
	final calleeValues:Array<Int> = [];

	final calleeBlocks:Array<Int> = [];

	/** The rows an inlined call puts before the callee's: its receiver check and upcasts; and a spliced callee's own. */
	final madeRows:Array<Int> = [];

	final successorIds:Array<Int> = [];
	final returnedValues:Array<Int> = [];
	final returnedBlocks:Array<Int> = [];

	/** Single-entry cache for `copyRow`'s `inlinedInto` within one expansion, plus cached `"inline-variable"` base position. */
	var lastSourcePos = -1;

	var lastMappedPos = -1;
	var inlineVariableBasePos = -1;

	public function new() {}

	/** Gives the callee row's output, when it has one, a new value of the caller. */
	public static inline function defineCalleeValue(body:IrBody, callee:IrBody, row:Int, values:Array<Int>):Void {
		var out = callee.output(row);
		if (out.exists())
			values[out] = body.newValue(callee.valueName(out), callee.valueTypeId(out));
	}

	public static function calleeValue(values:Array<Int>, value:IrValueId):IrValueId {
		var mapped = (value:Int) < values.length ? values[value] : -1;
		if (mapped < 0)
			throw new InternalError("Inliner found an undefined callee value");
		return IrValueId.of(mapped);
	}

	/**
	 * Binds the callee's parameters to the call's operands (resolved through the aliases when `resolved`). A call passes an
	 * object of a subclass where its parameter takes the base class; inlined, that value is upcast first (a row made in `rows`),
	 * so the body keeps the types it was verified with.
	 */
	public function bindArgumentValues(body:IrBody, call:Int, callee:IrBody, values:Array<Int>, rows:Array<Int>,
			where:IrPosition, resolved:Bool):Void {
		for (index in 0...callee.argumentCount()) {
			var formal = callee.argument(index), actual = body.operand(call, index);
			if (resolved)
				actual = body.resolve(actual);
			var formalType = callee.valueTypeId(formal), actualType = body.valueTypeId(actual);
			if (formalType == actualType
				|| IrVerifier.sameType(IrTypeIds.type(actualType), IrTypeIds.type(formalType)))
				values[formal] = actual;
			else {
				var upcast = body.newValue(callee.valueName(formal), formalType);
				body.beginRow();
				body.pushOperand(actual);
				rows.push(body.endRow(IrOpcode.Upcast, upcast, 0, where));
				values[formal] = upcast;
			}
		}
	}

	/**
	 * Replaces the call at row `call` of block `block` (an index) by the straight-line callee's rows, values renamed: its
	 * receiver check and upcasts, its instructions, and a `ConstVoid` for a void call; otherwise the call's output stands for
	 * the value the callee returned (an alias, swept after the last call is inlined).
	 */
	public function splice(body:IrBody, block:Int, call:Int, callee:IrBody, checkReceiver:Bool,
			records:InlineRecords):Void {
		var where = body.position(call),
			output = body.output(call),
			rows = madeRows,
			from = records == Unrecorded ? -1 : IrSymbol.of(callee.name).id;
		rows.truncate(0);
		var values = IrPassScratch.filledInts(calleeValues, callee.valueLimit(), -1);
		if (checkReceiver) {
			body.beginRow();
			body.pushOperand(body.resolve(body.operand(call, 0)));
			rows.push(body.endRow(IrOpcode.NullCheck, IrValueId.of(-1), 0, where));
		}
		bindArgumentValues(body, call, callee, values, rows, where, true);
		var terminator = callee.terminatorRow(0), row = callee.firstRow(0);
		while (row >= 0 && row != terminator) {
			defineCalleeValue(body, callee, row, values);
			row = callee.nextRow(row);
		}
		row = callee.firstRow(0);
		lastSourcePos = -1;
		while (row >= 0 && row != terminator) {
			rows.push(copyRow(body, callee, row, values, null, from, where));
			row = callee.nextRow(row);
		}
		if (records == FramesAndVariables)
			bindCalleeVariables(body, callee, values, from, where);
		if (terminator < 0 || callee.opcode(terminator) != IrOpcode.Return)
			throw new InternalError("A straight-line callee must return");
		var returned = calleeValue(values, callee.operand(terminator, 0));
		if (body.valueTypeId(output) == body.typeId(Void)) {
			body.beginRow();
			rows.push(body.endRow(IrOpcode.ConstVoid, output, 0, where));
		} else
			body.alias(output, returned);
		for (made in rows)
			body.linkBefore(block, call, made);
		body.removeRow(block, call);
	}

	/**
	 * Replaces the call at row `call` of block `head` (an index) by a copy of the branching callee; the row may be any operation
	 * whose operands are the callee's arguments, with or without an output. The head keeps the rows
	 * before the call, then the receiver check and upcasts, and jumps into the copy, whose blocks follow it with new ids; a new
	 * continuation block merges the returned values with a phi and takes the rows after the call and the head's terminator.
	 * Gives the next free block id.
	 */
	public function expand(body:IrBody, head:Int, call:Int, callee:IrBody, nextBlock:Int, checkReceiver:Bool,
			records:InlineRecords):Int {
		var voidType = body.typeId(Void);
		var where = body.position(call),
			output = body.output(call),
			headId = body.blockId(head),
			rows = madeRows,
			from = records == Unrecorded ? -1 : IrSymbol.of(callee.name).id;
		rows.truncate(0);
		var values = IrPassScratch.filledInts(calleeValues, callee.valueLimit(), -1);
		if (checkReceiver) {
			body.beginRow();
			body.pushOperand(body.operand(call, 0));
			rows.push(body.endRow(IrOpcode.NullCheck, IrValueId.of(-1), 0, where));
		}
		bindArgumentValues(body, call, callee, values, rows, where, true);
		// Every definition first, so phis and back edges can refer to values defined later in block order.
		var blockLimit = 0;
		for (block in 0...callee.blockCount())
			if (callee.blockId(block) >= blockLimit)
				blockLimit = callee.blockId(block) + 1;
		var blocks = IrPassScratch.filledInts(calleeBlocks, blockLimit, -1);
		for (block in 0...callee.blockCount()) {
			blocks[callee.blockId(block)] = nextBlock++;
			var terminator = callee.terminatorRow(block), row = callee.firstRow(block);
			while (row >= 0 && row != terminator) {
				defineCalleeValue(body, callee, row, values);
				row = callee.nextRow(row);
			}
		}
		var continuation = nextBlock++;
		// Everything that used to leave the head will leave the continuation, so successor phis name the new predecessor.
		var headTerminator = body.terminatorRow(head);
		if (headTerminator < 0)
			throw new InternalError("Inliner found a call site without a terminator");
		var successors = successorIds;
		successors.truncate(0);
		switch body.opcode(headTerminator) {
			case IrOpcode.Jump:
				successors.push(body.aux(headTerminator));
			case IrOpcode.Branch:
				successors.push(body.auxInt(headTerminator, 0));
				successors.push(body.auxInt(headTerminator, 1));
			case IrOpcode.Switch:
				successors.push(body.auxInt(headTerminator, 0));
				var caseCount = body.auxInt(headTerminator, 1);
				for (index in 0...caseCount)
					successors.push(body.auxInt(headTerminator, 2 + index));
			default:
		}
		var row = body.nextRow(call);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.BeginTry) {
				successors.push(body.auxInt(row, 0));
				successors.push(body.auxInt(row, 1));
			}
			row = body.nextRow(row);
		}
		for (block in 0...body.blockCount())
			if (successors.indexOf(body.blockId(block)) >= 0)
				retargetPhiInputs(body, block, block == head ? call : -1, headId, continuation);
		// The callee's blocks after the head, then the continuation.
		var count = callee.blockCount(), after = head + 1 + count;
		for (block in 0...count)
			body.addBlock(head + 1 + block, blocks[callee.blockId(block)]);
		body.addBlock(after, continuation);
		returnedValues.truncate(0);
		returnedBlocks.truncate(0);
		lastSourcePos = -1;
		for (block in 0...count) {
			var into = head + 1 + block;
			if (callee.terminatorRow(block) < 0 && callee.firstRow(block) >= 0)
				throw new InternalError("Inliner found a callee block without a terminator");
			row = callee.firstRow(block);
			while (row >= 0) {
				if (callee.opcode(row) == IrOpcode.Return) {
					returnedBlocks.push(body.blockId(into));
					returnedValues.push(calleeValue(values, callee.operand(row, 0)));
					body.beginRow();
					var at = callee.position(row);
					body.linkBefore(into, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), continuation,
						from < 0 ? at : mapInlinedPosition(at, from, where)));
				} else
					body.linkBefore(into, -1, copyRow(body, callee, row, values, blocks, from, where));
				row = callee.nextRow(row);
			}
		}
		if (records == FramesAndVariables)
			bindCalleeVariables(body, callee, values, from, where);
		// The continuation defines the call's output, if it has one, then runs whatever followed the call.
		var tail = body.nextRow(call);
		body.removeRow(head, call);
		var merge = if (!output.exists())
			-1;
		else if (body.valueTypeId(output) == voidType) {
			body.beginRow();
			body.endRow(IrOpcode.ConstVoid, output, 0, where);
		} else {
			body.beginRow();
			for (value in returnedValues)
				body.pushOperand(IrValueId.of(value));
			var start = body.pushInt(returnedBlocks[0]);
			for (index in 1...returnedBlocks.length)
				body.pushInt(returnedBlocks[index]);
			body.endRow(IrOpcode.Phi, output, start, where);
		}
		if (merge >= 0)
			body.linkBefore(after, -1, merge);
		body.moveTail(head, tail, after);
		for (made in rows)
			body.linkBefore(head, -1, made);
		body.beginRow();
		body.linkBefore(head, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), blocks[callee.blockId(0)], where));
		return nextBlock;
	}

	inline function mapInlinedPosition(at:IrPosition, from:Int, where:IrPosition):IrPosition {
		var raw = at.toInt();
		if (raw == lastSourcePos)
			return IrPosition.ofInt(lastMappedPos);
		var mapped = at.inlinedInto(from, where);
		lastSourcePos = raw;
		lastMappedPos = mapped.toInt();
		return mapped;
	}

	/** A copy of the callee's row, unlinked, inlined from the function `from` at `where` (`from` -1: recorded nowhere). */
	inline function copyRow(body:IrBody, callee:IrBody, row:Int, values:Array<Int>, blocks:Null<Array<Int>>,
			from:Int, where:IrPosition):Int {
		var copy = body.copyRow(callee, row, values, blocks);
		if (from >= 0)
			body.setRowPosition(copy, mapInlinedPosition(body.position(copy), from, where));
		return copy;
	}

	/**
	 * Binds, in the caller, the callee's variables whose values it now has: its own as variables of the frame of the function
	 * `from` called at `where`, and those of functions already inlined into it as that much deeper.
	 */
	function bindCalleeVariables(body:IrBody, callee:IrBody, values:Array<Int>, from:Int,
			where:IrPosition):Void {
		var count = callee.bindingCount();
		if (count == 0)
			return;
		var toAdd = 0;
		for (index in 0...count) {
			var value:Int = callee.bindingValue(index);
			if (value < values.length && values[value] >= 0 && callee.bindingName(index) != "_")
				toAdd++;
		}
		if (toAdd == 0)
			return;
		body.reserveBindings(toAdd);
		var own:Null<IrPosition> = null;
		for (index in 0...count) {
			var value:Int = callee.bindingValue(index);
			if (value >= values.length || values[value] < 0 || callee.bindingName(index) == "_")
				continue;
			var marker:IrPosition;
			if (callee.isInlineBinding(index))
				marker = callee.inlineBindingMarker(index).inlinedInto(from, where);
			else {
				if (own == null) {
					if (inlineVariableBasePos < 0)
						inlineVariableBasePos = IrPosition.generated("inline-variable").toInt();
					own = IrPosition.ofInt(inlineVariableBasePos).inlinedFrom(from, where);
				}
				marker = own;
			}
			body.addInlineBinding(callee.bindingIdentity(index), callee.bindingName(index), marker,
				IrValueId.of(values[value]));
		}
	}

	/** Makes every phi input of block `block` (an index) from block id `from` come from `to`, the rows before `stop` only. */
	static function retargetPhiInputs(body:IrBody, block:Int, stop:Int, from:Int, to:Int):Void {
		var row = body.firstRow(block);
		while (row >= 0 && row != stop) {
			if (body.opcode(row) == IrOpcode.Phi)
				for (index in 0...body.operandCount(row))
					if (body.auxInt(row, index) == from)
						body.setAuxInt(row, index, to);
			row = body.nextRow(row);
		}
	}
}
