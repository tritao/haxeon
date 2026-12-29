package compiler.ir.passes;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;

/**
 * Carries a scalar field that a loop both reads and writes in an SSA value, so that `this.pos++` or `this.seed = next(seed)`
 * does not load back what the iteration before stored. The C compiler cannot do this itself: a store through a byte pointer
 * in the same loop (`bytes.set`) may alias the field as far as it knows, so every iteration waits for the store to forward.
 *
 * Only loads go away. Every store stays, so memory always holds the field's value and an exception, a call or a trap sees what
 * it did before. What may write the field through something else (a call not known better, a raw memory store) is followed by
 * a load again. A candidate is a field of an object made outside the loop and already known not to be null before it (an
 * access of it dominates the preheader), of a type a store does not narrow, that nothing in the loop writes on another object.
 * Loops need one preheader that jumps to the header; functions with exception handlers are left alone, as `IrLicm` leaves them.
 */
class IrLoopFieldCarry {
	/** Each carried field is a value live around the whole loop. */
	static inline final FIELDS_PER_LOOP = 4;

	public static function mayHaveCandidates(body:IrBody):Bool
		return body.blockCount() > 1 && body.mayContain(IrOpcode.Jump) && body.mayContain(IrOpcode.FieldGet)
			&& body.mayContain(IrOpcode.FieldSet);

	/**
	 * Rewrites the loops of `body` whose graph is `graph`; no block or edge changes. `editable` gives the body to change the
	 * first time there is something to change. Returns that body, or null when nothing changed.
	 */
	public static function run(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>,
			editable:() -> IrBody):Null<IrBody> {
		if (!graph.holds(body))
			graph.reset(body);
		if (graph.hasTry)
			return null;
		var loops = graph.loopForest();
		if (loops.count() == 0)
			return null;
		var edited:Null<IrBody> = null;
		// The fields carried by a loop so far: a loop inside it has nothing left to gain for them.
		var carried:Array<{loop:Int, object:Int, field:Int}> = [];
		// Outer loops come first.
		for (loop in 0...loops.count()) {
			var current = edited ?? body;
			var preheader = preheaderOf(current, graph, loops, loop);
			if (preheader < 0)
				continue;
			var candidates = candidatesOf(current, graph, loops, loop, preheader, objects);
			var taken = 0;
			for (candidate in candidates) {
				if (taken == FIELDS_PER_LOOP)
					break;
				var done = false;
				for (other in carried)
					if (other.object == (candidate.object:Int) && other.field == candidate.field
						&& loops.contains(other.loop, loops.header(loop)))
						done = true;
				if (done)
					continue;
				var target = edited;
				if (target == null)
					target = edited = editable();
				carry(target, graph, loops, loop, preheader, candidate, objects);
				carried.push({loop: loop, object: (candidate.object: Int), field: candidate.field});
				taken++;
			}
		}
		return edited;
	}

	/** The id of the only block outside `loop` that enters it, when all it does next is jump to the header; -1 otherwise. */
	static function preheaderOf(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int):Int {
		var header = loops.header(loop);
		if (header == body.blockId(0))
			return -1;
		var found = -1;
		for (index in 0...graph.predecessorCount(header)) {
			var pred = graph.predecessor(header, index);
			if (!graph.isReachable(pred) || loops.contains(loop, pred))
				continue;
			if (found >= 0)
				return -1;
			found = pred;
		}
		if (found < 0 || !graph.dominates(found, header))
			return -1;
		var term = body.terminatorRow(graph.indexOf(found));
		return term >= 0 && body.opcode(term) == IrOpcode.Jump ? found : -1;
	}

