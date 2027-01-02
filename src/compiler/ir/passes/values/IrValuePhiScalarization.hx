package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.scalars.IrScalarReplacement;

/** Split a value phi into scalar snapshots when every incoming value is known to exist. */
@:allow(compiler.ir.passes.values)
class IrValuePhiScalarization {
	/** `rewriteBodies` with fresh scratch, the result owned by the next stage. */
	public static function rewrite(program:IrProgram):Void
		rewriteBodies(program, new IrPassScratch());

	/**
	 * Splits the value phis of `program`'s functions on bodies (docs/design/IR_CORE_COLUMNS.md, migration): each function is read
	 * as its body (`encodedBody`), which this stage encodes when it is the pipeline's first over bodies. A function that
	 * changes becomes its edited body: owned by the next stage (edited in place, or a copy when a cache holds the body); one
	 * nothing changes stays the same object.
	 */
	public static function rewriteBodies(program:IrProgram, scratch:IrPassScratch):Void
		program.functions = compiler.ir.pipeline.IrFunctionStages.apply("value-phi-scalarization",
			pass(program, scratch),
			program.functions);

	/** `rewriteBodies` per function (`IrValueObjectRows`): a function with a value phi is rewritten. */
	public static function pass(program:IrProgram, scratch:IrPassScratch,
			?stageMemos:compiler.ir.reuse.IrStageMemos):IrValueObjectRows {
		var index = IrProgramIndex.of(program),
			table = IrObjectTable.ofIndex(index),
			layouts = new IrInlineValueLayout(table),
			packets = new SymbolMap<Bool>();
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				packets.set(SymbolTable.intern(declaration.inlineStorage), true);
		return new IrValueObjectRows(
			IrOpcode.Phi,
			table,
			scratch.bodyBuilder,
			fn -> rewriteBody(fn, table, layouts, packets,
				IrPassScratch.worker()),
			// What a rewrite reads of the declarations: the value objects, and which of them are enum packets.
			IrInlineValueLayout.declarationsFact(program.objects, stageMemos,
				"\npackets " + [for (declaration in program.enums) declaration.inlineStorage].join(",")),
			true
		);
	}

	/** `runBody` on `fn`'s body: `fn` itself when nothing changes. */
	public static function rewriteBody(fn:IrFunction, table:IrObjectTable,
			layouts:IrInlineValueLayout, alwaysPresent:Null<SymbolMap<Bool>>,
			scratch:IrPassScratch):IrFunction {
		var builder = scratch.bodyBuilder, body = fn.encodedBody();
		if (!hasValuePhi(body, table))
			return fn;
		var edit = IrBodyEdit.open(body, builder);
		var edited = edit.acquire(builder);
		var result = new IrBodyValuePhis(table, layouts, alwaysPresent, scratch).run(edited);
		if (result != edited)
			edit.adopt(result);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/**
	 * Drops chains of one-input value phis in `body`, which the caller owns, and splits the value phis whose inputs can be
	 * snapshotted, when scalar replacement then removes every split value's allocation: `body`, or the copy the split was made on.
	 */
	public static function runBody(body:IrBody, table:IrObjectTable,
			layouts:IrInlineValueLayout, alwaysPresent:Null<SymbolMap<Bool>>, scratch:IrPassScratch):IrBody
		return hasValuePhi(body, table) ? new IrBodyValuePhis(table, layouts, alwaysPresent,
			scratch).run(body) : body;

	/**
	 * Splits, in `body`, which the caller owns, every value join that means the same with a value of its own per phi, whatever its
	 * inputs are used for: the outputs split. Unlike `runBody` it does not know that the values then need no object, so the
	 * caller, once it has rewritten the calls that take them, keeps the body only if none does (`IrScalarArguments`).
	 * A join of which `excluded` holds an output is left alone.
	 */
	public static function splitJoins(body:IrBody, table:IrObjectTable, layouts:IrInlineValueLayout,
			scratch:IrPassScratch, excluded:Map<Int, Bool>):Array<Int>
		return new IrBodyValuePhis(table, layouts, null, scratch).splitJoins(body, excluded);

	/** Whether `body` joins values. */
	public static function hasValuePhi(body:IrBody, table:IrObjectTable):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					var out = body.output(row);
					var sym = body.valueSymbolId(out);
					if (!sym.isNone()) {
						var object = table.getById(sym);
						if (object != null && object.isValue)
							return true;
					} else if (valueObject(body.valueType(out), table) != null)
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static function valueObject(type:IrType, table:IrObjectTable):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = table.get(name);
				object != null && object.isValue ? name : null;
			default: null;
		};
}

