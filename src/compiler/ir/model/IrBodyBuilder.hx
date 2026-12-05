package compiler.ir.model;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;

/**
 * Appends the rows of an `IrBody`, block by block, and makes the body (`finish`): `encode` makes the body of an `IrFunction`
 * through it, and `compact` a copy of a body without what its edits left behind. One builder serves many bodies: `finish` copies
 * its columns at their exact size and `reset` empties them without giving their storage back.
 */
@:allow(compiler.ir.model.IrBody)
@:nullSafety(Strict)
class IrBodyBuilder {
	final opcodes:Array<Int> = [];
	final outputs:Array<Int> = [];
	final auxes:Array<Int> = [];
	final positions:Array<Int> = [];

	/** Where each row's operands start and end in `operands`. */
	final operandStarts:Array<Int> = [];

	final operandEnds:Array<Int> = [];

	/** Each row's neighbours in its block, -1 at the ends. */
	final previousRows:Array<Int> = [];

	final nextRows:Array<Int> = [];

	/** Where the operands of the row being built start. */
	var operandsFrom = 0;

	/** The block (an index) the rows go to. */
	var selected = -1;

	final operands:Array<Int> = [];
	final ints:Array<Int> = [];
	final floats:Array<Float> = [];
	final strings:Array<String> = [];

	final blockIds:Array<Int> = [];

	/** Each block's first and last row, -1 while it has none. */
	final blockFirstRows:Array<Int> = [];

	final blockLastRows:Array<Int> = [];

	/** By value id: its type id, or -1 for an id no value has. */
	final valueTypes:Array<Int> = [];

	final valueNames:Array<String> = [];

	/** By value id: the row that defines it, or -1 (an argument, or a value the body uses without defining). */
	final valueRows:Array<Int> = [];

	final argumentIds:Array<Int> = [];
	final bindingIdentities:Array<String> = [];
	final bindingNames:Array<String> = [];
	final bindingAnchors:Array<Int> = [];
	final bindingStarts:Array<Int> = [];
	final bindingEnds:Array<Int> = [];
	final bindingValues:Array<Int> = [];

	/** By value id: the object that declared it through `value`, whose type a later object of the id must share. */
	final declaredBy:Array<Null<IrValue>> = [];

	/**
	 * Whether an operand may be a value no path defines (a negative id, declared nowhere): the generator's builder writes the rows of
	 * blocks no path reaches, which it drops when it finishes the function, and a read there has no value.
	 */
	public var undefinedOperands = false;

	/** By value id of the body being renumbered, its new id or -1 (`renumbered`). */
	final renumbering:Array<Int> = [];

	public function new() {}

	/** Empties the builder for another body. */
	public function reset():Void {
		opcodes.resize(0);
		outputs.resize(0);
		auxes.resize(0);
		positions.resize(0);
		operandStarts.resize(0);
		operandEnds.resize(0);
		previousRows.resize(0);
		nextRows.resize(0);
		operandsFrom = 0;
		selected = -1;
		operands.resize(0);
		ints.resize(0);
		floats.resize(0);
		strings.resize(0);
		blockIds.resize(0);
		blockFirstRows.resize(0);
		blockLastRows.resize(0);
		valueTypes.resize(0);
		valueNames.resize(0);
		valueRows.resize(0);
		argumentIds.resize(0);
		bindingIdentities.resize(0);
		bindingNames.resize(0);
		bindingAnchors.resize(0);
		bindingStarts.resize(0);
		bindingEnds.resize(0);
		bindingValues.resize(0);
		declaredBy.resize(0);
		undefinedOperands = false;
	}

	/** The body of `fn`, every value, row and binding of it, in its order; made with `builder` when given, which is reset first. */
	public static function encode(fn:IrFunction, ?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		else
			builder.reset();
		for (argument in fn.arguments)
			builder.argumentIds.push(builder.value(argument));
		for (block in fn.blocks) {
			builder.beginBlock(block.id);
			for (instruction in block.instructions)
				builder.instruction(instruction);
			var terminator = block.terminator;
			if (terminator != null)
				builder.terminator(terminator);
		}
		for (binding in fn.debugBindings)
			builder.binding(binding);
		return builder.finish(fn.name, fn.kind, fn.result, fn.inlineHint, fn.retention);
	}

