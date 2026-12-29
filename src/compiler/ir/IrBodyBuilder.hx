package compiler.ir;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody.IrBodyBlock;
import compiler.ir.IrBody.IrBodyColumns;
import compiler.ir.IrFunction;
import std.collections.ReadonlyArray;

/**
 * Appends the rows of an `IrBody`, block by block, and makes the body (`finish`): `IrBuilder` writes its functions through it,
 * and `compact` makes a copy of a body without what its edits left behind. One builder serves many bodies: `finish` copies
 * its columns into the body's block at their exact size and `reset` empties them without giving their storage back.
 */
@:allow(compiler.ir.IrBody)
class IrBodyBuilder {
	static inline final ROW_STRIDE = IrBody.ROW_STRIDE;
	static inline final ROW_AUX = IrBody.ROW_AUX;
	static inline final ROW_POS = IrBody.ROW_POS;
	static inline final ROW_OPERANDS = IrBody.ROW_OPERANDS;
	static inline final ROW_NEXT = IrBody.ROW_NEXT;

	static inline final BLOCK_STRIDE = 3;
	static inline final BLOCK_FIRST = 1;
	static inline final BLOCK_LAST = 2;

	static inline final BINDING_STRIDE = 4;

	final opcodes = new IrByteColumn();

	/** The opcodes of the rows made, as `IrBody`'s. */
	var opcodeSet0 = 0;

	var opcodeSet1 = 0;
	var opcodeSet2 = 0;

	/** Interleaved row fields (stride 6): output, aux, position, operandRange, previousRow, nextRow. */
	final rowData = new IrColumn();
	final wideRanges:Array<Int> = [];

	inline function rangeWord(start:Int, end:Int):Int {
		var packed = IrBody.packRange(start, end);
		return packed >= 0 ? packed : IrBody.appendRange(wideRanges, start, end);
	}

	/** Where the operands of the row being built start. */
	var operandsFrom = 0;

	/** The block (an index) the rows go to. */
	var selected = -1;

	/** Number of blocks in `blocks`. */
	var numBlocks = 0;

	final operands = new IrColumn();
	final ints = new IrColumn();
	final floats:Array<Float> = [];
	final strings:Array<String> = [];

	/** Interleaved block fields (stride 3): blockId, firstRow, lastRow. */
	final blocks = new IrColumn();

	/** Interleaved value fields (stride 2): typeId (or -1), definingRow (or -1). */
	final values = new IrColumn();

	final valueNames:Array<String> = [];

	final argumentIds = new IrColumn();
	final bindingIdentities:Array<String> = [];
	final bindingNames:Array<String> = [];

	/** Interleaved binding fields (stride 4): anchor, scopeStart, scopeEnd, value. */
	final bindings = new IrColumn();

	/** The block the drafts lie in (`draft`), which each reuses, and its size in words; none until the first. */
	var draftBlock:IrBodyBlock = IrBody.EMPTY_BLOCK;

	var draftWords = 0;

	/** By value id: the object that declared it through `value`, whose type a later object of the id must share. */
	final declaredBy:Array<Null<IrValue>> = [];

