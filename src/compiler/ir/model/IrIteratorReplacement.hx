package compiler.ir.model;

import compiler.ir.model.Ir;
import compiler.types.TypedAst.TypedLocal;

/** The two variables that replace an iterator variable: the array it walks and the position in it. */
typedef IrIteratorSlots = {
	final array:Int;
	final position:Int;
}

/** A store of an iterator into a local, in `block` after row `after` (-1: at its start), its last row when it was made. */
typedef IrIteratorStore = {
	final variable:Int;
	final value:IrValue;
	final block:Int;
	final after:Int;
}

/**
 * Replaces a local array iterator with an array and a position, while its function is finished (`IrBuilder.finish`, with locals).
 *
 * `var it = values.iterator(); while (it.hasNext()) use(it.next());` allocated an iterator object and made two runtime
 * calls per element. When a local holds only iterators created for it, each stored into it once and into no other local,
 * and its values feed nothing but `hasNext` and `next`, nothing else can observe the object: `hasNext` becomes
 * `position < array.length`, `next` becomes `array[position]` followed by `position + 1`, and the array and position are
 * locals of their own, placed in SSA by the same variables (reads before a block's own definition are resolved once every
 * block is rewritten).
 *
 * The array length and element are read at every call, as the runtime iterator does, so changing the array during the
 * loop behaves the same. Only element types whose raw array read is exactly what the iterator does are handled, and
 * functions with exception handling are skipped: a handler sees the locals as they were when its try began, which source
 * locals get around by becoming cells, and the position would not.
 */
@:nullSafety(Strict)
class IrIteratorReplacement {
	final body:IrBody;

	/** The builder that wrote the body's rows, which knows the value object behind each id it declared. */
	final rows:IrBodyBuilder;

	final variables:IrSsaVariables;
	final stores:Array<IrIteratorStore>;

	/** Reads made before their block defines the variable: the value at the block's entry, resolved after the rewrite. */
	final entryReads:Array<{block:Int, variable:Int, placeholder:IrValue}> = [];

	final entryReadOf:Map<String, IrValue> = [];

	function new(body, rows, variables, stores) {
		this.body = body;
		this.rows = rows;
		this.variables = variables;
		this.stores = stores;
	}

	/** The variables replaced, whose stores and phis are gone. */
	public static function run(body:IrBody, rows:IrBodyBuilder, variables:IrSsaVariables, stores:Array<IrIteratorStore>,
			isArgument:Int->Bool):Array<Int> {
		if (stores.length == 0)
			return [];
		return new IrIteratorReplacement(body, rows, variables, stores).replace(isArgument);
	}

	/** The value object the builder declared for `id`. */
	function valueOf(id:Int):IrValue {
		var value = rows.declared(id);
		if (value == null)
			throw new compiler.core.InternalError('IR value $id was never declared');
		return value;
	}

