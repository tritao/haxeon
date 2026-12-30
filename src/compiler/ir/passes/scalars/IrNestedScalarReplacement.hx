package compiler.ir.passes.scalars;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrTypeTools;
import compiler.ir.IrPosition;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.scalars.IrScalarReplacement.IrBodyScalarReplacement;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;

/**
 * Scalar-replaces a value that does not escape together with its value fields, recursively, each field an independent SSA value;
 * and expands the copies of a fresh value into inline fields. On a body in place, in a trial (`IrBody.beginTrial`) rolled back
 * when the replacement does not go through: a value that escapes keeps its layout.
 */
@:allow(compiler.ir.passes.scalars.IrBodyScalarReplacement)
class IrNestedScalarReplacement {
	/** The values that are the root or a value field of it, with the path of each from the root and its type's name. */
	final aliased = new IrValueMarks();

	final aliasPaths:Array<Null<Array<String>>> = [];
	final aliasTypes:Array<Null<String>> = [];
	final aliasIds:Array<Int> = [];

	/** Per block id, the position of its last write to an alias, or -1. */
	final lastWrites:Array<Int> = [];

	/** `BeginTry` rows as (block id, position) pairs. */
	final handlers:Array<Int> = [];

	final seen:Array<Int> = [];
	var stamp = 0;
	final work:Array<Int> = [];

	/** Stores a copy makes: (destination, field symbol, value) triples. */
	final pending:Array<Int> = [];

	/** The leaves a nested store writes: slot names and values. */
	final leafNames:Array<String> = [];

	final leafValues:Array<Int> = [];

	public function new() {}

	/** Drops what the tables hold of the last function. */
	function release():Void {
		for (id in aliasIds) {
			aliasPaths[id] = null;
			aliasTypes[id] = null;
		}
		aliasIds.truncate(0);
		leafNames.truncate(0);
	}