	/**
	 * Empties the builder for a copy of `source`: the new body keeps its arguments, and every value of it under the same id, name
	 * and type, so rows can be copied as they are. Rows, blocks and bindings start empty.
	 */
	public function startFrom(source:IrBody):Void {
		reset();
		var count = source.valueTypes.length;
		valueTypes.resize(count);
		valueNames.resize(count);
		valueRows.resize(count);
		for (id in 0...count) {
			valueTypes[id] = source.valueTypes[id];
			valueNames[id] = source.valueNames[id];
			valueRows[id] = -1;
		}
		for (argument in source.argumentIds)
			argumentIds.push(argument);
	}

	/** Appends `id` to the operands of the row being built. */
	public inline function operandId(id:IrValueId):Void
		operands.push(id);

	/**
	 * Appends `source`'s row `row` unchanged but for its operands, each replaced by `substitution[id]` when that is not -1 (when
	 * a substitution is given). Its pool entries are copied, so the row means here what it meant there.
	 */
	public function copyRow(source:IrBody, row:Int, ?substitution:Array<Int>):Void {
		var start = source.operandStarts[row], end = source.operandEnds[row];
		for (index in start...end) {
			var id = source.operandPool[index];
			if (substitution != null && id < substitution.length && substitution[id] >= 0)
				id = substitution[id];
			operands.push(id);
		}
		this.row(source.opcode(row), source.outputs[row], copyAux(source, row), source.position(row));
	}

	/** `source`'s row's auxiliary field, its pool entries copied to this builder's pools. */
	public function copyAux(source:IrBody, row:Int):Int {
		var aux = source.auxes[row];
		return switch source.opcode(row).aux() {
			case FloatIndex:
				floats.push(source.floats[aux]);
				floats.length - 1;
			case StringIndex:
				strings.push(source.strings[aux]);
				strings.length - 1;
			case IntRun, SymbolRun:
				copyInts(source, aux, source.runLength(row));
			case Plain, TypeId, SymbolId, SymbolFlag:
				aux;
		};
	}

	function copyInts(source:IrBody, start:Int, count:Int):Int {
		var result = ints.length;
		for (index in start...start + count)
			ints.push(source.ints[index]);
		return result;
	}

	/** Appends `source`'s debug binding `index`, its value replaced by `value`. */
	public function copyBinding(source:IrBody, index:Int, value:IrValueId):Void {
		bindingIdentities.push(source.bindingIdentities[index]);
		bindingNames.push(source.bindingNames[index]);
		bindingAnchors.push(source.bindingAnchors[index]);
		bindingStarts.push(source.bindingStarts[index]);
		bindingEnds.push(source.bindingEnds[index]);
		bindingValues.push(value);
	}

	/** Gives value `id` (a new one, or one of the source's, `startFrom`) a name and a type id. */
	public function defineValue(value:IrValueId, name:String, typeId:Int):Void {
		var id:Int = value;
		if (valueTypes.length <= id) {
			var from = valueTypes.length;
			valueTypes.resize(id + 1);
			valueNames.resize(id + 1);
			valueRows.resize(id + 1);
			for (index in from...id + 1) {
				valueTypes[index] = -1;
				valueRows[index] = -1;
			}
		}
		valueTypes[id] = typeId;
		valueNames[id] = name;
	}

	/** Empties the arguments, for a body whose arguments differ from its source's (`startFrom`). */
	public inline function clearArguments():Void
		argumentIds.resize(0);

	public inline function addArgument(id:IrValueId):Void
		argumentIds.push(id);

	/** Adds a float to the pool and gives its index, for a `ConstFloat` row's auxiliary field. */
	public inline function float(value:Float):Int {
		floats.push(value);
		return floats.length - 1;
	}

	/** The body made, named `name`, its result the type with id `result`: for a body rebuilt from a source (`startFrom`). */
	public function finishAs(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention):IrBody
		return new IrBody(this, name, kind, result, inlineHint, retention);

	/** The body made, with `source`'s name, kind, result and flags. */
	public function finishFrom(source:IrBody):IrBody
		return new IrBody(this, source.name, source.kind, source.result, source.inlineHint, source.retention);