	static function candidatesOf(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			objects:Null<IrObjectTable>):Array<FieldCandidate> {
		var made:Map<Int, Bool> = [];
		var found:Array<FieldCandidate> = [];
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				var out:Int = body.output(row);
				if (out >= 0)
					made.set(out, true);
				if (body.opcode(row) == IrOpcode.FieldSet) {
					var object = body.resolve(body.operand(row, 0)),
						field = body.aux(row),
						value = body.resolve(body.operand(row, 1));
					var known = false;
					for (candidate in found)
						if (candidate.object == object && candidate.field == field)
							known = true;
					if (!known && carriedType(body.valueType(value)) && body.valueType(object).match(Obj(_))
						&& !IrLoadStoreForwarding.storeNeedsNormalization(body, object,
						compiler.ir.IrSymbol.at(field).name,
						value, objects))
						found.push({
							object: object,
							field: field,
							typeId: body.valueTypeId(value),
							position: body.position(row)
						});
				}
				row = body.nextRow(row);
			}
		}
		var kept:Array<FieldCandidate> = [];
		for (candidate in found)
			if (!made.exists((candidate.object:Int)) && nonNullBefore(body, graph, candidate.object, preheader)
				&& writtenOnlyAs(body, graph, loops, loop, candidate))
				kept.push(candidate);
		return kept;
	}

	/** A value of one of these is the same after a store and a load, on every target. */
	static function carriedType(type:IrType):Bool
		return switch type {
			case I32, I64, F64, Bool: true;
			default: false;
		};

	/** Whether an access of `object` dominates the end of block `preheader`, so a load there cannot trap where none did. */
	static function nonNullBefore(body:IrBody, graph:IrBodyGraph, object:IrValueId, preheader:Int):Bool {
		var id = preheader;
		while (id >= 0) {
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldGet || opcode == IrOpcode.FieldSet)
					&& body.resolve(body.operand(row, 0)) == object)
					return true;
				row = body.nextRow(row);
			}
			var parent = graph.immediateDominator(id);
			if (parent == id)
				break;
			id = parent;
		}
		return false;
	}

	/**
	 * Whether every access of the candidate's field in the loop either is on its object with its type, or is a load of another
	 * object, and there is a load of its own to remove.
	 */
	static function writtenOnlyAs(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int,
			candidate:FieldCandidate):Bool {
		var reads = false;
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.FieldSet if (body.aux(row) == candidate.field):
						if (body.resolve(body.operand(row, 0)) != candidate.object
							|| body.valueTypeId(body.resolve(body.operand(row, 1))) != candidate.typeId)
							return false;
					case IrOpcode.FieldGet if (body.aux(row) == candidate.field
						&& body.resolve(body.operand(row, 0)) == candidate.object):
						if (body.valueTypeId(body.output(row)) != candidate.typeId)
							return false;
						reads = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return reads;
	}

	/** A load of the candidate, made and not yet in a block. */
	static function load(body:IrBody, candidate:FieldCandidate):Int {
		var out = body.newValue("", candidate.typeId);
		body.beginRow();
		body.pushOperand(candidate.object);
		return body.endRow(IrOpcode.FieldGet, out, candidate.field, candidate.position);
	}

	/** Replaces the loads of the candidate inside `loop` with the value it has there. */
	static function carry(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			candidate:FieldCandidate, objects:Null<IrObjectTable>):Void {
		var blocks = [for (id in graph.order) if (loops.contains(loop, id)) id];
		var header = loops.header(loop);
		var preheaderIndex = graph.indexOf(preheader);
		var first = load(body, candidate), start = body.output(first);
		body.linkBefore(preheaderIndex, body.terminatorRow(preheaderIndex), first);
		// A block with more than one way in takes a phi; the ones whose inputs turn out to agree are aliased away below.
		var phis:Map<Int, IrValueId> = [];
		for (id in blocks)
			if (id == header || graph.predecessorCount(id) > 1)
				phis.set(id, body.newValue("", candidate.typeId));
		var leaving:Map<Int, IrValueId> = [preheader => start];
		for (id in blocks) {
			var index = graph.indexOf(id);
			var current:IrValueId = phis.get(id) ?? leaving.get(graph.predecessor(id, 0)) ?? start;
			var row = body.firstRow(index);
			while (row >= 0) {
				var next = body.nextRow(row);
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					body.alias(body.output(row), current);
					body.removeRow(index, row);
				} else if (opcode == IrOpcode.FieldSet && body.aux(row) == candidate.field) {
					current = body.resolve(body.operand(row, 1));
				} else if (IrLoadStoreForwarding.forgetsFields(body, row, objects)) {
					var again = load(body, candidate);
					current = body.output(again);
					body.linkAfter(index, row, again);
				}
				row = next;
			}
			leaving.set(id, current);
		}

		var joins = [for (id in blocks) if (phis.exists(id)) id];
		var inputs:Map<Int, Array<{block:Int, value:IrValueId}>> = [];
		for (id in joins) {
			var list:Array<{block:Int, value:IrValueId}> = [];
			for (index in 0...graph.predecessorCount(id)) {
				var pred = graph.predecessor(id, index);
				if (graph.isReachable(pred))
					list.push({block: pred, value: leaving.get(pred) ?? start});
			}
			inputs.set(id, list);
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (id in joins) {
				var out = phis.get(id);
				if (out == null || body.resolve(out) != out)
					continue;
				var only:Null<IrValueId> = null, several = false;
				for (input in inputs.get(id) ?? []) {
					var value = body.resolve(input.value);
					if (value == out)
						continue;
					if (only != null && only != value)
						several = true;
					only = value;
				}
				if (!several && only != null) {
					body.alias(out, only);
					changed = true;
				}
			}
		}
		for (id in joins) {
			var out = phis.get(id), list = inputs.get(id);
			if (out == null || list == null || body.resolve(out) != out)
				continue;
			var index = graph.indexOf(id);
			body.beginRow();
			for (input in list)
				body.pushOperand(body.resolve(input.value));
			var aux = -1;
			for (input in list) {
				var at = body.pushInt(input.block);
				if (aux < 0)
					aux = at;
			}
			var last = -1, row = body.firstRow(index);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				last = row;
				row = body.nextRow(row);
			}
			body.linkAfter(index, last, body.endRow(IrOpcode.Phi, out, aux, candidate.position));
		}
		body.sweepAliases();
	}
}

private typedef FieldCandidate = {
	final object:IrValueId;
	final field:Int;
	final typeId:Int;
	final position:IrPosition;
}
