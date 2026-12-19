package compiler.ir.passes.scalars;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrPosition;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrBody.IrBodyTrial;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.scalars.IrNestedScalarReplacement.IrNestedScalarReplacement;

/**
 * Removes allocations of value class instances that are only created, written and read through their fields.
 * Each field of such an object is treated as a variable and put into SSA form: reads become the reaching write,
 * and phis are inserted where writes from different paths meet. A field read before any write takes the zero value
 * HashLink's `New` would have given it.
 *
 * An object is left alone when any use is not a field read or a write to one of its own fields (stored, passed to
 * a call, returned, used in a phi, compared). In a function with exception handling other blocks may only read the object,
 * from blocks its own block dominates, because handler edges would need phis of their own; and an object with a field stored
 * narrower than its register (`IrScalarValuePlaces.keepsRepresentation`) is replaced only when it lives in a single block,
 * as across handlers that field keeps its stored form.
 */
@:allow(compiler.ir.passes.scalars.IrBodyScalarReplacement)
@:allow(compiler.ir.passes.scalars.IrNestedScalarReplacement)
class IrScalarReplacement {
	/**
	 * Replaces the candidates of `body` in place (with phis wherever fields meet when `forcePhis`, else only where that pays),
	 * then, when `constructFields`, builds fresh values stored whole into a parent's inline slot in the slot: what the stage
	 * does, and what the inliner does after inlining. Removed reads become aliases of the values that reach them, swept before
	 * this returns; whether the body changed.
	 */
	public static function runBody(body:IrBody, objects:IrObjectTable, scratch:IrPassScratch, forcePhis = false,
			constructFields = false, replaceObjects = false):Bool
		return scratch.scalarReplacement.runOn(body, objects, forcePhis, constructFields, replaceObjects);

	/**
	 * `runBody` on `fn`'s body (`encodedBody`), for the pipeline's stage and the Wasm module builders: `fn` itself when nothing
	 * changes, else its edited body. The body is edited in place when the stage owns it, else a copy (one a cache holds is frozen), and the result
	 * is owned by the next stage.
	 */
	public static function rewriteBody(fn:IrFunction, objects:IrObjectTable, scratch:IrPassScratch, forcePhis = false,
			constructFields = false):IrFunction {
		var builder = scratch.bodyBuilder, body = fn.encodedBody();
		if (!hasCandidates(body, objects))
			return fn;
		var edited = body.forEditing(builder), before = edited.edits;
		if (!runBody(edited, objects, scratch, forcePhis, constructFields) || edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited, fn);
	}

	/** Whether `body` allocates a value object, which both replacement and in-place construction need. */
	static function hasCandidates(body:IrBody, objects:IrObjectTable):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.ValueInit) {
					var descriptor = objects.get(IrTypeTools.valueObjectName(body.valueType(body.output(row))));
					if (descriptor != null && descriptor.isValue)
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Whether `field` of the object type `destination` holds a `typeName` value inline. */
	static function parentSlotTypeIsInline(destination:IrType, field:String, typeName:String,
			objects:IrObjectTable):Bool {
		var parentName = switch destination {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return false;
		};
		var parent = objects.get(parentName);
		if (parent == null)
			return false;
		for (candidate in parent.fields)
			if (candidate.name == field)
				return switch candidate.type {
					case Obj(nameSym): var name = nameSym.name();
						name == typeName;
					default: false;
				};
		return false;
	}

	/** A nested value class field defaults to a zeroed struct, not null, so its default read is not a constant. */
	static function hasValueField(descriptor:IrObject, objects:IrObjectTable):Bool {
		for (field in descriptor.fields)
			switch IrTypeTools.valueType(field.type) {
				case Obj(nameSym): var name = nameSym.name();
					var nested = objects.get(name);
					if (nested == null || nested.isValue)
						return true;
				default:
			}
		return false;
	}
}

/**
 * `IrScalarReplacement`'s work on a body, in place: replaced reads unlinked and their outputs made aliases of the values that
 * reach them, phis linked at block starts. Its tables are kept from one function to the next (`IrPassScratch.scalarReplacement`);
 * the maps keyed by field name stay maps, which orders the phis by their iteration.
 */