	/** `IrNestedScalarReplacement.constructInPlace`; whether the copies of `root` were expanded and `root` replaced. */
	function constructInPlace(pass:IrBodyScalarReplacement, root:IrValueId, typeName:String, home:Int,
			allocation:Int):Bool {
		var body = pass.requireBody(), objects = pass.requireObjects();
		if (!IrNestedScalarReplacement.hasFiniteKnownLayout(typeName, objects, []))
			return false;
		var stores = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldSet && body.operand(row, 1) == root
					&& body.operand(row, 0) != root) {
					if (!IrScalarReplacement.parentSlotTypeIsInline(body.valueType(body.operand(row, 0)),
						IrSymbol.at(body.aux(row)).name, typeName, objects))
						return false;
					stores++;
				}
				row = body.nextRow(row);
			}
		}
		if (stores == 0)
			return false;
		var slots = new IrInlineValueLayout(objects).slots(Obj(SymbolTable.intern(typeName)));
		for (slot in slots)
			if (slot.isPresence)
				return false;
		body.beginTrial(pass.trial);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.FieldSet && body.operand(row, 1) == root
					&& body.operand(row, 0) != root
					&& !expandStore(body, objects, block, row, root, typeName, slots)) {
					body.rollback();
					return false;
				}
				row = next;
			}
		}
		// Restrict this transformation to one block in functions with handlers, as in the ordinary pass.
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
		// A value with value fields that is not replaced is a heap object on HashLink, so its phis pay for themselves.
		var descriptor = objects.get(typeName),
			forcePhis = descriptor != null && IrScalarReplacement.hasValueField(descriptor, objects);
		if (!tryReplace(pass, root, typeName, home, allocation, hasHandlers, forcePhis, false)
			|| body.definingRow(root) >= 0) {
			body.rollback();
			return false;
		}
		body.endTrial();
		return true;
	}

	/** Replaces the store `row` of `root` into another value's field by a copy of each of its leaves; false to give up. */
	function expandStore(body:IrBody, objects:IrObjectTable, block:Int, row:Int, root:IrValueId, typeName:String,
			slots:Array<IrInlineValueSlot>):Bool {
		var destination = body.operand(row, 0),
			fieldSymbol = body.aux(row),
			provenance = body.position(row),
			target = body.newValue(IrSymbol.at(fieldSymbol).name, body.typeId(Obj(SymbolTable.intern(typeName))));
		linkLoad(body, block, row, target, destination, fieldSymbol, provenance);
		pending.truncate(0);
		for (slot in slots) {
			var source = root, destination = target, owner = typeName;
			for (partIndex in 0...slot.path.length) {
				var part = slot.path[partIndex], declared = IrNestedScalarReplacement.findField(objects, owner, part);
				if (declared == null)
					return false;
				var partSymbol = IrSymbol.of(part).id,
					value = body.newValue(part, body.typeId(IrTypeTools.valueType(declared.type)));
				linkLoad(body, block, row, value, source, partSymbol, provenance);
				if (partIndex == slot.path.length - 1) {
					pending.push(destination);
					pending.push(partSymbol);
					pending.push(value);
				} else {
					var nested = IrNestedScalarReplacement.valueName(declared.type, objects);
					if (nested == null)
						return false;
					var child = body.newValue(part, body.typeId(IrTypeTools.valueType(declared.type)));
					linkLoad(body, block, row, child, destination, partSymbol, provenance);
					source = value;
					destination = child;
					owner = nested;
				}
			}
		}
		for (entry in 0...Math.trunc(pending.length / 3))
			linkStore(body, block, row, IrValueId.of(pending[entry * 3]), pending[entry * 3 + 1],
				IrValueId.of(pending[entry * 3 + 2]), provenance);
		body.removeRow(block, row);
		return true;
	}

	static function linkLoad(body:IrBody, block:Int, before:Int, output:IrValueId, object:IrValueId, field:Int,
			provenance:IrPosition):Void {
		body.beginRow();
		body.pushOperand(object);
		body.linkBefore(block, before, body.endRow(IrOpcode.FieldGet, output, field, provenance));
	}

	static function linkStore(body:IrBody, block:Int, before:Int, object:IrValueId, field:Int, value:IrValueId,
			provenance:IrPosition):Void {
		body.beginRow();
		body.pushOperand(object);
		body.pushOperand(value);
		body.linkBefore(block, before, body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), field, provenance));
	}

	function addAlias(value:IrValueId, path:Array<String>, typeName:String):Void {
		aliased.add(value);
		while (aliasPaths.length <= (value:Int)) {
			aliasPaths.push(null);
			aliasTypes.push(null);
		}
		aliasPaths[value] = path;
		aliasTypes[value] = typeName;
		aliasIds.push(value);
	}

	/** The path from the root of `value`, which is one of the aliases. */
	function aliasPath(value:IrValueId):Array<String> {
		var path = aliasPaths[value];
		if (path == null)
			throw new InternalError("Nested scalar replacement asked for the path of a value that is not an alias");
		return path;
	}

	/** The type name of `value`, which is one of the aliases. */
	function aliasType(value:IrValueId):String {
		var name = aliasTypes[value];
		if (name == null)
			throw new InternalError("Nested scalar replacement asked for the type of a value that is not an alias");
		return name;
	}

	/**
	 * `IrNestedScalarReplacement.tryReplace`; whether `root` was replaced. In its own trial when `ownTrial`, else in the
	 * caller's, which the caller rolls back when this gives up.
	 */
	function tryReplace(pass:IrBodyScalarReplacement, root:IrValueId, typeName:String, home:Int, allocation:Int,
			hasHandlers:Bool, forcePhis:Bool, ownTrial:Bool):Bool {
		var body = pass.requireBody(), objects = pass.requireObjects();
		if (!IrNestedScalarReplacement.hasFiniteKnownLayout(typeName, objects, []))
			return false;
		release();
		aliased.clear();
		addAlias(root, [], typeName);
		var changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.FieldGet && aliased.has(body.operand(row, 0))
						&& !aliased.has(body.output(row))) {
						var object = body.operand(row, 0),
							field = IrSymbol.at(body.aux(row)).name,
							declared = IrNestedScalarReplacement.findField(objects, aliasType(object), field);
						if (declared == null)
							return false;
						var nested = IrNestedScalarReplacement.valueName(declared.type, objects);
						if (nested != null) {
							addAlias(body.output(row), aliasPath(object).concat([field]), nested);
							changed = true;
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		var graph = pass.prepareGraph();
		if (!onlyFieldUses(body, graph, home, allocation,
			hasHandlers && !unchangedAfterHandlers(body, graph, home)))
			return false;
		var slots = new IrInlineValueLayout(objects).slots(Obj(SymbolTable.intern(typeName))),
			fields:Array<IrObjectField> = [];
		for (slot in slots) {
			if (slot.isPresence)
				return false;
			fields.push({
				name: IrNestedScalarReplacement.slotName(slot.path),
				type: slot.declared,
				nativeLayout: slot.nativeLayout
			});
		}
		var descriptor:IrObject = {
			name: typeName,
			isValue: true,
			base: null,
			interfaces: [],
			fields: fields,
			methods: []
		};
		if (ownTrial)
			body.beginTrial(pass.trial);
		if (!flatten(body, objects, root, slots)
			|| !pass.replace(root, typeName, home, allocation, descriptor, forcePhis)) {
			if (ownTrial)
				body.rollback();
			return false;
		}
		if (ownTrial)
			body.endTrial();
		return true;
	}

	/** Rewrites every access through an alias as an access to the root's slot; false to give up. */
	function flatten(body:IrBody, objects:IrObjectTable, root:IrValueId, slots:Array<IrInlineValueSlot>):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldGet || opcode == IrOpcode.FieldSet) && aliased.has(body.operand(row, 0))) {
					var object = body.operand(row, 0),
						provenance = body.position(row),
						field = IrSymbol.at(body.aux(row)).name,
						path = aliasPath(object).concat([field]);
					if (opcode == IrOpcode.FieldGet) {
						var out = body.output(row);
						if (!aliased.has(out))
							linkLoad(body, block, row, out, root, slotSymbol(path), provenance);
					} else {
						var value = body.operand(row, 1),
							declared = IrNestedScalarReplacement.findField(objects, aliasType(object), field);
						if (declared == null)
							return false;
						var nested = IrNestedScalarReplacement.valueName(declared.type, objects);
						if (nested == null) {
							if (IrNestedScalarReplacement.findSlot(slots, path) == null)
								return false;
							linkStore(body, block, row, root, slotSymbol(path), value, provenance);
						} else if (!snapshot(body, objects, block, row, root, slots, path, value, nested, provenance))
							return false;
					}
					body.removeRow(block, row);
				}
				row = next;
			}
		}
		return true;
	}

	/** Reads every leaf of `value` under `path` before writing any, as source and destination may overlap. */
	function snapshot(body:IrBody, objects:IrObjectTable, block:Int, row:Int, root:IrValueId,
			slots:Array<IrInlineValueSlot>, path:Array<String>, value:IrValueId, nested:String,
			provenance:IrPosition):Bool {
		leafNames.truncate(0);
		leafValues.truncate(0);
		for (slot in slots)
			if (IrNestedScalarReplacement.startsWith(slot.path, path)) {
				var relative = slot.path.slice(path.length), leaf:IrValueId;
				if (aliased.has(value)) {
					leaf = body.newValue(body.valueName(value) + ".field", body.typeId(slot.type));
					linkLoad(body, block, row, leaf, root, slotSymbol(aliasPath(value).concat(relative)), provenance);
				} else {
					var current = value, currentName = nested;
					for (part in relative) {
						var component = IrNestedScalarReplacement.findField(objects, currentName, part);
						if (component == null)
							return false;
						var loaded = body.newValue(body.valueName(value) + "." + part, body.typeId(component.type));
						linkLoad(body, block, row, loaded, current, IrSymbol.of(part).id, provenance);
						current = loaded;
						var child = IrNestedScalarReplacement.valueName(component.type, objects);
						if (child != null)
							currentName = child;
					}
					leaf = current;
				}
				leafNames.push(IrNestedScalarReplacement.slotName(slot.path));
				leafValues.push(leaf);
			}
		for (index in 0...leafNames.length)
			linkStore(body, block, row, root, IrSymbol.of(leafNames[index]).id, IrValueId.of(leafValues[index]),
				provenance);
		return true;
	}

	static function slotSymbol(path:Array<String>):Int
		return IrSymbol.of(IrNestedScalarReplacement.slotName(path)).id;

	/** `IrNestedScalarReplacement.unchangedAfterHandlers`, positions counted within each block. */
	function unchangedAfterHandlers(body:IrBody, graph:IrBodyGraph, home:Int):Bool {
		var homeId = body.blockId(home), size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		IrPassScratch.filledInts(lastWrites, size, -1);
		while (seen.length < size)
			seen.push(0);
		handlers.truncate(0);
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), row = body.firstRow(block), position = 0;
			while (row >= 0 && !body.opcode(row).isTerminator()) {
				var opcode = body.opcode(row);
				if (opcode != IrOpcode.Phi)
					for (index in 0...body.operandCount(row))
						if (aliased.has(body.operand(row, index)) && !graph.dominates(homeId, id))
							return false;
				if (opcode == IrOpcode.FieldSet && aliased.has(body.operand(row, 0)))
					lastWrites[id] = position;
				else if (opcode == IrOpcode.BeginTry) {
					handlers.push(id);
					handlers.push(position);
				}
				position++;
				row = body.nextRow(row);
			}
		}
		for (handler in 0...Math.trunc(handlers.length / 2)) {
			var block = handlers[handler * 2], position = handlers[handler * 2 + 1];
			if (lastWrites[block] > position)
				return false;
			var mark = ++stamp;
			work.truncate(0);
			if (graph.isReachable(block))
				for (index in 0...graph.successorCount(block))
					work.push(graph.successor(block, index));
			while (work.length > 0) {
				var id = work.pop();
				if (id == null)
					break;
				if (id == homeId || seen[id] == mark)
					continue;
				seen[id] = mark;
				if (lastWrites[id] >= 0)
					return false;
				if (graph.isReachable(id))
					for (index in 0...graph.successorCount(id))
						work.push(graph.successor(id, index));
			}
		}
		return true;
	}

	/** `IrNestedScalarReplacement.onlyFieldUses`: rows up to the allocation in its block count as before it. */
	function onlyFieldUses(body:IrBody, graph:IrBodyGraph, home:Int, allocation:Int, singleBlock:Bool):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), after = false;
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				switch opcode {
					case IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Branch:
						if (aliased.has(body.operand(row, 0)))
							return false;
					case IrOpcode.Phi:
						for (index in 0...count)
							if (aliased.has(body.operand(row, index)))
								return false;
					case _ if (opcode.isTerminator()):
					default:
						var touches = false;
						for (index in 0...count)
							if (aliased.has(body.operand(row, index)))
								touches = true;
						if (touches) {
							if (block == home ? !after : singleBlock || !graph.contains(body.blockId(block)))
								return false;
							if ((opcode != IrOpcode.FieldGet && opcode != IrOpcode.FieldSet)
								|| !aliased.has(body.operand(row, 0)))
								return false;
						}
				}
				if (row == allocation)
					after = true;
				row = body.nextRow(row);
			}
		}
		return true;
	}

	static function hasFiniteKnownLayout(name:String, objects:IrObjectTable, visiting:Array<String>):Bool {
		if (visiting.indexOf(name) >= 0) return false;
		var object = objects.get(name);
		if (object == null || !object.isValue) return false;
		for (field in object.fields) switch IrTypeTools.valueType(field.type) {
			case Obj(childSym): var child = childSym.name();
				var nested = objects.get(child);
				if (nested == null
					|| (nested.isValue && !hasFiniteKnownLayout(child, objects, visiting.concat([name])))) return false;
			case Nullable(Obj(childSym)): var child = childSym.name();
				var nested = objects.get(child);
				if (nested == null || nested.isValue) return false;
			default:
		}
		return true;
	}

	static function findField(objects:IrObjectTable, owner:String, name:String):Null<IrObjectField> {
		var object = objects.get(owner);
		if (object == null) return null;
		for (field in object.fields) if (field.name == name) return field;
		return null;
	}

	static function valueName(type:IrType, objects:IrObjectTable):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.get(name);
				object != null && object.isValue ? name : null;
			default: null;
		};

	static function startsWith(path:Array<String>, prefix:Array<String>):Bool {
		if (path.length < prefix.length) return false;
		for (index in 0...prefix.length) if (path[index] != prefix[index]) return false;
		return true;
	}

	static function findSlot(slots:Array<IrInlineValueSlot>, path:Array<String>):Null<IrInlineValueSlot> {
		for (slot in slots)
			if (!slot.isPresence && slot.path.length == path.length && startsWith(slot.path, path)) return slot;
		return null;
	}

	static function slotName(path:Array<String>):String
		return IrInlineValueLayout.slotName("scalar", path, false);
}