	/**
	 * Whether an operand may be a value no path defines (a negative id, declared nowhere): a builder with locals writes the rows of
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
	static final threadBuilder = new std.thread.ThreadLocal<Null<IrBodyBuilder>>();

	/** A reusable builder owned by the calling thread, for parallel IR stages. */
	public static function worker():IrBodyBuilder {
		var current = threadBuilder.value;
		if (current == null) {
			current = new IrBodyBuilder();
			threadBuilder.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached builder between builds so a persistent server thread pins no oversized scratch columns. */
	public static function releaseThreadScratch():Void
		threadBuilder.value = null;

	public function new() {}

	/** Empties the builder for another body. */
	public function reset():Void {
		opcodes.truncate(0);
		opcodeSet0 = 0;
		opcodeSet1 = 0;
		opcodeSet2 = 0;
		rowData.truncate(0);
		wideRanges.truncate(0);
		operandsFrom = 0;
		selected = -1;
		numBlocks = 0;
		operands.truncate(0);
		ints.truncate(0);
		floats.truncate(0);
		strings.truncate(0);
		blocks.truncate(0);
		values.truncate(0);
		valueNames.truncate(0);
		argumentIds.truncate(0);
		bindingIdentities.truncate(0);
		bindingNames.truncate(0);
		bindings.truncate(0);
		declaredBy.truncate(0);
		undefinedOperands = false;
	}

	/**
	 * Empties the builder for a copy of `source`: the new body keeps its arguments, and every value of it under the same id, name
	 * and type, so rows can be copied as they are. Rows, blocks and bindings start empty.
	 */
	public function startFrom(source:IrBody):Void
		startFromWithNames(source, true);

	function startFromWithNames(source:IrBody, copyNames:Bool):Void {
		reset();
		var limit = source.valueLimit();
		for (id in 0...limit)
			values.push2(source.valueTypeId(IrValueId.of(id)), -1);
		if (copyNames)
			for (name in source.valueNamesForPack())
				valueNames.push(name);
		for (index in 0...source.argumentCount())
			argumentIds.push(source.argument(index));
	}

	/** Appends `id` to the operands of the row being built. */
	public inline function operandId(id:IrValueId):Void
		operands.push(id);

	/**
	 * Appends `source`'s row `row` unchanged but for its operands, each replaced by `substitution[id]` when that is not -1 (when
	 * a substitution is given). Its pool entries are copied, so the row means here what it meant there.
	 */
	public function copyRow(source:IrBody, row:Int, ?substitution:Array<Int>):Void {
		var srcBase = row * ROW_STRIDE;
		var range = source.rowDataCell(srcBase + ROW_OPERANDS),
			start = source.rangeStart(range),
			end = start + source.rangeCount(range);
		for (index in start...end) {
			var id = source.operandPoolCell(index);
			if (substitution != null && id < substitution.length && substitution[id] >= 0)
				id = substitution[id];
			operands.push(id);
		}
		this.row(source.opcode(row), source.rowDataCell(srcBase), copyAux(source, row),
			IrPosition.ofInt(source.rowDataCell(srcBase + ROW_POS)));
	}

	/** `source`'s row's auxiliary field, its pool entries copied to this builder's pools. */
	public function copyAux(source:IrBody, row:Int):Int {
		var aux = source.aux(row);
		return switch source.opcode(row).aux() {
			case FloatIndex:
				floats.push(source.floats[aux]);
				floats.length - 1;
			case StringIndex:
				strings.push(source.string(row));
				strings.length - 1;
			case IntRun, SymbolRun, SymbolPair:
				copyInts(source, aux, source.runLength(row));
			case Plain, TypeId, SymbolId, SymbolFlag:
				aux;
		};
	}

	function copyInts(source:IrBody, start:Int, count:Int):Int {
		var result = ints.length;
		for (index in start...start + count)
			ints.push(source.intsCell(index));
		return result;
	}

	/** Appends `source`'s debug binding `index`, its value replaced by `value`. */
	public function copyBinding(source:IrBody, index:Int, value:IrValueId):Void {
		bindingIdentities.push(source.bindingIdentity(index));
		bindingNames.push(source.bindingName(index));
		bindings.push4(source.bindingAnchor(index), source.bindingScopeStart(index), source.bindingScopeEnd(index),
			value);
	}

	/** Gives value `id` (a new one, or one of the source's, `startFrom`) a name and a type id. */
	public function defineValue(value:IrValueId, name:String, typeId:Int):Void {
		var id:Int = value;
		valuesUpTo(id + 1);
		values[id << 1] = typeId;
		IrBodyColumns.setName(valueNames, id, name);
	}

	/**
	 * Makes the value ids run to `limit` at least, an id defined by no `defineValue` naming no value: a decoded body numbers its
	 * values as the body encoded did, so a value an edit adds has the id it had there.
	 */
	public function valuesUpTo(limit:Int):Void {
		var targetLen = limit << 1;
		while (values.length < targetLen)
			values.push2(-1, -1);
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
			retention:IrRetention, nonNullMask:Int = 0):IrBody
		return new IrBody(this, name, kind, result, inlineHint, retention, null, null, null, null, nonNullMask);

	/**
	 * Room for a body of `rows` rows, `operands` operands, `values` values and `blocks` blocks, each column sized once: for a
	 * reader that knows the body's size before it writes it (`IrBodyCodec`).
	 */
	public function reserve(rows:Int, operands:Int, values:Int, blocks:Int):Void {
		opcodes.reserve(rows);
		rowData.reserve(rows * ROW_STRIDE);
		this.operands.reserve(operands);
		this.values.reserve(values << 1);
		this.blocks.reserve(blocks * BLOCK_STRIDE);
	}

	/** The body made, with `source`'s name, kind, result and flags. */
	public function finishFrom(source:IrBody):IrBody
		return new IrBody(this, source.name, source.kind, source.result, source.inlineHint, source.retention, null,
			null, null, null, source.nonNullMask);

	/** `source` without the rows its edits unlinked or the runs they left: its blocks, rows and bindings in order, rebuilt. */
	public static function compact(source:IrBody, ?builder:IrBodyBuilder):IrBody
		return compactAs(source, source.name, source.kind, source.result, source.inlineHint, source.retention, builder);

	/** Rebuild the linked rows directly under the destination signature, including for a renamed thaw. */
	static function compactAs(source:IrBody, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?builder:IrBodyBuilder):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		var shareNames = source.draftOf == null;
		builder.startFromWithNames(source, !shareNames);
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				builder.copyRow(source, row);
				row = source.nextRow(row);
			}
		}
		if (shareNames) {
			for (index in 0...source.bindingCount())
				builder.bindings.push4(source.bindingAnchor(index), source.bindingScopeStart(index),
					source.bindingScopeEnd(index), source.bindingValue(index));
		} else {
			for (index in 0...source.bindingCount())
				builder.copyBinding(source, index, source.bindingValue(index));
		}
		// The copy keeps every value and binding as it was, so its names are `source`'s: it shares them rather than copy them.
		return new IrBody(builder, name, kind, result, inlineHint, retention, null, null, null,
			shareNames ? source : null, source.nonNullMask);
	}

	/** Copies the linked rows and their values. The caller adds bindings before finishing the compact body. */
	public function beginReferenced(source:IrBody):Void {
		reset();
		for (index in 0...source.argumentCount())
			argumentIds.push(declareFrom(source, source.argument(index)));
		for (block in 0...source.blockCount()) {
			beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				for (index in 0...source.operandCount(row))
					operands.push(declareFrom(source, source.operand(row, index)));
				var output = source.output(row);
				this.row(source.opcode(row), output.exists() ? declareFrom(source, output) : -1,
					copyAux(source, row), source.position(row));
				row = source.nextRow(row);
			}
		}
	}

	/** `source`'s value `id`, declared here with its name and type when it is not yet. */
	function declareFrom(source:IrBody, value:IrValueId):Int {
		if (!value.exists())
			throw new InternalError('IR body ${source.name} reads a value no path defines');
		var id:Int = value;
		valuesUpTo(id + 1);
		var idx = id << 1;
		if (values[idx] < 0) {
			values[idx] = source.valueTypeId(value);
			IrBodyColumns.setName(valueNames, id, source.valueName(value));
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
		var result = values.length >> 1;
		ids[id] = result;
		values.push2(source.valueTypeId(IrValueId.of(id)), -1);
		IrBodyColumns.setName(valueNames, result, source.valueName(IrValueId.of(id)));
		return result;
	}

	/** A copy of `source` with the same layout, column for column, which no edit made: freezing it keeps it as it is. */
	public static function copy(source:IrBody, ?builder:IrBodyBuilder):IrBody
		return copyAs(source, source.name, source.kind, source.result, source.inlineHint, source.retention, builder,
			source.nonNullMask);

	/**
	 * A copy of `source`, column for column, as the function `name` of `kind` returning the type with id `result`: for a pass that
	 * makes another function of a body's code and then edits it in place.
	 */
	public static function copyAs(source:IrBody, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?builder:IrBodyBuilder, nonNullMask:Int = 0):IrBody {
		if (builder == null)
			builder = new IrBodyBuilder();
		builder.reset();
		source.readOpcodes(builder.opcodes);
		builder.opcodeSet0 = source.opcodeSet0;
		builder.opcodeSet1 = source.opcodeSet1;
		builder.opcodeSet2 = source.opcodeSet2;
		source.readColumn(IrBody.ROW_DATA, builder.rowData);
		for (entry in source.wideRanges)
			builder.wideRanges.push(entry);
		source.readColumn(IrBody.OPERAND_POOL, builder.operands);
		source.readColumn(IrBody.INTS, builder.ints);
		for (value in source.floats)
			builder.floats.push(value);
		for (value in source.stringsForPack())
			builder.strings.push(value);
		source.readColumn(IrBody.BLOCKS, builder.blocks);
		builder.numBlocks = source.numBlocks;
		source.readColumn(IrBody.VALUES, builder.values);
		for (name in source.valueNamesForPack())
			builder.valueNames.push(name);
		source.readColumn(IrBody.ARGUMENT_IDS, builder.argumentIds);
		var bIds = source.bindingIdentitiesForPack(), bNames = source.bindingNamesForPack();
		for (index in 0...bIds.length) {
			builder.bindingIdentities.push(bIds[index]);
			builder.bindingNames.push(bNames[index]);
		}
		source.readColumn(IrBody.BINDINGS, builder.bindings);
		builder.operandsFrom = builder.operands.length;
		return builder.finishAs(name, kind, result, inlineHint, retention, nonNullMask);
	}

	/** Adds a block with id `id` after the others and selects it. */
	public function beginBlock(id:Int):Void {
		addBlock(id);
		selected = numBlocks - 1;
	}

	/** Adds a block with id `id` after the others, leaving the selection as it is. */
	public function addBlock(id:Int):Void {
		blocks.push3(id, -1, -1);
		numBlocks++;
	}

	/** Makes the rows that follow go to block `block` (an index). */
	public inline function selectBlock(block:Int):Void
		selected = block;

	/** How many rows the selected block has, its terminator left out. */
	public function selectedInstructionCount():Int {
		var count = 0, row = blocks[selected * BLOCK_STRIDE + BLOCK_FIRST];
		while (row >= 0) {
			var opcode:IrOpcode = opcodes[row];
			if (!opcode.isTerminator())
				count++;
			row = rowData[row * ROW_STRIDE + ROW_NEXT];
		}
		return count;
	}

	/** Whether the selected block ends with a terminator. */
	public inline function selectedTerminated():Bool
		return terminated(selected);

	/** Whether block `block` (an index) ends with a terminator. */
	public function terminated(block:Int):Bool {
		var last = blocks[block * BLOCK_STRIDE + BLOCK_LAST];
		if (last < 0)
			return false;
		var opcode:IrOpcode = opcodes[last];
		return opcode.isTerminator();
	}

	/** The last row of block `block` (an index) so far, or -1. */
	public inline function lastRow(block:Int):Int
		return blocks[block * BLOCK_STRIDE + BLOCK_LAST];

	/** Where row `row` comes from. */
	public inline function rowPosition(row:Int):IrPosition
		return IrPosition.ofInt(rowData[row * ROW_STRIDE + ROW_POS]);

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
		var idx = id << 1, typeId = values[idx];
		if (typeId < 0) {
			values[idx] = this.typeId(value.type);
			IrBodyColumns.setName(valueNames, id, value.name);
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
		var row = opcodes.length, bBase = selected * BLOCK_STRIDE, previous = blocks[bBase + BLOCK_LAST];
		if (output >= 0 && values[(output << 1) | 1] < 0)
			values[(output << 1) | 1] = row;
		if (previous >= 0)
			rowData[previous * ROW_STRIDE + ROW_NEXT] = row;
		else
			blocks[bBase + BLOCK_FIRST] = row;
		blocks[bBase + BLOCK_LAST] = row;
		switch opcode.setWord() {
			case 0: opcodeSet0 |= opcode.setBit();
			case 1: opcodeSet1 |= opcode.setBit();
			case 2: opcodeSet2 |= opcode.setBit();
			default: throw new compiler.core.InternalError('Opcode ${opcode.name()} is past the opcode set');
		}
		opcodes.push(opcode);
		rowData.push6(output, aux, position.toInt(), rangeWord(operandsFrom, operands.length), previous, -1);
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
		var start = operands.length, rBase = row * ROW_STRIDE;
		rowData[rBase + ROW_AUX] = ints.length;
		for (input in inputs) {
			operands.push(value(input.value));
			ints.push(input.block);
		}
		rowData[rBase + ROW_OPERANDS] = rangeWord(start, operands.length);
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
		bindings.push4(anchor, scopeStart, scopeEnd, value);
	}

	/** Where the next entry of the int pool goes: the auxiliary field of a row whose run starts there. */
	public inline function poolStart():Int
		return ints.length;

	/** Appends `value` to the int pool and gives its index. */
	public inline function int(value:Int):Int {
		ints.push(value);
		return ints.length - 1;
	}

	/** Appends two symbol ids to the int pool and gives the run's start (`IrAux.SymbolPair`). */
	public inline function symbolPair(first:IrSymbol, second:IrSymbol):Int
		return symbolIdPair(first.id, second.id);

	/** Appends two raw symbol ids to the int pool and gives the run's start (`IrAux.SymbolPair`). */
	public inline function symbolIdPair(first:Int, second:Int):Int {
		var start = int(first);
		int(second);
		return start;
	}

	public inline function binding(binding:IrDebugBinding):Void
		bindValue(binding.identity, binding.name, binding.anchor, binding.scopeStart, binding.scopeEnd, binding.value);

	public function bindValue(identity:String, name:String, anchor:Int, start:Int, end:Int, bound:IrValue):Void {
		bindingIdentities.push(identity);
		bindingNames.push(name);
		bindings.push4(anchor, start, end, value(bound));
	}

	/** Drops the bindings after the first `count`: a builder that makes another function from the same rows. */
	public function truncateBindings(count:Int):Void {
		bindingIdentities.truncate(count);
		bindingNames.truncate(count);
		bindings.truncate(count << 2);
	}

	public function finish(name:String, kind:IrFunctionKind, result:IrType, inlineHint:Bool,
			retention:IrRetention, nonNullMask:Int = 0):IrBody
		return new IrBody(this, name, kind, typeId(result), inlineHint, retention, null, null, null, null, nonNullMask);

	/**
	 * A body in this builder's own block (`draftBlock`) and over its own pools of floats and strings, not copies, for an owner
	 * that edits it and copies what it keeps before the builder is used again: its edits grow the builder's block and pools, which
	 * the next draft reuses. Nothing may hold it after that copy, and it is never frozen or released.
	 */
	public function draft(name:String, kind:IrFunctionKind, result:IrType, inlineHint:Bool,
			retention:IrRetention, nonNullMask:Int = 0):IrBody
		return new IrBody(null, name, kind, typeId(result), inlineHint, retention, null, this, null, null, nonNullMask);

	inline function symbol(name:String):Int
		return symbolId(name);

	function operands2(a:IrValue, b:IrValue):Void {
		operand(a);
		operand(b);
	}

	function operandList(values:ReadonlyArray<IrValue>):Void {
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

	public function binary(opcode:IrOpcode, output:IrValue, left:IrValue, right:IrValue, where:IrPosition,
			aux = 0):Void {
		operands2(left, right);
		row(opcode, value(output), aux, where);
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
	public function call(opcode:IrOpcode, output:IrValue, callee:Null<IrValue>,
			arguments:ReadonlyArray<IrValue>, aux:Int,
			where:IrPosition):Void {
		if (callee != null)
			operand(callee);
		operandList(arguments);
		row(opcode, value(output), aux, where);
	}

	public function methodCall(output:IrValue, object:IrValue, name:String, arguments:ReadonlyArray<IrValue>,
			terminal:Bool,
			where:IrPosition):Void {
		methodCallSymbol(output, object, symbol(name), arguments, terminal, where);
	}

	/** `methodCall` with a pre-interned `IrSymbol` id, avoiding string hashing and map lookup. */
	public function methodCallSymbol(output:IrValue, object:IrValue, symbolId:Int, arguments:ReadonlyArray<IrValue>,
			terminal:Bool, where:IrPosition):Void {
		operand(object);
		operandList(arguments);
		row(IrOpcode.MethodCall, value(output), symbolId << 1 | (terminal ? 1 : 0), where);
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

	public function makeEnum(output:IrValue, name:String, constructor:Int, arguments:ReadonlyArray<IrValue>,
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