	/** `source` without the rows its edits unlinked or the runs they left: its blocks, rows and bindings in order, rebuilt. */
	public static function compact(source:IrBody, ?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		builder.startFrom(source);
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				builder.copyRow(source, row);
				row = source.nextRow(row);
			}
		}
		for (index in 0...source.bindingCount())
			builder.copyBinding(source, index, source.bindingValue(index));
		return builder.finishFrom(source);
	}

	/**
	 * `source` compacted, with only the values its arguments, rows and `bindings` name in its value table, as encoding the
	 * objects declares them: for a body whose edits unlinked rows that defined or read values nothing names any more.
	 */
	public static function compactReferenced(source:IrBody, bindings:Array<IrDebugBinding>,
			?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		builder.reset();
		for (index in 0...source.argumentCount())
			builder.argumentIds.push(builder.declareFrom(source, source.argument(index)));
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				for (index in 0...source.operandCount(row))
					builder.operands.push(builder.declareFrom(source, source.operand(row, index)));
				var output = source.output(row);
				builder.row(source.opcode(row), output.exists() ? builder.declareFrom(source, output) : -1,
					builder.copyAux(source, row), source.position(row));
				row = source.nextRow(row);
			}
		}
		for (binding in bindings)
			builder.binding(binding);
		return builder.finishFrom(source);
	}

	/** `source`'s value `id`, declared here with its name and type when it is not yet. */
	function declareFrom(source:IrBody, value:IrValueId):Int {
		if (!value.exists())
			throw new InternalError('IR body ${source.name} reads a value no path defines');
		var id:Int = value;
		if (valueTypes.length <= id) {
			var from = valueTypes.length;
			valueTypes.resize(id + 1);
			valueNames.resize(id + 1);
			valueRows.resize(id + 1);
			for (index in from...id + 1) {
				valueTypes[index] = -1;
				valueRows[index] = -1;
			}
		}
		if (valueTypes[id] < 0) {
			valueTypes[id] = source.valueTypeId(value);
			valueNames[id] = source.valueName(value);
		}
		return id;
	}

	/**
	 * `source` compacted, with its values numbered in the order they first appear: the arguments, then each row's output in
	 * block and row order, then the values only operands or bindings name. A reader that orders anything by value id then
	 * depends on the code alone, not on the ids the passes gave the values they made.
	 */
	public static function renumbered(source:IrBody, ?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		builder.reset();
		var ids = IrPassScratch.filledInts(builder.renumbering, source.valueLimit(), -1);
		for (index in 0...source.argumentCount())
			builder.argumentIds.push(builder.renumber(source, ids, source.argument(index)));
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				var output = source.output(row);
				if (output.exists())
					builder.renumber(source, ids, output);
				row = source.nextRow(row);
			}
		}
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				for (index in 0...source.operandCount(row))
					builder.operands.push(builder.renumber(source, ids, source.operand(row, index)));
				var output = source.output(row);
				builder.row(source.opcode(row), output.exists() ? ids[output] : -1, builder.copyAux(source, row),
					source.position(row));
				row = source.nextRow(row);
			}
		}
		for (index in 0...source.bindingCount())
			builder.copyBinding(source, index, IrValueId.of(builder.renumber(source, ids, source.bindingValue(index))));
		return builder.finishFrom(source);
	}

	/** The new id of `source`'s value `id` (`renumbered`), the next one when it has none yet. */
	function renumber(source:IrBody, ids:Array<Int>, id:Int):Int {
		var known = ids[id];
		if (known >= 0)
			return known;
		var result = valueTypes.length;
		ids[id] = result;
		valueTypes.push(source.valueTypes[id]);
		valueNames.push(source.valueNames[id]);
		valueRows.push(-1);
		return result;
	}

	/** A copy of `source` with the same layout, column for column, which no edit made: freezing it keeps it as it is. */
	public static function copy(source:IrBody, ?builder:IrBodyBuilder):IrBody
		return copyAs(source, source.name, source.kind, source.result, source.inlineHint, source.retention, builder);

	/**
	 * A copy of `source`, column for column, as the function `name` of `kind` returning the type with id `result`: for a pass that
	 * makes another function of a body's code and then edits it in place.
	 */
	public static function copyAs(source:IrBody, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		builder.reset();
		copyColumn(builder.opcodes, source.opcodes);
		copyColumn(builder.outputs, source.outputs);
		copyColumn(builder.auxes, source.auxes);
		copyColumn(builder.positions, source.positions);
		copyColumn(builder.operandStarts, source.operandStarts);
		copyColumn(builder.operandEnds, source.operandEnds);
		copyColumn(builder.previousRows, source.previousRows);
		copyColumn(builder.nextRows, source.nextRows);
		copyColumn(builder.operands, source.operandPool);
		copyColumn(builder.ints, source.ints);
		for (value in source.floats)
			builder.floats.push(value);
		for (value in source.strings)
			builder.strings.push(value);
		copyColumn(builder.blockIds, source.blockIds);
		copyColumn(builder.blockFirstRows, source.blockFirstRows);
		copyColumn(builder.blockLastRows, source.blockLastRows);
		copyColumn(builder.valueTypes, source.valueTypes);
		for (name in source.valueNames)
			builder.valueNames.push(name);
		copyColumn(builder.valueRows, source.valueRows);
		copyColumn(builder.argumentIds, source.argumentIds);
		for (index in 0...source.bindingIdentities.length) {
			builder.bindingIdentities.push(source.bindingIdentities[index]);
			builder.bindingNames.push(source.bindingNames[index]);
			builder.bindingAnchors.push(source.bindingAnchors[index]);
		}
		copyColumn(builder.bindingStarts, source.bindingStarts);
		copyColumn(builder.bindingEnds, source.bindingEnds);
		copyColumn(builder.bindingValues, source.bindingValues);
		builder.operandsFrom = builder.operands.length;
		return builder.finishAs(name, kind, result, inlineHint, retention);
	}

	static function copyColumn(into:Array<Int>, from:Array<Int>):Void {
		into.resize(from.length);
		for (index in 0...from.length)
			into[index] = from[index];
	}

	/** Adds a block with id `id` after the others and selects it. */
	public function beginBlock(id:Int):Void {
		addBlock(id);
		selected = blockIds.length - 1;
	}

	/** Adds a block with id `id` after the others, leaving the selection as it is. */
	public function addBlock(id:Int):Void {
		blockIds.push(id);
		blockFirstRows.push(-1);
		blockLastRows.push(-1);
	}

	/** Makes the rows that follow go to block `block` (an index). */
	public inline function selectBlock(block:Int):Void
		selected = block;

	/** How many rows the selected block has, its terminator left out. */
	public function selectedInstructionCount():Int {
		var count = 0, row = blockFirstRows[selected];
		while (row >= 0) {
			var opcode:IrOpcode = opcodes[row];
			if (!opcode.isTerminator())
				count++;
			row = nextRows[row];
		}
		return count;
	}

	/** Whether the selected block ends with a terminator. */
	public inline function selectedTerminated():Bool
		return terminated(selected);

	/** Whether block `block` (an index) ends with a terminator. */
	public function terminated(block:Int):Bool {
		var last = blockLastRows[block];
		if (last < 0)
			return false;
		var opcode:IrOpcode = opcodes[last];
		return opcode.isTerminator();
	}

	/** The last row of block `block` (an index) so far, or -1. */
	public inline function lastRow(block:Int):Int
		return blockLastRows[block];

	/** Where row `row` comes from. */
	public inline function rowPosition(row:Int):IrPosition
		return IrPosition.ofInt(positions[row]);

	/** The object that declared value `id` through `value`, or null. */
	public inline function declared(id:Int):Null<IrValue>
		return id < declaredBy.length ? declaredBy[id] : null;

	/** Declares `value` (its name and type kept the first time its id is seen) and gives its id. */
	public function value(value:IrValue):Int {
		var id = value.id;
		if (id < 0) {
			if (undefinedOperands)
				return id;
			throw new InternalError('IR body value ${value.name} has a negative id');
		}
		if (valueTypes.length <= id) {
			var from = valueTypes.length;
			valueTypes.resize(id + 1);
			valueNames.resize(id + 1);
			valueRows.resize(id + 1);
			for (index in from...id + 1) {
				valueTypes[index] = -1;
				valueRows[index] = -1;
			}
		}
		if (declaredBy.length <= id)
			declaredBy.resize(id + 1);
		var known = declaredBy[id];
		if (known == value)
			return id;
		var typeId = valueTypes[id];
		if (typeId < 0) {
			valueTypes[id] = IrTypeIds.id(value.type);
			valueNames[id] = value.name;
		} else if (!IrTypeIdentity.same(known == null ? IrTypeIds.type(typeId) : known.type, value.type))
			// A body has one type per value: a second one is a bug the body would otherwise hide.
			throw new InternalError('IR body value $id is ${IrTypeIds.type(typeId)} and ${value.type}');
		declaredBy[id] = value;
		return id;
	}

	public inline function operand(value:IrValue):Void
		operands.push(this.value(value));

	/** Ends a row of the selected block, whose operands were added before it; `output` is a value id or -1. */
	public function row(opcode:IrOpcode, output:Int, aux:Int, position:IrPosition):Void {
		var row = opcodes.length, block = selected, previous = blockLastRows[block];
		if (output >= 0 && valueRows[output] < 0)
			valueRows[output] = row;
		previousRows.push(previous);
		nextRows.push(-1);
		if (previous >= 0)
			nextRows[previous] = row;
		else
			blockFirstRows[block] = row;
		blockLastRows[block] = row;
		opcodes.push(opcode);
		outputs.push(output);
		auxes.push(aux);
		positions.push(position.toInt());
		operandStarts.push(operandsFrom);
		operandEnds.push(operands.length);
		operandsFrom = operands.length;
	}

	/** Ends a phi row of the selected block whose inputs `setPhiInputs` gives later, and gives the row. */
	public function phiRow(output:IrValue, position:IrPosition):Int {
		row(IrOpcode.Phi, value(output), ints.length, position);
		return opcodes.length - 1;
	}

	/**
	 * Gives phi `row` (from `phiRow`) its inputs, as new runs at the ends of the pools: a builder writes a phi before the blocks
	 * its later inputs come from exist.
	 */
	public function setPhiInputs(row:Int, inputs:Array<IrPhiInput>):Void {
		var start = operands.length;
		auxes[row] = ints.length;
		for (input in inputs) {
			operands.push(value(input.value));
			ints.push(input.block);
		}
		operandStarts[row] = start;
		operandEnds[row] = operands.length;
		operandsFrom = operands.length;
	}

	/** Appends `value` to the string pool and gives its index, for a `ConstString` row's auxiliary field. */
	public inline function string(value:String):Int {
		strings.push(value);
		return strings.length - 1;
	}

	/** Appends a debug binding of value `value` (an id), its anchor an id (`SourceAnchor`). */
	public function bindingOf(identity:String, name:String, value:IrValueId, anchor:Int, scopeStart:Int,
			scopeEnd:Int):Void {
		bindingIdentities.push(identity);
		bindingNames.push(name);
		bindingAnchors.push(anchor);
		bindingStarts.push(scopeStart);
		bindingEnds.push(scopeEnd);
		bindingValues.push(value);
	}

	/** Where the next entry of the int pool goes: the auxiliary field of a row whose run starts there. */
	public inline function poolStart():Int
		return ints.length;

	/** Appends `value` to the int pool and gives its index. */
	public inline function int(value:Int):Int {
		ints.push(value);
		return ints.length - 1;
	}

	public function binding(binding:IrDebugBinding):Void {
		bindingIdentities.push(binding.identity);
		bindingNames.push(binding.name);
		bindingAnchors.push(binding.anchor);
		bindingStarts.push(binding.scopeStart);
		bindingEnds.push(binding.scopeEnd);
		bindingValues.push(value(binding.value));
	}

	/** Drops the bindings after the first `count`: a builder that makes another function from the same rows. */
	public function truncateBindings(count:Int):Void {
		bindingIdentities.resize(count);
		bindingNames.resize(count);
		bindingAnchors.resize(count);
		bindingStarts.resize(count);
		bindingEnds.resize(count);
		bindingValues.resize(count);
	}

	public function finish(name:String, kind:IrFunctionKind, result:IrType, inlineHint:Bool,
			retention:IrRetention):IrBody
		return new IrBody(this, name, kind, IrTypeIds.id(result), inlineHint, retention);

	static inline function symbol(name:String):Int
		return IrSymbol.of(name).id;

	function operands2(a:IrValue, b:IrValue):Void {
		operand(a);
		operand(b);
	}

	function operandList(values:Array<IrValue>):Void {
		for (value in values)
			operand(value);
	}

	public inline function instruction(located:Located<IrInstruction>):Void
		instructionAt(located.value, IrPosition.of(located.provenance));

	/** Appends `instruction`, from `where`, to the selected block. */
	public function instructionAt(instruction:IrInstruction, where:IrPosition):Void {
		switch instruction {
			case Phi(output, inputs):
				phi(output, inputs, where);
			case ConstVoid(output):
				plain(IrOpcode.ConstVoid, output, 0, where);
			case ConstInt(output, number):
				plain(IrOpcode.ConstInt, output, number, where);
			case ConstFloat(output, number):
				constFloat(output, number, where);
			case ConstString(output, text):
				constString(output, text, where);
			case StaticDataAddress(output, bytes):
				staticDataAddress(output, bytes, where);
			case PointerOffset(output, pointer, offset):
				binary(IrOpcode.PointerOffset, output, pointer, offset, where);
			case MemoryLoad(output, pointer, size, signed):
				operand(pointer);
				row(IrOpcode.MemoryLoad, value(output), size << 1 | (signed ? 1 : 0), where);
			case MemoryStore(pointer, stored, size):
				store(IrOpcode.MemoryStore, [pointer, stored], size, where);
			case ConstBool(output, state):
				plain(IrOpcode.ConstBool, output, state ? 1 : 0, where);
			case ConstNull(output):
				plain(IrOpcode.ConstNull, output, 0, where);
			case TypeValue(output, type):
				plain(IrOpcode.TypeValue, output, IrTypeIds.id(type), where);
			case ToDyn(output, input):
				unary(IrOpcode.ToDyn, output, input, where);
			case IntToFloat(output, input):
				unary(IrOpcode.IntToFloat, output, input, where);
			case IntToInt64(output, input):
				unary(IrOpcode.IntToInt64, output, input, where);
			case Int64ToInt(output, input):
				unary(IrOpcode.Int64ToInt, output, input, where);
			case Int64ToFloat(output, input):
				unary(IrOpcode.Int64ToFloat, output, input, where);
			case FloatToInt(output, input):
				unary(IrOpcode.FloatToInt, output, input, where);
			case FloatToFloat(output, input):
				unary(IrOpcode.FloatToFloat, output, input, where);
			case SafeCast(output, input):
				unary(IrOpcode.SafeCast, output, input, where);
			case BeginTry(catchBlock, afterBlock, preserve):
				beginTry(catchBlock, afterBlock, preserve, where);
			case EndTry(catchBlock, preserve):
				endTry(catchBlock, preserve, where);
			case Catch(output):
				plain(IrOpcode.Catch, output, 0, where);
			case GlobalGet(output, name):
				plain(IrOpcode.GlobalGet, output, symbol(name), where);
			case TypeDescriptor(output, declaration):
				plain(IrOpcode.TypeDescriptor, output, symbol(declaration), where);
			case GlobalSet(name, stored):
				store(IrOpcode.GlobalSet, [stored], symbol(name), where);
			case Add(output, left, right):
				binary(IrOpcode.Add, output, left, right, where);
			case Sub(output, left, right):
				binary(IrOpcode.Sub, output, left, right, where);
			case Mul(output, left, right):
				binary(IrOpcode.Mul, output, left, right, where);
			case Div(output, left, right):
				binary(IrOpcode.Div, output, left, right, where);
			case Mod(output, left, right):
				binary(IrOpcode.Mod, output, left, right, where);
			case BitAnd(output, left, right):
				binary(IrOpcode.BitAnd, output, left, right, where);
			case BitXor(output, left, right):
				binary(IrOpcode.BitXor, output, left, right, where);
			case BitOr(output, left, right):
				binary(IrOpcode.BitOr, output, left, right, where);
			case ShiftLeft(output, left, right):
				binary(IrOpcode.ShiftLeft, output, left, right, where);
			case ShiftRight(output, left, right):
				binary(IrOpcode.ShiftRight, output, left, right, where);
			case UnsignedShiftRight(output, left, right):
				binary(IrOpcode.UnsignedShiftRight, output, left, right, where);
			case Less(output, left, right):
				binary(IrOpcode.Less, output, left, right, where);
			case LessEqual(output, left, right):
				binary(IrOpcode.LessEqual, output, left, right, where);
			case Equal(output, left, right):
				binary(IrOpcode.Equal, output, left, right, where);
			case UnsignedLess(output, left, right):
				binary(IrOpcode.UnsignedLess, output, left, right, where);
			case UnsignedLessEqual(output, left, right):
				binary(IrOpcode.UnsignedLessEqual, output, left, right, where);
			case UnsignedDiv(output, left, right):
				binary(IrOpcode.UnsignedDiv, output, left, right, where);
			case UnsignedMod(output, left, right):
				binary(IrOpcode.UnsignedMod, output, left, right, where);
			case UnsignedToFloat(output, input):
				unary(IrOpcode.UnsignedToFloat, output, input, where);
			case Call(output, target, arguments):
				call(IrOpcode.Call, output, null, arguments, target.id, where);
			case CNativeCall(output, name, arguments):
				call(IrOpcode.CNativeCall, output, null, arguments, symbol(name), where);
			case StaticClosure(output, target):
				plain(IrOpcode.StaticClosure, output, target.id, where);
			case InstanceClosure(output, target, receiver):
				unaryAux(IrOpcode.InstanceClosure, output, receiver, target.id, where);
			case CallClosure(output, closure, arguments):
				call(IrOpcode.CallClosure, output, closure, arguments, 0, where);
			case ToVirtual(output, input):
				unary(IrOpcode.ToVirtual, output, input, where);
			case Upcast(output, input):
				unary(IrOpcode.Upcast, output, input, where);
			case ClassId(output, input):
				unary(IrOpcode.ClassId, output, input, where);
			case MethodCall(output, object, name, arguments, terminal):
				methodCall(output, object, name, arguments, terminal, where);
			case NewObject(output, name):
				plain(IrOpcode.NewObject, output, symbol(name), where);
			case ValueInit(output):
				plain(IrOpcode.ValueInit, output, 0, where);
			case FieldGet(output, object, name):
				unaryAux(IrOpcode.FieldGet, output, object, symbol(name), where);
			case FieldSet(object, name, stored):
				store(IrOpcode.FieldSet, [object, stored], symbol(name), where);
			case ArrayGet(output, array, index):
				binary(IrOpcode.ArrayGet, output, array, index, where);
			case ArraySet(array, index, stored):
				store(IrOpcode.ArraySet, [array, index, stored], 0, where);
			case ArraySize(output, array):
				unary(IrOpcode.ArraySize, output, array, where);
			case IteratorNew(output, array):
				unary(IrOpcode.IteratorNew, output, array, where);
			case IteratorHasNext(output, iterator):
				unary(IrOpcode.IteratorHasNext, output, iterator, where);
			case IteratorNext(output, iterator):
				unary(IrOpcode.IteratorNext, output, iterator, where);
			case MakeEnum(output, name, constructor, arguments):
				makeEnum(output, name, constructor, arguments, where);
			case EnumIndex(output, input):
				unary(IrOpcode.EnumIndex, output, input, where);
			case EnumField(output, input, constructor, field):
				enumField(output, input, constructor, field, where);
			case Intrinsic(output, operation, arguments):
				intrinsic(output, operation, arguments, where);
		}
	}

	public inline function terminator(located:Located<IrTerminator>):Void
		terminatorAt(located.value, IrPosition.of(located.provenance));

	/** Ends the selected block with `terminator`, from `where`. */
	public function terminatorAt(terminator:IrTerminator, where:IrPosition):Void {
		switch terminator {
			case Unreachable:
				row(IrOpcode.Unreachable, -1, 0, where);
			case Return(input):
				store(IrOpcode.Return, [input], 0, where);
			case Throw(input):
				store(IrOpcode.Throw, [input], 0, where);
			case Rethrow(input):
				store(IrOpcode.Rethrow, [input], 0, where);
			case Jump(target):
				jump(target, where);
			case Branch(condition, whenTrue, whenFalse):
				branch(condition, whenTrue, whenFalse, where);
			case Switch(input, targets, otherwise):
				switchOn(input, targets, otherwise, where);
		}
	}

	// The rows of each shape, written to the selected block from `where`: the one place that knows each row's operands and
	// auxiliary field.

	/** A row of `opcode` with no operands, defining `output`, with auxiliary field `aux`. */
	public function plain(opcode:IrOpcode, output:IrValue, aux:Int, where:IrPosition):Void
		row(opcode, value(output), aux, where);

	public function unary(opcode:IrOpcode, output:IrValue, input:IrValue, where:IrPosition):Void {
		operand(input);
		row(opcode, value(output), 0, where);
	}

	/** A row of `opcode` reading `input`, defining `output`, with auxiliary field `aux` (a symbol, for a field read). */
	public function unaryAux(opcode:IrOpcode, output:IrValue, input:IrValue, aux:Int, where:IrPosition):Void {
		operand(input);
		row(opcode, value(output), aux, where);
	}

	public function binary(opcode:IrOpcode, output:IrValue, left:IrValue, right:IrValue, where:IrPosition):Void {
		operands2(left, right);
		row(opcode, value(output), 0, where);
	}

	/** A row of `opcode` reading `inputs` and defining nothing: a store or a terminator that reads a value. */
	public function store(opcode:IrOpcode, inputs:Array<IrValue>, aux:Int, where:IrPosition):Void {
		operandList(inputs);
		row(opcode, -1, aux, where);
	}

	/** A call of `opcode`, of `callee` when it has one (a closure call), then `arguments`; `aux` names the target. */
	public function call(opcode:IrOpcode, output:IrValue, callee:Null<IrValue>, arguments:Array<IrValue>, aux:Int,
			where:IrPosition):Void {
		if (callee != null)
			operand(callee);
		operandList(arguments);
		row(opcode, value(output), aux, where);
	}

	public function methodCall(output:IrValue, object:IrValue, name:String, arguments:Array<IrValue>, terminal:Bool,
			where:IrPosition):Void {
		operand(object);
		operandList(arguments);
		row(IrOpcode.MethodCall, value(output), symbol(name) << 1 | (terminal ? 1 : 0), where);
	}

	public function phi(output:IrValue, inputs:Array<IrPhiInput>, where:IrPosition):Void {
		var start = ints.length;
		for (input in inputs) {
			operand(input.value);
			ints.push(input.block);
		}
		row(IrOpcode.Phi, value(output), start, where);
	}

	public function constFloat(output:IrValue, number:Float, where:IrPosition):Void {
		floats.push(number);
		row(IrOpcode.ConstFloat, value(output), floats.length - 1, where);
	}

	public function constString(output:IrValue, text:String, where:IrPosition):Void {
		strings.push(text);
		row(IrOpcode.ConstString, value(output), strings.length - 1, where);
	}

	public function staticDataAddress(output:IrValue, bytes:Array<Int>, where:IrPosition):Void {
		var start = int(bytes.length);
		for (byte in bytes)
			ints.push(byte);
		row(IrOpcode.StaticDataAddress, value(output), start, where);
	}

	public function beginTry(catchBlock:Int, afterBlock:Int, preserve:Bool, where:IrPosition):Void {
		var start = int(catchBlock);
		ints.push(afterBlock);
		ints.push(preserve ? 1 : 0);
		row(IrOpcode.BeginTry, -1, start, where);
	}

	public function endTry(catchBlock:Int, preserve:Bool, where:IrPosition):Void {
		var start = int(catchBlock);
		ints.push(preserve ? 1 : 0);
		row(IrOpcode.EndTry, -1, start, where);
	}

	public function makeEnum(output:IrValue, name:String, constructor:Int, arguments:Array<IrValue>,
			where:IrPosition):Void {
		operandList(arguments);
		var start = int(symbol(name));
		ints.push(constructor);
		row(IrOpcode.MakeEnum, value(output), start, where);
	}

	public function enumField(output:IrValue, input:IrValue, constructor:Int, field:Int, where:IrPosition):Void {
		operand(input);
		var start = int(constructor);
		ints.push(field);
		row(IrOpcode.EnumField, value(output), start, where);
	}

	public function intrinsic(output:IrValue, operation:IrIntrinsic, arguments:Array<IrValue>, where:IrPosition):Void {
		operandList(arguments);
		var opcode = switch operation {
			case EnumDynamicBox(_): IrOpcode.EnumDynamicBox;
			case EnumDynamicView(_): IrOpcode.EnumDynamicView;
			case EnumTagBox(_): IrOpcode.EnumTagBox;
			case EnumTagUnbox(_): IrOpcode.EnumTagUnbox;
			case InlineEnumBox(_): IrOpcode.InlineEnumBox;
			case InlineEnumUnbox(_): IrOpcode.InlineEnumUnbox;
		}, type = switch operation {
			case EnumDynamicBox(type), EnumDynamicView(type), EnumTagBox(type), EnumTagUnbox(type), InlineEnumBox(type),
				InlineEnumUnbox(type): type;
		};
		row(opcode, value(output), IrTypeIds.id(type), where);
	}

	public function jump(target:Int, where:IrPosition):Void
		row(IrOpcode.Jump, -1, target, where);

	public function branch(condition:IrValue, whenTrue:Int, whenFalse:Int, where:IrPosition):Void {
		operand(condition);
		var start = int(whenTrue);
		ints.push(whenFalse);
		row(IrOpcode.Branch, -1, start, where);
	}

	public function switchOn(input:IrValue, targets:Array<Int>, otherwise:Int, where:IrPosition):Void {
		operand(input);
		var start = int(otherwise);
		ints.push(targets.length);
		for (target in targets)
			ints.push(target);
		row(IrOpcode.Switch, -1, start, where);
	}
}