/** Value phi scalarization of one body, in place. */
private class IrBodyValuePhis {
	final table:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final alwaysPresent:Null<SymbolMap<Bool>>;
	final scratch:IrPassScratch;

	/** `isolated`'s tables: the input and its inline value fields, and per block id whether the edge leads to it. */
	final aliases = new IrValueMarks();

	final after:Array<Bool> = [];
	final work:Array<Int> = [];

	public function new(table:IrObjectTable, layouts:IrInlineValueLayout,
			alwaysPresent:Null<SymbolMap<Bool>>, scratch:IrPassScratch) {
		this.table = table;
		this.layouts = layouts;
		this.alwaysPresent = alwaysPresent;
		this.scratch = scratch;
	}

	inline function valueName(body:IrBody, value:IrValueId):Null<String>
		return IrValuePhiScalarization.valueObject(body.valueType(value), table);

	function packet(name:Null<String>):Bool {
		var set = alwaysPresent;
		if (set == null || name == null)
			return false;
		var id = SymbolTable.known(name);
		return !id.isNone() && set.exists(id);
	}

	/**
	 * Drops chains of one-input value phis, then splits the value phis whose inputs can be snapshotted: on a copy of `body`,
	 * kept when scalar replacement then removes every split value's allocation. The result: that copy, or `body`.
	 */
	public function run(body:IrBody):IrBody {
		dropSingles(body);
		var plans = plan(body);
		if (plans.length == 0)
			return body;
		var edit = IrBodyEdit.openCopy(body, scratch.bodyBuilder);
		var attempt = edit.acquire(scratch.bodyBuilder);
		split(attempt, plans);
		IrScalarReplacement.runBody(attempt, table, scratch, true, true);
		var planned:Map<Int, Bool> = [for (plan in plans) plan.output => true];
		for (block in 0...attempt.blockCount()) {
			var row = attempt.firstRow(block);
			while (row >= 0) {
				if (attempt.opcode(row) == IrOpcode.ValueInit) {
					var out = attempt.output(row);
					if (planned.exists(out) && !packet(valueName(attempt, out))) {
						edit.discard();
						return body;
					}
				}
				row = attempt.nextRow(row);
			}
		}
		return edit.take();
	}