	function replace(isArgument:Int->Bool):Array<Int> {
		// What each iterator creation reads, and whether a function has a try.
		var created:Map<Int, {array:IrValue, position:IrPosition}> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.IteratorNew:
						created.set(body.output(row), {
							array: valueOf(body.operand(row, 0)),
							position: body.position(row)
						});
					case IrOpcode.BeginTry:
						return [];
					default:
				}
				row = body.nextRow(row);
			}
		}
		// Candidates: locals of a replaceable iterator type whose every store is a creation stored nowhere else.
		var candidates:Map<Int, IrType> = [], storeCounts:Map<Int, Int> = [];
		for (store in stores)
			storeCounts.set(store.value.id, (storeCounts.get(store.value.id) ?? 0) + 1);
		for (store in stores) {
			var element = switch variables.variableType(store.variable) {
				case Iterator(element) if (replaceable(element)): element;
				default: null;
			};
			if (element != null && !isArgument(store.variable))
				candidates.set(store.variable, element);
		}
		var rejected:Map<Int, Bool> = [];
		for (store in stores)
			if (!created.exists(store.value.id) || storeCounts.get(store.value.id) != 1)
				rejected.set(store.variable, true);
		// The values of each candidate: its creations and its phis.
		var owner:Map<Int, Int> = [], phis = variables.phis;
		for (store in stores)
			if (candidates.exists(store.variable))
				owner.set(store.value.id, store.variable);
		for (phi in 0...phis.outputs.length)
			if (candidates.exists(phis.variables[phi]) && !phis.removed[phi])
				owner.set(phis.outputs[phi].id, phis.variables[phi]);
		inline function reject(value:Int):Void {
			var variable = owner.get(variables.findId(value));
			if (variable != null)
				rejected.set(variable, true);
		}
		// A phi of a candidate merges only its values; a phi of any other local holding one copies it.
		function checkInput(phi:Int, value:IrValue):Void {
			var from = owner.get(value.id), variable = phis.variables[phi];
			if (from == null) {
				if (owner.get(phis.outputs[phi].id) != null)
					rejected.set(variable, true); // an argument or an undefined value reaches it
			} else if (from != variable) {
				rejected.set(from, true);
				rejected.set(variable, true);
			}
		}
		for (phi in 0...phis.outputs.length) {
			if (phis.removed[phi])
				continue;
			// A collapsed join has no stored edges. All inputs resolve to its replacement, including self edges.
			var output = phis.outputs[phi], resolved = variables.find(output);
			if (resolved != output)
				checkInput(phi, resolved);
			else
				for (index in phis.starts[phi]...phis.ends[phi])
					checkInput(phi, variables.find(phis.inputValues[index]));
		}
		// A candidate's values feed nothing but hasNext and next with the element type.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.IteratorNew, IrOpcode.IteratorHasNext:
					case IrOpcode.IteratorNext:
						var variable = owner.get(variables.findId(body.operand(row, 0)));
						if (variable != null
							&& !IrTypeIdentity.same(IrTypeIds.type(body.valueTypeId(body.output(row))),
							elementOf(candidates, variable)))
							rejected.set(variable, true);
					default:
						for (operand in 0...body.operandCount(row))
							reject(body.operand(row, operand));
				}
				row = body.nextRow(row);
			}
		}
		var replaced:Array<Int> = [];
		for (variable => _ in candidates)
			if (!rejected.exists(variable))
				replaced.push(variable);
		if (replaced.length == 0)
			return [];
		replaced.sort((a, b) -> a - b);
		var slots:Map<Int, IrIteratorSlots> = [];
		for (variable in replaced) {
			var name = variables.variableName(variable), element = elementOf(candidates, variable);
			slots.set(variable, {
				array: variables.variable(new TypedLocal(name + "$iterator-array"), Array(element)),
				position: variables.variable(new TypedLocal(name + "$iterator-position"), I32)
			});
		}
		var storesAt:Map<Int, Array<IrIteratorStore>> = [];
		for (store in stores)
			if (slots.exists(store.variable)) {
				var list = storesAt.get(store.block);
				if (list == null) {
					list = [];
					storesAt.set(store.block, list);
				}
				list.push(store);
			}
		for (block in 0...body.blockCount())
			rewriteBlock(block, storesAt.get(block), owner, slots, created);
		// Whether a block defines the variable itself is known now, before resolving reads adds what flows through it.
		var ownDefinition = [for (read in entryReads) variables.definesIn(read.block, read.variable)];
		for (index in 0...entryReads.length) {
			var read = entryReads[index];
			variables.replaceUses(read.placeholder, ownDefinition[index]
				? variables.readAtEntry(read.variable, read.block) : variables.read(read.variable, read.block));
		}
		for (variable in replaced)
			variables.removePhisOf(variable);
		return replaced;
	}

	function rewriteBlock(block:Int, blockStores:Null<Array<IrIteratorStore>>, owner:Map<Int, Int>,
			slots:Map<Int, IrIteratorSlots>, created:Map<Int, {array:IrValue, position:IrPosition}>):Void {
		var nextStore = 0;
		// The stores made after `after`, each a zero position, linked before `before`: after what replaced `after`.
		inline function storesAfter(after:Int, before:Int):Void
			while (blockStores != null && nextStore < blockStores.length && blockStores[nextStore].after == after) {
				var store = blockStores[nextStore++],
					creation = created.get(store.value.id),
					slot = slots.get(store.variable),
					zero = variables.newValue(I32);
				if (creation == null || slot == null)
					throw new compiler.core.InternalError("A replaced iterator store has no creation or no slots");
				variables.write(slot.array, block, creation.array);
				link(block, before, IrOpcode.ConstInt, zero, 0, creation.position);
				variables.write(slot.position, block, zero);
			}
		var row = body.firstRow(block);
		storesAfter(-1, row);
		while (row >= 0) {
			var next = body.nextRow(row), position = body.position(row);
			switch body.opcode(row) {
				case IrOpcode.IteratorNew:
					var variable = owner.get(body.output(row));
					if (variable != null && slots.exists(variable))
						// The store that follows records the array and a zero position instead.
						body.removeRow(block, row);
				case IrOpcode.IteratorHasNext:
					var slot = replacedSlots(body.operand(row, 0), owner, slots);
					if (slot != null) {
						var array = readHere(slot.array, block),
							index = readHere(slot.position, block),
							size = variables.newValue(I32);
						body.removeRow(block, row);
						link(block, next, IrOpcode.ArraySize, size, 0, position, [array]);
						link(block, next, IrOpcode.Less, null, 0, position, [index, size], body.output(row));
					}
				case IrOpcode.IteratorNext:
					var slot = replacedSlots(body.operand(row, 0), owner, slots);
					if (slot != null) {
						var array = readHere(slot.array, block),
							index = readHere(slot.position, block),
							following = variables.newValue(I32);
						body.removeRow(block, row);
						link(block, next, IrOpcode.ArrayGet, null, 0, position, [array, index], body.output(row));
						// Keep straight-line positions constant so escape SRoA can replace the source array.
						// A loop-carried position still needs the increment at runtime.
						var def = body.definingRow(IrValueId.of(index.id));
						if (def >= 0 && body.opcode(def) == IrOpcode.ConstInt)
							link(block, next, IrOpcode.ConstInt, following, body.aux(def) + 1, position);
						else {
							var one = variables.newValue(I32);
							link(block, next, IrOpcode.ConstInt, one, 1, position);
							link(block, next, IrOpcode.Add, following, 0, position, [index, one]);
						}
						variables.write(slot.position, block, following);
					}
				default:
			}
			storesAfter(row, next);
			row = next;
		}
	}

	/**
	 * Links a new row before `before` (-1: last) in `block`: its output is `output`, declared on the body, or the existing value
	 * `outputId`; `aux` is the row's auxiliary field (a constant's value).
	 */
	function link(block:Int, before:Int, opcode:IrOpcode, output:Null<IrValue>, aux:Int, position:IrPosition,
			?operands:Array<IrValue>, outputId = -1):Void {
		if (output != null) {
			body.declareValue(IrValueId.of(output.id), output.name, variables.typeId(output.type));
			outputId = output.id;
		}
		body.beginRow();
		if (operands != null)
			for (operand in operands) {
				if (operand.id >= 0)
					body.declareValue(IrValueId.of(operand.id), operand.name, variables.typeId(operand.type));
				body.pushOperand(IrValueId.of(operand.id));
			}
		body.linkBefore(block, before, body.endRow(opcode, IrValueId.of(outputId), aux, position));
	}

	/** The slots of the replaced variable that holds `iterator`, or null when it is not replaced. */
	function replacedSlots(iterator:Int, owner:Map<Int, Int>, slots:Map<Int, IrIteratorSlots>):Null<IrIteratorSlots> {
		var variable = owner.get(variables.findId(iterator));
		return variable == null ? null : slots.get(variable);
	}

	/** The variable's value at this point of `block`: its own last definition, or the value at its entry. */
	function readHere(variable:Int, block:Int):IrValue {
		if (variables.definesIn(block, variable))
			return variables.read(variable, block);
		var key = block + ":" + variable, known = entryReadOf.get(key);
		if (known != null)
			return known;
		var placeholder = variables.newValue(variables.variableType(variable));
		entryReadOf.set(key, placeholder);
		entryReads.push({block: block, variable: variable, placeholder: placeholder});
		return placeholder;
	}

	/** Element types for which `array[position]` is exactly what the runtime iterator reads. */
	/** The element type of candidate `variable`: every value with an owner belongs to a candidate. */
	static function elementOf(candidates:Map<Int, IrType>, variable:Int):IrType {
		var element = candidates.get(variable);
		if (element == null)
			throw new compiler.core.InternalError('Iterator replacement: variable $variable is not a candidate');
		return element;
	}

	public static function replaceable(element:IrType):Bool
		return switch element {
			case I32, I64, F64, Bool, Bytes, Obj(_): true;
			default: false;
		};
}