@:allow(compiler.ir.passes.scalars.IrScalarReplacement)
@:allow(compiler.ir.passes.scalars.IrNestedScalarReplacement)
class IrBodyScalarReplacement {
	var body:Null<IrBody> = null;
	var objects:Null<IrObjectTable> = null;
	final graph = new IrBodyGraph();

	/** Whether `graph` and the tables made from it are the current body's. */
	var graphReady = false;

	/** The candidates: allocation output, the index of its block, its type's name. */
	final candidateValues:Array<Int> = [];

	final candidateBlocks:Array<Int> = [];
	final candidateTypes:Array<String> = [];

	/**
	 * Whether the tables of uses below are those of the body as it is: a replacement removes rows, adds some and turns reads
	 * of its fields into the values that reach them, so it leaves them to be made again (`indexUses`).
	 */
	var usesReady = false;

	/** Per value id, the candidate it is (an index), or -1. */
	final candidateOf:Array<Int> = [];

	/**
	 * Per candidate, the rows that use it, each once, in layout order: a list of entries of `useRows` (the row) and `useBlocks`
	 * (the index of its block) from `useHead` through `useNext`. A terminator uses only its first operand.
	 */
	final useHead:Array<Int> = [];

	final useTail:Array<Int> = [];
	final useNext:Array<Int> = [];
	final useRows:Array<Int> = [];
	final useBlocks:Array<Int> = [];

	/** Per linked row, its position in its block, and how many `BeginTry` rows the block has up to it. */
	final rowOrder:Array<Int> = [];

	final rowTries:Array<Int> = [];

	/**
	 * Per block id, its dominance frontier in the order found, as a list of entries of `frontierTargets` from `frontierHead`
	 * through `frontierNext`.
	 */
	final frontierHead:Array<Int> = [];

	final frontierTail:Array<Int> = [];
	final frontierNext:Array<Int> = [];
	final frontierTargets:Array<Int> = [];

	/** Per block id, its children in the dominator tree as a run of `childList`. */
	final childStart:Array<Int> = [];

	final childCount:Array<Int> = [];
	final childList:Array<Int> = [];

	/** The replaced object's fields: symbol ids, and whether each is read. */
	final fieldSymbols:Array<Int> = [];

	final fieldRead:Array<Bool> = [];

	/** Writes as (field, block id) pairs, each once, in the order met. */
	final writerFields:Array<Int> = [];

	final writerBlocks:Array<Int> = [];

	/** Phis as placed: block id, field, value; their inputs as (phi, block id, value) triples in the order met. */
	final phiBlocks:Array<Int> = [];

	final phiFields:Array<Int> = [];
	final phiValues:Array<Int> = [];
	final phiInputs:Array<Int> = [];

	/** Per block id, its phis by field name (the index of each in `phiBlocks`), or null. */
	final phisAt:Array<Null<Map<String, Int>>> = [];

	/** Per field, the value of its zero default, or -1. */
	final zeros:Array<Int> = [];

	/** Per block index and field, the value reaching the block's end, or -1. */
	final state:Array<Int> = [];

	/** Stamps by block id for the walks that mark blocks. */
	final defined:Array<Int> = [];

	final placed:Array<Int> = [];
	var stamp = 0;
	final work:Array<Int> = [];
	final workParents:Array<Int> = [];

	/** Values a `FieldSet` stores, for `constructInPlace`. */
	final stored = new IrValueMarks();

	/** Per field, the latest value written before a store-only copy (`placeInSlot`). */
	final written:Array<Int> = [];

	/** `storeOnly`'s answer. */
	var storeRow = -1;

	var storeDestination = IrValueId.of(-1);
	var storeField = -1;

	/** Where the zero defaults go: after this row of the allocation's block, -1 for its start. */
	var zeroAnchor = -1;

	var zeroBlock = -1;