	/**
	 * `IrValuePhiScalarization.splitJoins`. The phis that feed one another and their other inputs are one web, split or left whole.
	 * A phi names the object it takes, so a write through any value of the web is seen through the others; after the split each
	 * phi holds a copy made on the edge. The two are the same when nothing writes to a value of the web, and otherwise when no
	 * input is used once its edge is taken (`usedAfter`).
	 */
	public function splitJoins(body:IrBody, excluded:Map<Int, Bool>):Array<Int> {
		dropSingles(body);
		var webOf:Map<Int, Int> = [], outputs:Array<Int> = [], homes:Map<Int, Int> = [];
		function web(value:Int):Int {
			var current = value;
			while (true) {
				var next = webOf.get(current);
				if (next == null || next == current)
					return current;
				current = next;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists()) {
					if (body.opcode(row) == IrOpcode.Phi && valueName(body, out) != null) {
						outputs.push(out);
						for (index in 0...body.operandCount(row))
							webOf.set(web(body.operand(row, index)), web(out));
					}
					homes.set(out, body.blockId(block));
				}
				row = body.nextRow(row);
			}
		}
		if (outputs.length == 0)
			return [];
		var graph = scratch.bodyGraph.reset(body, true);
		// Without static handlers the graph does not say which handler an exception enters.
		if (graph.hasTry && !graph.staticHandlers)
			return [];
		var refused:Map<Int, Bool> = [], written = writtenWebs(body, webOf, web);
		for (output in outputs) {
			var row = body.definingRow(IrValueId.of(output)), id = homes.get(output) ?? -1;
			var valid = !excluded.exists(output) && body.operandCount(row) > 0;
			for (index in 0...body.operandCount(row)) {
				var input = body.operand(row, index);
				if (!valid)
					break;
				if (!present(body, input, written.exists(web(output)))
					|| body.valueTypeId(input) != body.valueTypeId(IrValueId.of(output))
					|| body.blockIndex(body.auxInt(row, index)) < 0)
					valid = false;
				else if (written.exists(web(output))) {
					collectAliases(body, input);
					markAfter(graph, id, homes.get(input) ?? -1);
					valid = !usedAfter(body, row, index, id);
				}
			}
			if (!valid)
				refused.set(web(output), true);
		}
		var plans = [for (output in outputs) if (!refused.exists(web(output))) {
			output: output,
			block: homes.get(output) ?? -1
		}];
		if (plans.length > 0)
			split(body, plans);
		return [for (plan in plans) plan.output];
	}

	/**
	 * Whether `input`, a value a join takes, is known to exist and to be this function's own: made here, returned to it or passed to
	 * it, but not a place in another object, nor the receiver when the web is `written`, which the caller sees. The zero of a local
	 * declared without a value does not exist.
	 */
	static function present(body:IrBody, input:IrValueId, written:Bool):Bool {
		var row = body.definingRow(input);
		if (row < 0)
			return !written || !body.isThisValue(input);
		return switch body.opcode(row) {
			case IrOpcode.ValueInit, IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure, IrOpcode.Phi: true;
			default: false;
		};
	}

	/** The webs with a value that something may write to: any use but a read of a field, a join and a return. */
	function writtenWebs(body:IrBody, webOf:Map<Int, Int>, web:(Int) -> Int):Map<Int, Bool> {
		// The web each value belongs to, itself or as a value field read from one.
		var owners:Map<Int, Int> = [for (value => _ in webOf) value => web(value)];
		for (value in [for (value in webOf) value])
			owners.set(value, web(value));
		var changed = true, written:Map<Int, Bool> = [];
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.FieldGet && valueName(body, body.output(row)) != null
						&& !owners.exists(body.output(row))) {
						var owner = owners.get(body.operand(row, 0));
						if (owner != null) {
							owners.set(body.output(row), owner);
							changed = true;
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.FieldGet, IrOpcode.Phi, IrOpcode.Return:
					default:
						for (index in 0...body.operandCount(row)) {
							var owner = owners.get(body.operand(row, index));
							if (owner != null)
								written.set(owner, true);
						}
				}
				row = body.nextRow(row);
			}
		}
		return written;
	}

	/**
	 * Whether a value `collectAliases` marked is used where `markAfter` says the edge of input `at` of the phi `join`, in the block
	 * of id `home`, has been taken, or by another phi of that edge, which would share the object. A phi uses its inputs at the end
	 * of the blocks they come from.
	 */
	function usedAfter(body:IrBody, join:Int, at:Int, home:Int):Bool {
		inline function late(id:Int):Bool
			return id < after.length && after[id];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var phi = body.opcode(row) == IrOpcode.Phi;
				for (index in 0...body.operandCount(row))
					if (aliases.has(body.operand(row, index)))
						if (phi) {
							var from = body.auxInt(row, index);
							if (row != join && id == home && from == body.auxInt(join, at))
								return true;
							if (late(from) && (row != join || index != at))
								return true;
						} else if (late(id))
							return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Inlining nested generated boundaries can leave chains of one-input value phis, which hide allocations from the split. */
	function dropSingles(body:IrBody):Void {
		var singles:Map<Int, Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi && valueName(body, body.output(row)) != null) {
					var out:Int = body.output(row);
					if (body.operandCount(row) == 1 && out != (body.operand(row, 0):Int))
						singles.set(out, body.operand(row, 0));
				}
				row = body.nextRow(row);
			}
		}
		var substitutions:Map<Int, Int> = [];
		for (id => value in singles) {
			var seen:Map<Int, Bool> = [id => true], current = value, valid = true;
			while (true) {
				var next = singles.get(current);
				if (next == null)
					break;
				if (seen.exists(current)) {
					valid = false;
					break;
				}
				seen.set(current, true);
				current = next;
			}
			if (valid)
				substitutions.set(id, current);
		}
		if (Maps.isEmpty(substitutions))
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.Phi && substitutions.exists(body.output(row)))
					body.removeRow(block, row);
				row = next;
			}
		}
		for (id => value in substitutions)
			body.alias(IrValueId.of(id), IrValueId.of(value));
		body.sweepAliases();
	}

	/** The value phis to split, in layout order: each by its output and the id of its block. */
	function plan(body:IrBody):Array<{output:Int, block:Int}> {
		var known:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.ValueInit && valueName(body, body.output(row)) != null)
					known.set(body.output(row), true);
				row = body.nextRow(row);
			}
		}
		var plans:Array<{output:Int, block:Int}> = [], graph:Null<IrBodyGraph> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var out = body.output(row);
				if (body.opcode(row) == IrOpcode.Phi && valueName(body, out) != null) {
					var isPacket = packet(valueName(body, out)), count = body.operandCount(row), valid = count > 0;
					for (index in 0...count) {
						var from = body.auxInt(row, index),
							value = body.operand(row, index),
							predecessor = body.blockIndex(from),
							terminator = predecessor < 0 ? -1 : body.terminatorRow(predecessor);
						if (terminator < 0
							|| (!isPacket && !known.exists(value))
							|| body.valueTypeId(value) != body.valueTypeId(out))
							valid = false;
						else {
							if (!isPacket) {
								if (graph == null)
									graph = scratch.bodyGraph.reset(body, true);
								if (!isolated(body, graph, value, from, id, out))
									valid = false;
							}
							if (valid)
								switch body.opcode(terminator) {
									case IrOpcode.Jump if (body.aux(terminator) == id):
									case IrOpcode.Branch if (isPacket
										&& (body.auxInt(terminator, 0) == id || body.auxInt(terminator, 1) == id)):
									default: valid = false;
								}
						}
					}
					if (valid)
						plans.push({output: out, block: id});
				}
				row = body.nextRow(row);
			}
		}
		return plans;
	}

	/**
	 * Whether `input`, reaching phi `output` of block `destination` from block `from`, is used only by field accesses, none of
	 * which can run after that edge is taken: they may span any blocks before it, but a later one could observe that the phi's
	 * value is now a copy. The same holds of the references to its inline value fields. A block is after the edge when the
	 * destination leads to it, through handlers too, without passing the input's allocation, which makes another value.
	 */
	function isolated(body:IrBody, graph:IrBodyGraph, input:IrValueId, from:Int, destination:Int,
			output:IrValueId):Bool {
		// Without static handlers the graph does not say which handler an exception enters.
		if (graph.hasTry && !graph.staticHandlers)
			return false;
		var home = collectAliases(body, input);
		if (home < 0)
			return false;
		markAfter(graph, destination, home);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block),
				id = body.blockId(block),
				late = !graph.isReachable(id) || (id < after.length && after[id]);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				if (opcode == IrOpcode.Phi) {
					// A phi's inputs are edge uses, which only this check covers.
					for (index in 0...count)
						if (aliases.has(body.operand(row, index))
							&& (body.operand(row, index) != input || body.output(row) != output || id != destination
							|| body.auxInt(row, index) != from))
							return false;
				} else {
					for (index in 0...count) {
						var used = body.operand(row, index);
						if (!aliases.has(used))
							continue;
						if (late || opcode.isTerminator())
							return false;
						if (used == input
							&& (index != 0 || (opcode != IrOpcode.FieldGet && opcode != IrOpcode.FieldSet)))
							return false;
					}
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** Marks `input` and the inline value fields read from it, at any depth; the id of the block that allocates `input`, or -1. */
	function collectAliases(body:IrBody, input:IrValueId):Int {
		aliases.clear();
		aliases.add(input);
		var home = -1, changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var opcode = body.opcode(row);
					if (opcode == IrOpcode.ValueInit) {
						if (body.output(row) == input)
							home = body.blockId(block);
					} else if (opcode == IrOpcode.FieldGet && aliases.has(body.operand(row, 0))
						&& !aliases.has(body.output(row)) && valueName(body, body.output(row)) != null) {
						aliases.add(body.output(row));
						changed = true;
					}
					row = body.nextRow(row);
				}
			}
		}
		return home;
	}

	/** Marks in `after` the blocks `destination` leads to without passing block `home`. */
	function markAfter(graph:IrBodyGraph, destination:Int, home:Int):Void {
		for (index in 0...after.length)
			after[index] = false;
		work.truncate(0);
		function reach(id:Int):Void {
			while (after.length <= id)
				after.push(false);
			if (id != home && !after[id]) {
				after[id] = true;
				work.push(id);
			}
		}
		reach(destination);
		while (work.length > 0) {
			var id = work.pop();
			if (id == null)
				break;
			if (graph.isReachable(id))
				for (index in 0...graph.successorCount(id))
					reach(graph.successor(id, index));
		}
	}

	function declared(type:IrType, field:String):IrObjectField {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError("Invalid value phi field");
		};
		while (name != null) {
			var object = table.get(name);
			if (object == null)
				break;
			for (candidate in object.fields)
				if (candidate.name == field)
					return candidate;
			name = object.base;
		}
		throw new InternalError('Missing value phi field "$field"');
	}

	function optionalValue(field:IrObjectField):Bool
		return switch IrTypeTools.valueType(field.type) {
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				var object = table.get(name);
				object != null && object.isValue;
			default: false;
		};

	function fieldGet(body:IrBody, output:IrValueId, owner:IrValueId, field:String, provenance:IrPosition):Int {
		body.beginRow();
		body.pushOperand(owner);
		return body.endRow(IrOpcode.FieldGet, output, IrSymbol.of(field).id, provenance);
	}

	/**
	 * Splits each planned phi: its inputs' fields read at the end of each predecessor, one scalar phi per field after the block's
	 * other phis, and the value made again from them after the scalar phis.
	 */
	function split(body:IrBody, plans:Array<{output:Int, block:Int}>):Void {
		var count = body.blockCount();
		var reads:Array<Array<Int>> = [for (_ in 0...count) []],
			phis:Array<Array<Int>> = [for (_ in 0...count) []],
			setups:Array<Array<Int>> = [for (_ in 0...count) []],
			removed:Array<Int> = [];
		for (plan in plans) {
			var out = IrValueId.of(plan.output),
				row = body.definingRow(out),
				where = body.position(row),
				shape = layouts.slots(body.valueType(out)),
				target = body.blockIndex(plan.block);
			var inputs:Array<Array<Int>> = [for (_ in shape) []];
			for (index in 0...body.operandCount(row)) {
				var from = body.auxInt(row, index), predecessor = body.blockIndex(from);
				for (slotIndex in 0...shape.length) {
					var current = body.operand(row, index), slot = shape[slotIndex];
					for (partIndex in 0...slot.path.length) {
						var part = slot.path[partIndex], field = declared(body.valueType(current), part);
						if (optionalValue(field)) {
							var read = body.newValue("$value-phi-read", body.typeId(slot.type));
							reads[predecessor].push(fieldGet(body, read, current,
								IrInlineValueLayout.slotName(part, slot.path.slice(partIndex + 1), slot.isPresence),
								where));
							current = read;
							break;
						}
						var read = body.newValue("$value-phi-read", body.typeId(IrTypeTools.valueType(field.type)));
						reads[predecessor].push(fieldGet(body, read, current, part, where));
						current = read;
					}
					inputs[slotIndex].push(from);
					inputs[slotIndex].push(current);
				}
			}
			var scalar = [for (slot in shape) body.newValue("$value-phi-slot", body.typeId(slot.type))];
			body.beginRow();
			setups[target].push(body.endRow(IrOpcode.ValueInit, out, 0, where));
			for (index in 0...shape.length) {
				var current = out, path = shape[index].path;
				for (partIndex in 0...path.length) {
					var part = path[partIndex], field = declared(body.valueType(current), part);
					if (optionalValue(field)) {
						var slot = shape[index];
						setups[target].push(fieldSet(body, current,
							IrInlineValueLayout.slotName(part, path.slice(partIndex + 1), slot.isPresence),
							scalar[index], where));
						break;
					}
					if (partIndex == path.length - 1)
						setups[target].push(fieldSet(body, current, part, scalar[index], where));
					else {
						var child = body.newValue("$value-phi-child", body.typeId(IrTypeTools.valueType(field.type)));
						setups[target].push(fieldGet(body, child, current, part, where));
						current = child;
					}
				}
			}
			for (index in 0...shape.length) {
				var entries = inputs[index];
				body.beginRow();
				for (entry in 0...Math.trunc(entries.length / 2))
					body.pushOperand(IrValueId.of(entries[entry * 2 + 1]));
				var start = 0;
				for (entry in 0...Math.trunc(entries.length / 2)) {
					var at = body.pushInt(entries[entry * 2]);
					if (entry == 0)
						start = at;
				}
				phis[target].push(body.endRow(IrOpcode.Phi, scalar[index], start, where));
			}
			removed.push(row);
		}
		// Each block: its other phis, the scalar phis, the values made again, its other rows, then the reads for its successors.
		for (block in 0...count) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (removed.indexOf(row) >= 0)
					body.removeRow(block, row);
				row = next;
			}
			var after = -1;
			row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				after = row;
				row = body.nextRow(row);
			}
			for (made in phis[block]) {
				body.linkAfter(block, after, made);
				after = made;
			}
			for (made in setups[block]) {
				body.linkAfter(block, after, made);
				after = made;
			}
			var terminator = body.terminatorRow(block);
			for (made in reads[block])
				body.linkBefore(block, terminator, made);
		}
	}

	function fieldSet(body:IrBody, owner:IrValueId, field:String, value:IrValueId, provenance:IrPosition):Int {
		body.beginRow();
		body.pushOperand(owner);
		body.pushOperand(value);
		return body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(field).id, provenance);
	}
}
