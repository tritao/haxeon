package compiler.ir.model;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;

/**
 * Appends the rows of an `IrBody`, block by block, and makes the body (`finish`): `IrBuilder` writes its functions through it,
 * and `compact` makes a copy of a body without what its edits left behind. One builder serves many bodies: `finish` copies
 * its columns at their exact size and `reset` empties them without giving their storage back.
 */
@:allow(compiler.ir.model.IrBody)
@:nullSafety(Strict)
class IrBodyBuilder {
	final opcodes = new IrByteColumn();

	/** The opcodes of the rows made, as `IrBody`'s. */
	var opcodeSet = 0;
	final outputs = new IrColumn();
	final auxes = new IrColumn();
	final positions = new IrColumn();

	/** Where each row's operands start and end in `operands`. */
	final operandStarts = new IrColumn();

	final operandEnds = new IrColumn();

	/** Each row's neighbours in its block, -1 at the ends. */
	final previousRows = new IrColumn();

	final nextRows = new IrColumn();

	/** Where the operands of the row being built start. */
	var operandsFrom = 0;

	/** The block (an index) the rows go to. */
	var selected = -1;

	final operands = new IrColumn();
	final ints = new IrColumn();
	final floats:Array<Float> = [];
	final strings:Array<String> = [];

	final blockIds = new IrColumn();

	/** Each block's first and last row, -1 while it has none. */
	final blockFirstRows = new IrColumn();

	final blockLastRows = new IrColumn();

	/** By value id: its type id, or -1 for an id no value has. */
	final valueTypes = new IrColumn();

	final valueNames:Array<String> = [];

	/** By value id: the row that defines it, or -1 (an argument, or a value the body uses without defining). */
	final valueRows = new IrColumn();

	final argumentIds = new IrColumn();
	final bindingIdentities:Array<String> = [];
	final bindingNames:Array<String> = [];
	final bindingAnchors = new IrColumn();
	final bindingStarts = new IrColumn();
	final bindingEnds = new IrColumn();
	final bindingValues = new IrColumn();

	/** By value id: the object that declared it through `value`, whose type a later object of the id must share. */
	final declaredBy:Array<Null<IrValue>> = [];

	/**
	 * Whether an operand may be a value no path defines (a negative id, declared nowhere): the generator's builder writes the rows of
	 * blocks no path reaches, which it drops when it finishes the function, and a read there has no value.
	 */
	public var undefinedOperands = false;

	/** By value id of the body being renumbered, its new id or -1 (`renumbered`). */
	final renumbering:Array<Int> = [];

	/** Per-builder caches of immutable process-wide interning tables (`IrTypeIds`, `IrSymbol`) to avoid global lock contention in parallel passes. */
	final localTypeIds = new IrTypeMap<Int>();

	final localSymbolIds:Map<String, Int> = [];

	public inline function typeId(type:IrType):Int {
		var simple = IrTypeIds.simpleId(type);
		return simple >= 0 ? simple : cachedTypeId(type);
	}

	function cachedTypeId(type:IrType):Int {
		var known = localTypeIds.get(type);
		if (known != null)
			return known;
		var interned = IrTypeIds.id(type);
		localTypeIds.set(type, interned);
		return interned;
	}

	public function symbolId(name:String):Int {
		var known = localSymbolIds.get(name);
		if (known != null)
			return known;
		var interned = IrSymbol.of(name).id;
		localSymbolIds.set(name, interned);
		return interned;
	}

	@:processWide("per-thread IrBodyBuilder scratch for parallel IR stages")
	static final threadBuilder = new sys.thread.Tls<IrBodyBuilder>();

	/** A reusable builder owned by the calling thread, for parallel IR stages. */
	public static function worker():IrBodyBuilder {
		var current = threadBuilder.value;
		if (current == null) {
			current = new IrBodyBuilder();
			threadBuilder.value = current;
		}
		return current;
	}

	public function new() {}

	/** Empties the builder for another body. */
	public function reset():Void {
		opcodes.truncate(0);
		opcodeSet = 0;
		outputs.truncate(0);
		auxes.truncate(0);
		positions.truncate(0);
		operandStarts.truncate(0);
		operandEnds.truncate(0);
		previousRows.truncate(0);
		nextRows.truncate(0);
		operandsFrom = 0;
		selected = -1;
		operands.truncate(0);
		ints.truncate(0);
		floats.truncate(0);
		strings.truncate(0);
		blockIds.truncate(0);
		blockFirstRows.truncate(0);
		blockLastRows.truncate(0);
		valueTypes.truncate(0);
		valueNames.truncate(0);
		valueRows.truncate(0);
		argumentIds.truncate(0);
		bindingIdentities.truncate(0);
		bindingNames.truncate(0);
		bindingAnchors.truncate(0);
		bindingStarts.truncate(0);
		bindingEnds.truncate(0);
		bindingValues.truncate(0);
		declaredBy.truncate(0);
		undefinedOperands = false;
	}