	/** What a nested replacement may have to undo (`IrBody.beginTrial`). */
	final trial = new IrBodyTrial();

	/** The tables of the nested replacement. */
	final nested = new IrNestedScalarReplacement();

	public function new() {}

	/** The body being run on; set by `runOn` for the methods it calls. */
	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new InternalError("Scalar replacement has no body to run on");
		return current;
	}

	inline function requireObjects():IrObjectTable {
		var current = objects;
		if (current == null)
			throw new InternalError("Scalar replacement has no object table");
		return current;
	}

	/** `run`, then `constructInPlace` when `constructFields`, then the aliases swept; whether the body changed. */
	function runOn(body:IrBody, objects:IrObjectTable, forcePhis:Bool, constructFields:Bool,
			replaceObjects = false):Bool {
		this.body = body;
		this.objects = objects;
		graphReady = false;
		usesReady = false;
		var changed = false;
		if (findCandidates(replaceObjects) > 0) {
			if (replaceObjects) {
				while (replaceCandidates(forcePhis)) {
					changed = true;
					body.sweepAliases();
				}
			} else {
				changed = replaceCandidates(forcePhis);
			}
			if (constructFields && constructInPlace())
				changed = true;
			body.sweepAliases();
		}
		for (index in 0...phisAt.length)
			phisAt[index] = null;
		this.body = null;
		this.objects = null;
		graphReady = false;
		candidateTypes.truncate(0);
		nested.release();
		return changed;
	}

	/** The graph, its dominance frontiers and dominator children, made once per function: this pass never changes edges. */
	function prepareGraph():IrBodyGraph {
		var graph = this.graph;
		if (graphReady)
			return graph;
		graphReady = true;
		var body = requireBody();
		graph.reset(body);
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		IrPassScratch.filledInts(frontierHead, size, -1);
		IrPassScratch.filledInts(frontierTail, size, -1);
		frontierNext.truncate(0);
		frontierTargets.truncate(0);
		var order = graph.order;
		for (id in order) {
			if (graph.predecessorCount(id) < 2)
				continue;
			for (index in 0...graph.predecessorCount(id)) {
				var runner = graph.predecessor(id, index), guard = 0;
				while (graph.isReachable(runner) && runner != graph.immediateDominator(id) && guard <= order.length) {
					addFrontier(runner, id);
					var parent = graph.immediateDominator(runner);
					if (parent < 0 || parent == runner)
						break;
					runner = parent;
					guard++;
				}
			}
		}
		IrPassScratch.filledInts(childStart, size, 0);
		IrPassScratch.filledInts(childCount, size, 0);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childCount[parent]++;
		}
		var offset = 0;
		for (id in 0...size) {
			childStart[id] = offset;
			offset += childCount[id];
			childCount[id] = 0;
		}
		childList.resize(offset);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childList[childStart[parent] + childCount[parent]++] = id;
		}
		while (phisAt.length < size)
			phisAt.push(null);
		while (defined.length < size) {
			defined.push(0);
			placed.push(0);
		}
		return graph;
	}

	function addFrontier(block:Int, target:Int):Void {
		var entry = frontierHead[block];
		while (entry >= 0) {
			if (frontierTargets[entry] == target)
				return;
			entry = frontierNext[entry];
		}
		var added = frontierTargets.length;
		frontierTargets.push(target);
		frontierNext.push(-1);
		if (frontierTail[block] >= 0)
			frontierNext[frontierTail[block]] = added;
		else
			frontierHead[block] = added;
		frontierTail[block] = added;
	}

	function findCandidates(replaceObjects:Bool):Int {
		var body = requireBody();
		var objects = requireObjects();
		candidateValues.truncate(0);
		candidateBlocks.truncate(0);
		candidateTypes.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ValueInit:
						var object = body.output(row),
							typeName = IrTypeTools.valueObjectName(body.valueType(object)),
							descriptor = objects.get(typeName);
						if (descriptor != null && descriptor.isValue) {
							candidateValues.push(object);
							candidateBlocks.push(block);
							candidateTypes.push(typeName);
						}
					case IrOpcode.NewObject if (replaceObjects):
						var object = body.output(row),
							typeName = IrTypeTools.valueObjectName(body.valueType(object)),
							descriptor = objects.get(typeName);
						if (descriptor != null) {
							candidateValues.push(object);
							candidateBlocks.push(block);
							candidateTypes.push(typeName);
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return candidateValues.length;
	}

	/** `IrScalarReplacement.run`. */
	function replaceCandidates(forcePhis:Bool):Bool {
		var body = requireBody();
		var objects = requireObjects();
		var hasHandlers = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						hasHandlers = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		prepareGraph();
		var changed = false;
		for (candidate in 0...candidateValues.length) {
			var object = IrValueId.of(candidateValues[candidate]),
				home = candidateBlocks[candidate],
				typeName = candidateTypes[candidate];
			// Earlier replacements rewrote rows, so whether the allocation is still there is looked up again.
			var allocation = body.definingRow(object);
			if (allocation < 0)
				continue;
			var descriptor = objects.get(typeName), replaced = false;
			if (descriptor != null && IrScalarReplacement.hasValueField(descriptor, objects)) {
				replaced = nested.tryReplace(this, object, typeName, home, allocation, hasHandlers, forcePhis, true);
				// A trial that is taken back writes rows too, so the uses are listed again either way.
				usesReady = false;
			} else if (descriptor != null && usesAreFieldAccesses(candidate, home, allocation, descriptor, hasHandlers))
				replaced = replace(object, typeName, home, allocation, descriptor, forcePhis);
			// A replaced object's reads became aliases of the values that reach them, and one may be a later candidate (an object
			// stored in a field of this one): its uses are only seen through the rewritten operands.
			if (replaced) {
				changed = true;
				body.sweepAliases();
				usesReady = false;
			}
		}
		return changed;
	}

	function setFields(descriptor:IrObject):Void {
		fieldSymbols.truncate(0);
		for (field in descriptor.fields)
			fieldSymbols.push(IrSymbol.of(field.name).id);
	}

	/** The field with symbol id `symbol`, the last of that name as a map by name would give, or -1. */
	function fieldIndex(symbol:Int):Int {
		var index = fieldSymbols.length;
		while (index > 0)
			if (fieldSymbols[--index] == symbol)
				return index;
		return -1;
	}

	/**
	 * Lists the uses of every candidate in one walk of the body, so that asking what uses one candidate costs its own uses
	 * and not the body again.
	 */
	function indexUses():Void {
		var body = requireBody(), count = candidateValues.length;
		IrPassScratch.filledInts(candidateOf, body.valueLimit(), -1);
		for (candidate in 0...count)
			candidateOf[candidateValues[candidate]] = candidate;
		IrPassScratch.filledInts(useHead, count, -1);
		IrPassScratch.filledInts(useTail, count, -1);
		useNext.truncate(0);
		useRows.truncate(0);
		useBlocks.truncate(0);
		if (rowOrder.length < body.rowLimit()) {
			rowOrder.resize(body.rowLimit());
			rowTries.resize(body.rowLimit());
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), order = 0, tries = 0;
			while (row >= 0) {
				var opcode = body.opcode(row), operands = body.operandCount(row);
				if (opcode == IrOpcode.BeginTry)
					tries++;
				rowOrder[row] = order++;
				rowTries[row] = tries;
				if (operands > 1 && opcode.isTerminator())
					operands = 1;
				for (index in 0...operands) {
					var value:Int = body.operand(row, index), candidate = value < 0 ? -1 : candidateOf[value];
					if (candidate < 0)
						continue;
					var last = useTail[candidate];
					if (last >= 0 && useRows[last] == row)
						continue;
					var added = useRows.length;
					useRows.push(row);
					useBlocks.push(block);
					useNext.push(-1);
					if (last >= 0)
						useNext[last] = added;
					else
						useHead[candidate] = added;
					useTail[candidate] = added;
				}
				row = body.nextRow(row);
			}
		}
		usesReady = true;
	}

	/** Whether every field of `descriptor` has the same representation in a register as in its storage. */
	static function keepsRepresentation(descriptor:IrObject):Bool {
		for (field in descriptor.fields)
			if (!IrScalarValuePlaces.keepsRepresentation(field))
				return false;
		return true;
	}

	/**
	 * `IrScalarReplacement.usesAreFieldAccesses` of candidate `candidate`, whose fields are `descriptor`'s: every use reads
	 * or writes a field the descriptor has, and none stores the object itself. Rows up to the allocation in its block count
	 * as before it. With `handlers`, other blocks may only read the object, from blocks its block dominates, and not when its
	 * own block writes it after a `BeginTry`; with a field that does not keep its representation as well, no other block may
	 * use it.
	 */
	function usesAreFieldAccesses(candidate:Int, home:Int, allocation:Int, descriptor:IrObject, handlers:Bool):Bool {
		var body = requireBody(),
			object = IrValueId.of(candidateValues[candidate]),
			homeId = body.blockId(home),
			homeOnly = handlers && !keepsRepresentation(descriptor),
			crossBlockRead = false,
			homeWriteAfterTry = false;
		setFields(descriptor);
		if (!usesReady)
			indexUses();
		var entry = useHead[candidate];
		while (entry >= 0) {
			var row = useRows[entry], block = useBlocks[entry], opcode = body.opcode(row);
			if (opcode.isTerminator() || opcode == IrOpcode.Phi)
				return false;
			if (block == home) {
				if (rowOrder[row] <= rowOrder[allocation])
					return false;
				if (handlers && opcode == IrOpcode.FieldSet && rowTries[row] > rowTries[allocation])
					homeWriteAfterTry = true;
			} else if (homeOnly || !graph.contains(body.blockId(block)))
				return false;
			else if (handlers) {
				if (opcode != IrOpcode.FieldGet || !dominates(homeId, body.blockId(block)))
					return false;
				crossBlockRead = true;
			}
			switch opcode {
				case IrOpcode.FieldGet:
				case IrOpcode.FieldSet if (body.operand(row, 1) != object):
				default:
					return false;
			}
			if (body.operand(row, 0) == object && fieldIndex(body.aux(row)) < 0)
				return false;
			entry = useNext[entry];
		}
		return !(crossBlockRead && homeWriteAfterTry);
	}

	/** `IrScalarReplacement.replace`; whether it replaced the object, or declined phis that would not pay. */
	function replace(object:IrValueId, typeName:String, home:Int, allocation:Int, descriptor:IrObject,
			forcePhis:Bool):Bool {
		var body = requireBody();
		var graph = this.graph, homeId = body.blockId(home), fields = descriptor.fields;
		setFields(descriptor);
		IrPassScratch.filledBools(fieldRead, fields.length, false);
		writerFields.truncate(0);
		writerBlocks.truncate(0);
		// Which fields are written where, and which are read; the reads by name, as the phis come in that map's order.
		var reads:Map<String, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet) && body.operand(row, 0) == object) {
					var field = requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var known = false;
						for (index in 0...writerFields.length)
							if (writerFields[index] == field && writerBlocks[index] == id)
								known = true;
						if (!known) {
							writerFields.push(field);
							writerBlocks.push(id);
						}
					} else {
						reads.set(fields[field].name, true);
						fieldRead[field] = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		// Phis at the iterated dominance frontier of each read field's writes and of the allocation, where the object exists.
		phiBlocks.truncate(0);
		phiFields.truncate(0);
		phiValues.truncate(0);
		phiInputs.truncate(0);
		for (name in reads.keys()) {
			var field = fieldByName(fields, name);
			stamp++;
			var definedStamp = stamp;
			stamp++;
			var placedStamp = stamp;
			work.truncate(0);
			work.push(homeId);
			defined[homeId] = definedStamp;
			for (index in 0...writerFields.length) {
				var writer = writerBlocks[index];
				if (writerFields[index] == field && defined[writer] != definedStamp) {
					defined[writer] = definedStamp;
					work.push(writer);
				}
			}
			while (work.length > 0) {
				var current = work.pop();
				if (current == null)
					break;
				if (!graph.isReachable(current))
					continue;
				var entry = frontierHead[current];
				while (entry >= 0) {
					var target = frontierTargets[entry];
					entry = frontierNext[entry];
					if (placed[target] == placedStamp || !dominates(homeId, target))
						continue;
					placed[target] = placedStamp;
					var phis = phisAt[target];
					if (phis == null) {
						phis = [];
						phisAt[target] = phis;
					}
					phis.set(name, phiBlocks.length);
					phiBlocks.push(target);
					phiFields.push(field);
					if (defined[target] != definedStamp) {
						defined[target] = definedStamp;
						work.push(target);
					}
				}
			}
		}
		// Phis cost register moves on every edge; they only pay off when the allocation they remove runs repeatedly, or is a heap object.
		if (!forcePhis
			&& body.opcode(allocation) != IrOpcode.NewObject
			&& descriptor.optionalComponents == null
			&& phiBlocks.length > 0
			&& !inLoop(homeId)) {
			for (target in phiBlocks)
				phisAt[target] = null;
			return false;
		}
		var objectName = body.valueName(object);
		for (index in 0...phiBlocks.length) {
			var field = fields[phiFields[index]];
			phiValues.push(body.newValue(objectName + "." + field.name,
				body.typeId(IrTypeTools.valueType(field.type))));
		}
		IrPassScratch.filledInts(zeros, fields.length, -1);
		var fieldCount = fields.length;
		IrPassScratch.filledInts(state, body.blockCount() * fieldCount, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		var provenance = body.position(allocation);
		// Rename along the dominator tree from the allocation's block.
		work.truncate(0);
		workParents.truncate(0);
		work.push(homeId);
		workParents.push(-1);
		while (work.length > 0) {
			var id = work.pop(), parent = workParents.pop();
			if (id == null || parent == null)
				break;
			if (!graph.contains(id))
				throw new InternalError("Scalar replacement walked to an unknown block");
			var block = graph.indexOf(id), base = block * fieldCount;
			for (field in 0...fieldCount)
				state[base + field] = parent < 0 ? -1 : state[parent * fieldCount + field];
			var phis = phisAt[id];
			if (phis != null)
				for (_ => phi in phis)
					state[base + phiFields[phi]] = phiValues[phi];
			var row = body.firstRow(block);
			if (id == homeId) {
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet) && body.operand(row, 0) == object) {
					var field = requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var value = body.resolve(body.operand(row, 1));
						if (fieldRead[field])
							value = normalizeStore(block, row, value, fields[field]);
						state[base + field] = value;
					} else {
						var known = state[base + field];
						body.alias(body.output(row),
							IrValueId.of(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance)));
					}
					body.removeRow(block, row);
				}
				row = next;
			}
			for (edge in 0...graph.successorCount(id)) {
				var successor = graph.successor(id, edge), successorPhis = phisAt[successor];
				if (successorPhis != null)
					for (_ => phi in successorPhis) {
						var field = phiFields[phi], known = state[base + field];
						phiInputs.push(phi);
						phiInputs.push(id);
						phiInputs.push(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance));
					}
			}
			var index = childCount[id];
			while (index > 0) {
				work.push(childList[childStart[id] + --index]);
				workParents.push(block);
			}
		}
		// The phis go first in their blocks, in the order of their block's map.
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), phis = phisAt[id];
			if (phis == null)
				continue;
			var after = -1;
			for (_ => phi in phis) {
				body.beginRow();
				for (input in 0...Std.int(phiInputs.length / 3))
					if (phiInputs[input * 3] == phi)
						body.pushOperand(IrValueId.of(phiInputs[input * 3 + 2]));
				var start = 0, first = true;
				for (input in 0...Std.int(phiInputs.length / 3))
					if (phiInputs[input * 3] == phi) {
						var at = body.pushInt(phiInputs[input * 3 + 1]);
						if (first)
							start = at;
						first = false;
					}
				var row = body.endRow(IrOpcode.Phi, IrValueId.of(phiValues[phi]), start, provenance);
				body.linkAfter(block, after, row);
				after = row;
			}
			phisAt[id] = null;
		}
		return true;
	}

	/** `IrScalarReplacement.dominates`. */
	function dominates(ancestor:Int, block:Int):Bool {
		var current = block, guard = 0, limit = graph.order.length;
		while (guard <= limit) {
			if (current == ancestor)
				return true;
			var parent = graph.immediateDominator(current);
			if (parent < 0 || parent == current)
				return false;
			current = parent;
			guard++;
		}
		return false;
	}

	/** Whether block `id` can reach itself again, that is, whether it runs more than once per call. */
	function inLoop(id:Int):Bool {
		var seen = ++stamp;
		work.truncate(0);
		for (index in 0...graph.successorCount(id))
			work.push(graph.successor(id, index));
		while (work.length > 0) {
			var current = work.pop();
			if (current == null)
				break;
			if (current == id)
				return true;
			if (defined[current] == seen)
				continue;
			defined[current] = seen;
			for (index in 0...graph.successorCount(current))
				work.push(graph.successor(current, index));
		}
		return false;
	}

	function requiredField(symbol:Int):Int {
		var field = fieldIndex(symbol);
		if (field < 0)
			throw new InternalError('Scalar replacement met field "${IrSymbol.at(symbol).name}", which its object does not have');
		return field;
	}

	static function fieldByName(fields:Array<IrObjectField>, name:String):Int {
		var index = fields.length;
		while (index > 0)
			if (fields[--index].name == name)
				return index;
		throw new InternalError('Scalar replacement read field "$name", which its object does not have');
	}

	/** The zero default of `field`, made the first time it is needed, after the earlier ones where the allocation was. */
	function zeroFor(field:Int, declared:IrObjectField, objectName:String, provenance:IrPosition):Int {
		var body = requireBody();
		var known = zeros[field];
		if (known >= 0)
			return known;
		var held = IrTypeTools.valueType(declared.type),
			value = body.newValue(objectName + "." + declared.name, body.typeId(held));
		zeros[field] = value;
		var row = zeroRow(body, value, held, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	/** `IrScalarReplacement.zeroValue` as a row, unlinked. */
	static function zeroRow(body:IrBody, output:IrValueId, type:IrType, provenance:IrPosition):Int {
		body.beginRow();
		return switch type {
			case F32, F64: body.endRow(IrOpcode.ConstFloat, output, body.addFloat(0.0), provenance);
			case Bool: body.endRow(IrOpcode.ConstBool, output, 0, provenance);
			case I32, I64: body.endRow(IrOpcode.ConstInt, output, 0, provenance);
			default: body.endRow(IrOpcode.ConstNull, output, 0, provenance);
		};
	}

	function normalizeStore(block:Int, row:Int, value:IrValueId, field:IrObjectField):IrValueId
		return IrStoreNormalization.normalize(requireBody(), block, row, value, field.type, field.nativeLayout);

	/** `IrScalarReplacement.constructInPlace`. */
	function constructInPlace():Bool {
		var body = requireBody();
		var objects = requireObjects();
		var stored = this.stored, changed = false;
		stored.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldSet)
					stored.add(body.operand(row, 1));
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			// A replacement can add phis at the block's start, so the walk goes on from the same position, as a number.
			var position = 0, row = body.firstRow(block);
			while (row >= 0 && !body.opcode(row).isTerminator()) {
				if (body.opcode(row) == IrOpcode.ValueInit) {
					var object = body.output(row),
						typeName = IrTypeTools.valueObjectName(body.valueType(object)),
						descriptor = objects.get(typeName);
					if (descriptor != null && descriptor.isValue && stored.has(object)) {
						if (nested.constructInPlace(this, object, typeName, block, row))
							changed = true;
						if (body.definingRow(object) < 0) {
							row = rowAt(block, position);
							continue;
						}
						if (!IrScalarReplacement.hasValueField(descriptor, objects) && storeOnly(block, row, object)
							&& IrScalarReplacement.parentSlotTypeIsInline(body.valueType(storeDestination),
							IrSymbol.at(storeField).name, typeName, objects)) {
							placeInSlot(block, row, object, descriptor);
							changed = true;
							row = rowAt(block, position);
							continue;
						}
					}
				}
				position++;
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	/** The row at `position` in block `block`, or -1 past its last. */
	function rowAt(block:Int, position:Int):Int {
		var body = requireBody();
		var row = body.firstRow(block);
		while (row >= 0 && position-- > 0)
			row = body.nextRow(row);
		return row;
	}

	/** `IrScalarReplacement.storeOnly`: the store in `storeRow`, `storeDestination` and `storeField`. */
	function storeOnly(home:Int, allocation:Int, object:IrValueId):Bool {
		var body = requireBody();
		var found = -1;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), after = false;
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				if (opcode.isTerminator()) {
					if (count > 0 && body.operand(row, 0) == object)
						return false;
				} else if (opcode == IrOpcode.Phi) {
					for (index in 0...count)
						if (body.operand(row, index) == object)
							return false;
				} else {
					var uses = 0;
					for (index in 0...count)
						if (body.operand(row, index) == object)
							uses++;
					if (uses > 0) {
						if (block != home || !after || opcode != IrOpcode.FieldSet)
							return false;
						var target = body.operand(row, 0), value = body.operand(row, 1);
						if (target == object && value != object) {} else if (value == object && target != object
							&& uses == 1 && found < 0) {
							found = row;
							storeDestination = target;
							storeField = body.aux(row);
						} else
							return false;
					}
				}
				if (row == allocation)
					after = true;
				row = body.nextRow(row);
			}
		}
		if (found < 0)
			return false;
		// Every write to the new instance must come before the store, or the copy would have missed it.
		var row = body.nextRow(found);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.FieldSet && body.operand(row, 0) == object)
				return false;
			row = body.nextRow(row);
		}
		storeRow = found;
		return true;
	}

	/** `IrScalarReplacement.placeInSlot`. */
	function placeInSlot(block:Int, allocation:Int, object:IrValueId, descriptor:IrObject):Void {
		var body = requireBody();
		var fields = descriptor.fields, store = storeRow;
		setFields(descriptor);
		IrPassScratch.filledInts(written, fields.length, -1);
		// The latest write to each field before the store is the value the copy would have carried.
		var row = body.nextRow(allocation);
		while (row != store) {
			if (body.opcode(row) == IrOpcode.FieldSet && body.operand(row, 0) == object) {
				var field = fieldIndex(body.aux(row));
				if (field >= 0)
					written[field] = body.operand(row, 1);
			}
			row = body.nextRow(row);
		}
		var provenance = body.position(store);
		var slot = body.newValue(IrSymbol.at(storeField).name, body.typeId(Obj(SymbolTable.intern(descriptor.name))));
		body.beginRow();
		body.pushOperand(storeDestination);
		body.linkBefore(block, store, body.endRow(IrOpcode.FieldGet, slot, storeField, provenance));
		var objectName = body.valueName(object);
		for (index in 0...fields.length) {
			var field = fields[index], value = written[index];
			if (value < 0) {
				value = body.newValue(objectName + "." + field.name, body.typeId(IrTypeTools.valueType(field.type)));
				body.linkBefore(block, store,
					zeroRow(body, IrValueId.of(value), IrTypeTools.valueType(field.type), provenance));
			}
			body.beginRow();
			body.pushOperand(slot);
			body.pushOperand(IrValueId.of(value));
			body.linkBefore(block, store,
				body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), fieldSymbols[index], provenance));
		}
		row = body.nextRow(allocation);
		body.removeRow(block, allocation);
		while (row != store) {
			var next = body.nextRow(row);
			if (body.opcode(row) == IrOpcode.FieldSet && body.operand(row, 0) == object)
				body.removeRow(block, row);
			row = next;
		}
		body.removeRow(block, store);
	}
}
