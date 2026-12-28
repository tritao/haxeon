package compiler.ir.passes.arrays;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;

/** An iterator's creation and its two uses, each with its block's index. */
private typedef IteratorUses = {
	final hasNext:Int;
	final hasNextBlock:Int;
	final next:Int;
	final nextBlock:Int;
}

/**
 * Loops over a value array's iterator that the builder left (`IrIteratorReplacement` skips functions with a `try`, and arrays of
 * enums and nullable structs) become loops over its indices, on a body edited in place: `hasNext` is `index < array.length` and
 * `next` is `array[index]`, whose element the later rewrites read as any other's, field by field where only fields are used.
 *
 * An iterator is replaced when one `hasNext` and one `next` are all that uses it and every pass of `hasNext` finds the position
 * known: zero on entering the loop, one past the last element read on coming round it. Exceptions are edges here
 * (`IrBodyGraph.reset`), so a handler that continues the loop counts as a way round it. The array's length and element are read at
 * each step, as the iterator reads them, so a loop that changes the array sees the same elements.
 */
class IrValueArrayIteration {
	/** Whether `body` changed. */
	public static function rewriteBody(body:IrBody, element:IrType, graph:IrBodyGraph):Bool {
		if (!body.mayContain(IrOpcode.IteratorNew))
			return false;
		var arrayType = body.typeId(Array(element)), changed = false, ready = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.IteratorNew
					&& IrValueArrayRows.typed(body, body.operand(row, 0), arrayType)) {
					// The rewrite adds no blocks or edges, so one graph serves every iterator of the body.
					if (!ready) {
						graph.reset(body, true);
						ready = true;
					}
					var uses = usesOf(body, body.output(row));
					var start = uses == null ? -1 : replace(body, graph, block, row, uses);
					if (start >= 0) {
						// The row that followed may have been one of the uses.
						following = body.nextRow(start);
						changed = true;
					}
				}
				row = following;
			}
		}
		if (ready)
			graph.releaseBody();
		return changed;
	}

	/** The one `hasNext` and the one `next` of `iterator`, or null when anything else uses it. */
	static function usesOf(body:IrBody, iterator:IrValueId):Null<IteratorUses> {
		var hasNext = -1, hasNextBlock = -1, next = -1, nextBlock = -1;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row)) {
					if (body.operand(row, index) != iterator)
						continue;
					switch body.opcode(row) {
						case IrOpcode.IteratorHasNext if (hasNext < 0):
							hasNext = row;
							hasNextBlock = block;
						case IrOpcode.IteratorNext if (next < 0):
							next = row;
							nextBlock = block;
						default: return null;
					}
				}
				row = body.nextRow(row);
			}
		}
		return hasNext < 0 || next < 0 ? null : {
			hasNext: hasNext,
			hasNextBlock: hasNextBlock,
			next: next,
			nextBlock: nextBlock
		};
	}

	/** Replaces the iterator `row` makes: the row that now stands in its place, or -1 when it stays. */
	static function replace(body:IrBody, graph:IrBodyGraph, block:Int, row:Int, uses:IteratorUses):Int {
		var made = body.blockId(block),
			header = body.blockId(uses.hasNextBlock),
			reader = body.blockId(uses.nextBlock);
		if (!graph.isReachable(made) || !graph.isReachable(header) || !graph.isReachable(reader) || header == reader
			|| graph.isHandler(header)
			|| !graph.dominates(header, reader))
			return -1;
		var after = reachedAfter(body, graph, reader, made, header);
		if (after == null)
			return -1;
		// The ways into the header: from outside the loop, or round it, past the read.
		var round:Array<Int> = [], outside:Array<Int> = [];
		if (made != header) {
			for (index in 0...graph.predecessorCount(header)) {
				var from = graph.predecessor(header, index);
				if (round.contains(from) || outside.contains(from))
					return -1;
				if (graph.dominates(reader, from))
					round.push(from);
				else if (after.exists(from))
					return -1;
				else
					outside.push(from);
			}
			// A phi names every block that leads to it, and nothing says what an unreachable one would give.
			for (index in 0...body.blockCount()) {
				var terminator = body.terminatorRow(index);
				if (!graph.isReachable(body.blockId(index)) && terminator >= 0)
					for (target in 0...body.successorCount(terminator))
						if (body.successor(terminator, target) == header)
							return -1;
			}
		}
		var i32 = body.typeId(I32),
			array = body.operand(row, 0),
			zero = body.newValue("$iterator-start", i32),
			position = zero;
		body.beginRow();
		var start = body.endRow(IrOpcode.ConstInt, zero, 0, body.position(row));
		body.linkBefore(block, row, start);
		if (round.length > 0) {
			position = body.newValue("$iterator-position", i32);
			var following = body.newValue("$iterator-following", i32);
			body.beginRow();
			for (_ in outside)
				body.pushOperand(zero);
			for (_ in round)
				body.pushOperand(following);
			var blocks = -1;
			for (from in outside.concat(round)) {
				var at = body.pushInt(from);
				if (blocks < 0)
					blocks = at;
			}
			body.linkBefore(uses.hasNextBlock, body.firstRow(uses.hasNextBlock),
				body.endRow(IrOpcode.Phi, position, blocks, body.position(uses.hasNext)));
			// Before the read, as `next` advances before it can throw: a handler round the loop finds the position moved on.
			var one = body.newValue("$iterator-step", i32);
			body.beginRow();
			body.linkBefore(uses.nextBlock, uses.next,
				body.endRow(IrOpcode.ConstInt, one, 1, body.position(uses.next)));
			body.beginRow();
			body.pushOperand(position);
			body.pushOperand(one);
			body.linkBefore(uses.nextBlock, uses.next,
				body.endRow(IrOpcode.Add, following, 0, body.position(uses.next)));
		}
		var size = body.newValue("$iterator-length", i32);
		body.beginRow();
		body.pushOperand(array);
		body.linkBefore(uses.hasNextBlock, uses.hasNext,
			body.endRow(IrOpcode.ArraySize, size, 0, body.position(uses.hasNext)));
		substitute(body, uses.hasNextBlock, uses.hasNext, IrOpcode.Less, position, size);
		substitute(body, uses.nextBlock, uses.next, IrOpcode.ArrayGet, array, position);
		var iterator:Int = body.output(row);
		body.removeRow(block, row);
		IrValueArrayRows.removeBindings(body, value -> value == iterator);
		return start;
	}

	/** Puts `opcode` of `left` and `right` in the place of `row`, defining what it did. */
	static function substitute(body:IrBody, block:Int, row:Int, opcode:IrOpcode, left:IrValueId,
			right:IrValueId):Void {
		var output = body.output(row), before = body.nextRow(row), where = body.position(row);
		body.removeRow(block, row);
		body.beginRow();
		body.pushOperand(left);
		body.pushOperand(right);
		body.linkBefore(block, before, body.endRow(opcode, output, 0, where));
	}

	/**
	 * The blocks that may run after the read in block `reader` while the iterator is the same one, which the block `made` ends; null
	 * when the read may run again before `header` asks for the next.
	 */
	static function reachedAfter(body:IrBody, graph:IrBodyGraph, reader:Int, made:Int,
			header:Int):Null<Map<Int, Bool>> {
		var reached:Map<Int, Bool> = [];
		// First only what the read leads to without the header, then what the header leads to from there.
		for (throughHeader in [false, true]) {
			var pending = [reader], seen:Map<Int, Bool> = [];
			while (pending.length > 0) {
				var from = pending.pop();
				if (from == null)
					break;
				for (index in 0...graph.successorCount(from)) {
					var to = graph.successor(from, index);
					if (to == reader && !throughHeader)
						return null;
					if (to == made || seen.exists(to) || (to == header && !throughHeader))
						continue;
					seen.set(to, true);
					reached.set(to, true);
					pending.push(to);
				}
			}
		}
		return reached;
	}
}