	/**
	 * Empties the builder for a copy of `source`: the new body keeps its arguments, and every value of it under the same id, name
	 * and type, so rows can be copied as they are. Rows, blocks and bindings start empty.
	 */
	public function startFrom(source:IrBody):Void {
		reset();
		for (id in 0...source.valueTypes.length) {
			valueTypes.push(source.valueTypes[id]);
			valueNames.push(source.valueNames[id]);
			valueRows.push(-1);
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

	/**
	 * Makes room for the values below `count`. One with no type yet (-1) is not declared: its name is never read, so it is empty
	 * until it is.
	 */
	/** Gives value `id` (a new one, or one of the source's, `startFrom`) a name and a type id. */
	public function defineValue(value:IrValueId, name:String, typeId:Int):Void {
		var id:Int = value;
		valuesUpTo(id + 1);
		valueTypes[id] = typeId;
		valueNames[id] = name;
	}

	/**
	 * Makes the value ids run to `limit` at least, an id defined by no `defineValue` naming no value: a decoded body numbers its
	 * values as the body encoded did, so a value an edit adds has the id it had there.
	 */
	public function valuesUpTo(limit:Int):Void
		while (valueTypes.length < limit) {
			valueTypes.push(-1);
			valueNames.push("");
			valueRows.push(-1);
		}

	/** Empties the arguments, for a body whose arguments differ from its source's (`startFrom`). */
	public inline function clearArguments():Void
		argumentIds.truncate(0);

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

	/**
	 * Room for a body of `rows` rows, `operands` operands, `values` values and `blocks` blocks, each column sized once: for a
	 * reader that knows the body's size before it writes it (`IrBodyCodec`).
	 */
	public function reserve(rows:Int, operands:Int, values:Int, blocks:Int):Void {
		opcodes.reserve(rows);
		for (column in [outputs, auxes, positions, operandStarts, operandEnds, previousRows, nextRows])
			column.reserve(rows);
		this.operands.reserve(operands);
		for (column in [valueTypes, valueRows])
			column.reserve(values);
		for (column in [blockIds, blockFirstRows, blockLastRows])
			column.reserve(blocks);
	}

	/**
	 * The body made, over this builder's columns rather than a copy of them: for a builder made for this one body, which is not
	 * used again.
	 */
	public function finishOwned(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention):IrBody
		return new IrBody(this, name, kind, result, inlineHint, retention, null, true);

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
		valuesUpTo(id + 1);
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
		builder.opcodes.assign(source.opcodes);
		builder.opcodeSet = source.opcodeSet;
		builder.outputs.assign(source.outputs);
		builder.auxes.assign(source.auxes);
		builder.positions.assign(source.positions);
		builder.operandStarts.assign(source.operandStarts);
		builder.operandEnds.assign(source.operandEnds);
		builder.previousRows.assign(source.previousRows);
		builder.nextRows.assign(source.nextRows);
		builder.operands.assign(source.operandPool);
		builder.ints.assign(source.ints);
		for (value in source.floats)
			builder.floats.push(value);
		for (value in source.strings)
			builder.strings.push(value);
		builder.blockIds.assign(source.blockIds);
		builder.blockFirstRows.assign(source.blockFirstRows);
		builder.blockLastRows.assign(source.blockLastRows);
		builder.valueTypes.assign(source.valueTypes);
		for (name in source.valueNames)
			builder.valueNames.push(name);
		builder.valueRows.assign(source.valueRows);
		builder.argumentIds.assign(source.argumentIds);
		for (index in 0...source.bindingIdentities.length) {
			builder.bindingIdentities.push(source.bindingIdentities[index]);
			builder.bindingNames.push(source.bindingNames[index]);
			builder.bindingAnchors.push(source.bindingAnchors[index]);
		}
		builder.bindingStarts.assign(source.bindingStarts);
		builder.bindingEnds.assign(source.bindingEnds);
		builder.bindingValues.assign(source.bindingValues);
		builder.operandsFrom = builder.operands.length;
		return builder.finishAs(name, kind, result, inlineHint, retention);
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
		valuesUpTo(id + 1);
		if (declaredBy.length <= id)
			declaredBy.resize(id + 1);
		var known = declaredBy[id];
		if (known == value)
			return id;
		var typeId = valueTypes[id];
		if (typeId < 0) {
			valueTypes[id] = this.typeId(value.type);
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
		opcodeSet |= opcode.setBit();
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
		bindingIdentities.truncate(count);
		bindingNames.truncate(count);
		bindingAnchors.truncate(count);
		bindingStarts.truncate(count);
		bindingEnds.truncate(count);
		bindingValues.truncate(count);
	}

	public function finish(name:String, kind:IrFunctionKind, result:IrType, inlineHint:Bool,
			retention:IrRetention):IrBody
		return new IrBody(this, name, kind, typeId(result), inlineHint, retention);

	/**
	 * A body over this builder's own columns, not a copy, for an owner that edits it and copies what it keeps before the builder
	 * is used again: its edits grow the builder's storage, which the next body the builder makes reuses. Nothing may hold it
	 * after that copy, and it is never frozen or released.
	 */
	public function draft(name:String, kind:IrFunctionKind, result:IrType, inlineHint:Bool,
			retention:IrRetention):IrBody
		return new IrBody(this, name, kind, typeId(result), inlineHint, retention, null, true);

	inline function symbol(name:String):Int
		return symbolId(name);

	function operands2(a:IrValue, b:IrValue):Void {
		operand(a);
		operand(b);
	}

	function operandList(values:Array<IrValue>):Void {
		for (value in values)
			operand(value);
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

	/** A row of `opcode` reading `inputs`, defining `output`, with auxiliary field `aux`. */
	public function operation(opcode:IrOpcode, output:IrValue, inputs:Array<IrValue>, aux:Int, where:IrPosition):Void {
		operandList(inputs);
		row(opcode, value(output), aux, where);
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

	/** The 64-bit constant whose high and low 32 bits are `high` and `low` (`IrOpcode.ConstInt64`). */
	public function constInt64(output:IrValue, high:Int, low:Int, where:IrPosition):Void {
		var start = int(high);
		ints.push(low);
		row(IrOpcode.ConstInt64, value(output), start, where);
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
		row(opcode, value(output), typeId(type), where);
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
