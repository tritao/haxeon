package compiler.ir.model;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.model.Ir;
import compiler.ir.model.IrColumn.IrColumnPacker;
import compiler.ir.model.IrFunction;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.SourceLocation;

/**
 * A function body as a table (docs/design/IR_CORE_COLUMNS.md): one row per instruction or terminator with its 1-byte opcode
 * (`opcodes`) and 7 interleaved 32-bit fields (`rowData`: output value or none, auxiliary field, position (`IrPosition`), operand
 * start/end in `operandPool`, and previous/next row of its block), blocks as 3 interleaved fields (`blocks`: id, first row, last
 * row), values as 2 interleaved fields (`values`: type id, defining row), debug bindings as 4 interleaved fields (`bindings`:
 * anchor, scope start, scope end, value), plus `operandPool`, `ints`, and `argumentIds`.
 *
 * All non-empty integer columns of a built or decoded body are packed into ONE contiguous pointer-free collector block via
 * `IrColumnPacker`, while empty columns share `EMPTY_COLUMN` so every body holds at most one `NOPTR` integer slab and a handful
 * of `Span` views.
 *
 * Passes edit a body in place. Rows never move: a removed row is unlinked, an added one appended and linked where it goes, and a
 * phi that gains inputs moves its runs to the end of the pools. So every walk follows the links (`firstRow`, `nextRow`), never a
 * range of row numbers. A body a cache holds is frozen (`freeze`): editing it is an internal error, and a pass that would change
 * it changes a copy (`thaw`). One no cache holds is owned by the stage that has it, which edits it in place (`forEditing`).
 *
 * The auxiliary field by opcode: a constant (`ConstInt`, `ConstBool` 0 or 1, `MemoryStore` size, `MemoryLoad` and
 * `SpanGet` size << 1 | signed, `Jump` target); an index into the float or string pool (`ConstFloat`, `ConstString`); a type id (`TypeValue`, the intrinsics);
 * a symbol id (`Call`, `StaticClosure`, `InstanceClosure`, `CNativeCall`, `GlobalGet`, `GlobalSet`, `NewObject`, `FieldGet`,
 * `FieldSet`, `StructureGet`, `StructureSet`; `MethodCall` as symbol << 1 | terminal receiver); or the start of a run in the
 * int pool: `Phi` one predecessor block per operand, `StaticDataAddress` [count, bytes], `BeginTry` [catch, after, preserve], `EndTry` [catch, preserve], `MakeEnum`
 * [type symbol, constructor], `EnumField` [constructor, field], `Branch` [when true, when false], `Switch` [otherwise, count,
 * targets]. Operands are the row's input values, in a fixed order per opcode, the output left out.
 */
@:allow(compiler.ir.model.IrBodyBuilder)
@:allow(compiler.ir.codec.IrBodyCodec)
@:nullSafety(Strict)
class IrBody {
	/** The `nextRow` of a row no block holds any more. */
	static inline final UNLINKED = -2;

	static inline final ROW_STRIDE = 7;
	static inline final ROW_OUTPUT = 0;
	static inline final ROW_AUX = 1;
	static inline final ROW_POS = 2;
	static inline final ROW_OP_START = 3;
	static inline final ROW_OP_END = 4;
	static inline final ROW_PREV = 5;
	static inline final ROW_NEXT = 6;

	static inline final BLOCK_STRIDE = 3;
	static inline final BLOCK_ID = 0;
	static inline final BLOCK_FIRST = 1;
	static inline final BLOCK_LAST = 2;

	static inline final VALUE_STRIDE = 2;
	static inline final VALUE_TYPE = 0;
	static inline final VALUE_ROW = 1;

	static inline final BINDING_STRIDE = 4;
	static inline final BINDING_ANCHOR = 0;
	static inline final BINDING_START = 1;
	static inline final BINDING_END = 2;
	static inline final BINDING_VALUE = 3;

	public final name:String;
	public final kind:IrFunctionKind;
	public final inlineHint:Bool;
	public var retention(default, null):IrRetention;

	/** The type id of the function's result. */
	public var result(default, null):Int;

	/** Whether a cache may hold this body: then it is never edited again. */
	public var frozen(default, null) = false;

	/**
	 * Whether an edit was made since the body was made (encoded, compacted, copied): one without is row for row what it was made
	 * from. An edit may leave unlinked rows or garbage runs, which a compaction drops.
	 */
	public var edited(default, null) = false;

	/** The edits made to this body, counted: a pass that edits a body in place compares the count to know whether it changed it. */
	public var edits(default, null) = 0;

	/**
	 * The opcodes the body may hold, a bit each in three words (`IrOpcode.setWord`): set as rows are made or changed, never cleared
	 * by an edit that drops a row, so a clear bit means no row has the opcode, and a pass that looks only at rows of opcodes the
	 * body cannot hold skips it unread.
	 */
	var opcodeSet0 = 0;

	var opcodeSet1 = 0;
	var opcodeSet2 = 0;

	/** Number of blocks in `blocks` (`blocks.length / BLOCK_STRIDE`), cached to avoid division. */
	var numBlocks = 0;

	// The columns (packed into one contiguous NOPTR slab when built/decoded/unshared).
	var opcodes:IrByteColumn;
	var rowData:IrColumn;
	var operandPool:IrColumn;
	var ints:IrColumn;
	var blocks:IrColumn;
	var values:IrColumn;
	var argumentIds:IrColumn;
	var bindings:IrColumn;
	var floats:Array<Float>;
	var strings:Array<String>;
	var valueNames:Array<String>;
	var bindingIdentities:Array<String>;
	var bindingNames:Array<String>;

	/** Whether the columns are a frozen body's, which the first edit copies (`unshare`): a thaw that is never edited copies nothing. */
	var sharing = false;

	/** How many bodies share this one's columns (made with `shared`): its blocks are not its alone while any does. */
	var lends = 0;

	/** The body whose columns this one shares, until it copies them (`unshare`) or lets them go (`release`). */
	var lender:Null<IrBody> = null;

	/** Where the operands of the row being made (`beginRow`) start in the operand pool. */
	var rowOperandsFrom = 0;

	/** By value id, the value that replaces it (`alias`), or -1; null when the body has no alias. */
	var aliases:Null<Array<Int>> = null;

	/** The trial open on this body (`beginTrial`), or null. */
	var trial:Null<IrBodyTrial> = null;

	/**
	 * Packs the builder's columns into one contiguous slab at their exact size, or borrows them as they are when `borrow`
	 * (`IrBodyBuilder.draft`); or, given a frozen body `shared`, takes its columns as they are; or packs the columns a store
	 * held (`ofColumns`) into one contiguous slab.
	 */
	function new(builder:Null<IrBodyBuilder>, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?shared:IrBody, borrow = false, ?stored:IrBodyColumns) {
		this.name = name;
		this.kind = kind;
		this.result = result;
		this.inlineHint = inlineHint;
		this.retention = retention;
		if (shared != null) {
			opcodeSet0 = shared.opcodeSet0;
			opcodeSet1 = shared.opcodeSet1;
			opcodeSet2 = shared.opcodeSet2;
			numBlocks = shared.numBlocks;
			shared.lends++;
			lender = shared;
			opcodes = shared.opcodes;
			rowData = shared.rowData;
			operandPool = shared.operandPool;
			ints = shared.ints;
			blocks = shared.blocks;
			values = shared.values;
			argumentIds = shared.argumentIds;
			bindings = shared.bindings;
			floats = shared.floats;
			strings = shared.strings;
			valueNames = shared.valueNames;
			bindingIdentities = shared.bindingIdentities;
			bindingNames = shared.bindingNames;
		} else if (stored != null) {
			var rowCount = stored.opcodes.length,
				blockCount = stored.blockIds.length,
				valueCount = stored.valueTypes.length,
				bindingCount = stored.bindingValues.length;
			numBlocks = blockCount;
			opcodes = rowCount == 0 ? EMPTY_BYTES : stored.opcodes;
			floats = stored.floats.length == 0 ? EMPTY_FLOATS : stored.floats;
			strings = stored.strings.length == 0 ? EMPTY_STRINGS : stored.strings;
			valueNames = stored.valueNames.length == 0 ? EMPTY_STRINGS : stored.valueNames;
			bindingIdentities = stored.bindingIdentities.length == 0 ? EMPTY_STRINGS : stored.bindingIdentities;
			bindingNames = stored.bindingNames.length == 0 ? EMPTY_STRINGS : stored.bindingNames;

			var total = rowCount * ROW_STRIDE + stored.operands.length + stored.ints.length
				+ blockCount * BLOCK_STRIDE + valueCount * VALUE_STRIDE + stored.argumentIds.length
				+ bindingCount * BINDING_STRIDE;
			var packer = new IrColumnPacker(total);
			rowData = rowCount == 0 ? EMPTY_COLUMN : packer.reserveSlice(rowCount * ROW_STRIDE);
			operandPool = stored.operands.length == 0 ? EMPTY_COLUMN : packer.pack(stored.operands);
			ints = stored.ints.length == 0 ? EMPTY_COLUMN : packer.pack(stored.ints);
			blocks = blockCount == 0 ? EMPTY_COLUMN : packer.reserveSlice(blockCount * BLOCK_STRIDE);
			values = valueCount == 0 ? EMPTY_COLUMN : packer.reserveSlice(valueCount * VALUE_STRIDE);
			argumentIds = stored.argumentIds.length == 0 ? EMPTY_COLUMN : packer.pack(stored.argumentIds);
			bindings = bindingCount == 0 ? EMPTY_COLUMN : packer.reserveSlice(bindingCount * BINDING_STRIDE);

			for (v in 0...valueCount) {
				var base = v << 1;
				values[base] = stored.valueTypes[v];
				values[base | 1] = -1;
			}
			var row = 0;
			for (block in 0...blockCount) {
				var bBase = block * BLOCK_STRIDE;
				blocks[bBase] = stored.blockIds[block];
				var first = row, end = row + stored.blockRows[block];
				blocks[bBase + BLOCK_FIRST] = first < end ? first : -1;
				blocks[bBase + BLOCK_LAST] = first < end ? end - 1 : -1;
				while (row < end) {
					var rBase = row * ROW_STRIDE;
					var output = stored.outputs[row];
					rowData[rBase] = output;
					rowData[rBase + ROW_AUX] = stored.auxes[row];
					rowData[rBase + ROW_POS] = stored.positions[row];
					rowData[rBase + ROW_OP_START] = row == 0 ? 0 : stored.operandEnds[row - 1];
					rowData[rBase + ROW_OP_END] = stored.operandEnds[row];
					rowData[rBase + ROW_PREV] = row > first ? row - 1 : -1;
					rowData[rBase + ROW_NEXT] = row + 1 < end ? row + 1 : -1;
					if (output >= 0 && values[(output << 1) | 1] < 0)
						values[(output << 1) | 1] = row;
					mark(opcodes[row]);
					row++;
				}
			}
			for (index in 0...bindingCount) {
				var base = index << 2;
				bindings[base] = stored.bindingAnchors[index];
				bindings[base | 1] = stored.bindingStarts[index];
				bindings[base | 2] = stored.bindingEnds[index];
				bindings[base | 3] = stored.bindingValues[index];
			}

			releaseColumn(stored.outputs);
			releaseColumn(stored.auxes);
			releaseColumn(stored.positions);
			releaseColumn(stored.operandEnds);
			releaseColumn(stored.operands);
			releaseColumn(stored.ints);
			releaseColumn(stored.blockIds);
			releaseColumn(stored.blockRows);
			releaseColumn(stored.valueTypes);
			releaseColumn(stored.argumentIds);
			releaseColumn(stored.bindingAnchors);
			releaseColumn(stored.bindingStarts);
			releaseColumn(stored.bindingEnds);
			releaseColumn(stored.bindingValues);
		} else {
			if (builder == null)
				throw new InternalError('IR body $name has neither a builder nor a body to share');
			opcodeSet0 = builder.opcodeSet0;
			opcodeSet1 = builder.opcodeSet1;
			opcodeSet2 = builder.opcodeSet2;
			numBlocks = builder.numBlocks;
			if (borrow) {
				opcodes = builder.opcodes;
				rowData = builder.rowData;
				operandPool = builder.operands;
				ints = builder.ints;
				blocks = builder.blocks;
				values = builder.values;
				argumentIds = builder.argumentIds;
				bindings = builder.bindings;
				floats = builder.floats;
				strings = builder.strings;
				valueNames = builder.valueNames;
				bindingIdentities = builder.bindingIdentities;
				bindingNames = builder.bindingNames;
			} else {
				opcodes = builder.opcodes.length == 0 ? EMPTY_BYTES : builder.opcodes.copy();
				floats = builder.floats.length == 0 ? EMPTY_FLOATS : builder.floats.copy();
				strings = builder.strings.length == 0 ? EMPTY_STRINGS : builder.strings.copy();
				valueNames = builder.valueNames.length == 0 ? EMPTY_STRINGS : builder.valueNames.copy();
				bindingIdentities = builder.bindingIdentities.length == 0
					? EMPTY_STRINGS : builder.bindingIdentities.copy();
				bindingNames = builder.bindingNames.length == 0 ? EMPTY_STRINGS : builder.bindingNames.copy();
				rowData = builder.rowData.length == 0 ? EMPTY_COLUMN : builder.rowData.copy();
				operandPool = builder.operands.length == 0 ? EMPTY_COLUMN : builder.operands.copy();
				var total = builder.ints.length + builder.blocks.length + builder.values.length
					+ builder.argumentIds.length + builder.bindings.length;
				if (total == 0) {
					ints = EMPTY_COLUMN;
					blocks = EMPTY_COLUMN;
					values = EMPTY_COLUMN;
					argumentIds = EMPTY_COLUMN;
					bindings = EMPTY_COLUMN;
				} else {
					var packer = new IrColumnPacker(total);
					ints = packOrEmpty(packer, builder.ints);
					blocks = packOrEmpty(packer, builder.blocks);
					values = packOrEmpty(packer, builder.values);
					argumentIds = packOrEmpty(packer, builder.argumentIds);
					bindings = packOrEmpty(packer, builder.bindings);
				}
			}
		}
	}

	static final EMPTY_BYTES = new IrByteColumn();
	static final EMPTY_COLUMN = new IrColumn();
	static final EMPTY_FLOATS:Array<Float> = [];
	static final EMPTY_STRINGS:Array<String> = [];

	static inline function packOrEmpty(packer:IrColumnPacker, source:IrColumn):IrColumn
		return source.length == 0 ? EMPTY_COLUMN : packer.pack(source);

	/**
	 * A frozen body over the columns a store held (`IrBodyCodec`), packed into one contiguous slab. Its rows are in block order,
	 * each linked to the next in its block, and each row's operands start where the row before's end: the links, operand starts,
	 * block bounds, value rows and opcode set are made from them.
	 */
	public static function ofColumns(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention,
			stored:IrBodyColumns):IrBody {
		var body = new IrBody(null, name, kind, result, inlineHint, retention, null, false, stored);
		body.frozen = true;
		return body;
	}

	static inline function releaseColumn(column:IrColumn):Void
		if (column.length > 0)
			column.release();

	static inline function releaseBodyColumn(column:IrColumn, slabFreed:Bool):Bool
		return column == EMPTY_COLUMN ? slabFreed : column.releaseOrFreeSlab(slabFreed);

	/**
	 * This frozen body with auxiliary field `values[i]` in row `rows[i]`, frozen: it shares every other column with this one.
	 * For a field that stays meaningful for the row's opcode, a constant or a symbol id.
	 */
	public function withAuxes(rows:Array<Int>, values:Array<Int>):IrBody {
		if (!frozen)
			throw new InternalError('IR body $name is not frozen, so another body cannot share its columns');
		var result = new IrBody(null, name, kind, this.result, inlineHint, retention, this);
		result.rowData = rowData.length == 0 ? EMPTY_COLUMN : rowData.copy();
		for (index in 0...rows.length)
			result.rowData[rows[index] * ROW_STRIDE + ROW_AUX] = values[index];
		result.frozen = true;
		return result;
	}

	/**
	 * This body with `retention`: itself, changed in place, when no cache holds it; else a frozen body that shares every column
	 * with this one.
	 */
	public function withRetention(retention:IrRetention):IrBody {
		if (!frozen) {
			edited = true;
			edits++;
			this.retention = retention;
			return this;
		}
		var result = new IrBody(null, name, kind, this.result, inlineHint, retention, this);
		result.frozen = true;
		return result;
	}

	// Rows.

	/** Every row number is below it, linked or not: it sizes a table indexed by row. */
	public inline function rowLimit():Int
		return opcodes.length;

	public inline function opcode(row:Int):IrOpcode
		return opcodes[row];

	/** Whether a row of the body may have `opcode`: false only when none has. */
	public inline function mayContain(opcode:IrOpcode):Bool
		return (switch opcode.setWord() {
			case 0: opcodeSet0;
			case 1: opcodeSet1;
			default: opcodeSet2;
		}) & opcode.setBit() != 0;

	/** Adds `opcode` to the opcodes the body may hold. */
	inline function mark(opcode:IrOpcode):Void
		switch opcode.setWord() {
			case 0: opcodeSet0 |= opcode.setBit();
			case 1: opcodeSet1 |= opcode.setBit();
			case 2: opcodeSet2 |= opcode.setBit();
			default: throw new InternalError('Opcode ${opcode.name()} is past the opcode set');
		}

	/** The value the row defines; one that does not `exist` when it defines none. */
	public inline function output(row:Int):IrValueId
		return IrValueId.of(rowData[row * ROW_STRIDE]);

	public inline function operandCount(row:Int):Int {
		var base = row * ROW_STRIDE;
		return rowData[base + ROW_OP_END] - rowData[base + ROW_OP_START];
	}

	/** The row's operand `index`. */
	public inline function operand(row:Int, index:Int):IrValueId
		return IrValueId.of(operandPool[rowData[row * ROW_STRIDE + ROW_OP_START] + index]);

	public inline function aux(row:Int):Int
		return rowData[row * ROW_STRIDE + ROW_AUX];

	/** How many entries the row's run in the int pool has: 0 unless its auxiliary field starts one (`IrOpcode.aux`). */
	public function runLength(row:Int):Int
		return switch opcode(row) {
			case IrOpcode.Phi: operandCount(row);
			case IrOpcode.StaticDataAddress: 1 + ints[aux(row)];
			case IrOpcode.BeginTry: 3;
			case IrOpcode.ConstInt64: 2;
			case IrOpcode.Switch: 2 + ints[aux(row) + 1];
			case IrOpcode.EndTry, IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.Branch, IrOpcode.StructureGet,
				IrOpcode.StructureSet: 2;
			default: 0;
		};

	/** Entry `index` of the row's run in the int pool, for the opcodes whose auxiliary field starts one. */
	public inline function auxInt(row:Int, index:Int):Int
		return ints[rowData[row * ROW_STRIDE + ROW_AUX] + index];

	/** Where the row comes from. */
	public inline function position(row:Int):IrPosition
		return IrPosition.ofInt(rowData[row * ROW_STRIDE + ROW_POS]);

	/** The row's position as an object, made for a reader of objects. */
	public inline function provenance(row:Int):SourceProvenance
		return position(row).provenance();

	/** The location of the first instruction that has one, in block order, read from the rows without decoding them. */
	public function firstLocation():Null<SourceLocation> {
		for (block in 0...numBlocks) {
			var terminator = terminatorRow(block), row = firstRow(block);
			while (row >= 0 && row != terminator) {
				var position = position(row);
				if (position.located())
					return position.location();
				row = nextRow(row);
			}
		}
		return null;
	}

	/** Each position of an instruction that has a location, in block order, read from the rows without decoding them. */
	public function eachLocated(visit:IrPosition->Void):Void
		for (block in 0...numBlocks) {
			var terminator = terminatorRow(block), row = firstRow(block);
			while (row >= 0 && row != terminator) {
				var position = position(row);
				if (position.located())
					visit(position);
				row = nextRow(row);
			}
		}

	public inline function float(row:Int):Float
		return floats[aux(row)];

	public inline function string(row:Int):String
		return strings[aux(row)];

	/** The name a row refers to, for the opcodes whose auxiliary field is a symbol id. */
	public function symbol(row:Int):IrSymbol
		return IrSymbol.at(switch opcode(row) {
			case IrOpcode.MethodCall: aux(row) >> 1;
			case IrOpcode.MakeEnum, IrOpcode.StructureGet, IrOpcode.StructureSet: auxInt(row, 0);
			default: aux(row);
		});

	/** The type a `TypeValue` row or an intrinsic names. */
	public inline function typeOperand(row:Int):IrType
		return IrTypeIds.type(aux(row));

	/** The operation of an intrinsic row, or null for another row. */
	public function intrinsic(row:Int):Null<IrIntrinsic>
		return switch opcode(row) {
			case IrOpcode.EnumDynamicBox: EnumDynamicBox(typeOperand(row));
			case IrOpcode.EnumDynamicView: EnumDynamicView(typeOperand(row));
			case IrOpcode.EnumTagBox: EnumTagBox(typeOperand(row));
			case IrOpcode.EnumTagUnbox: EnumTagUnbox(typeOperand(row));
			case IrOpcode.InlineEnumBox: InlineEnumBox(typeOperand(row));
			case IrOpcode.InlineEnumUnbox: InlineEnumUnbox(typeOperand(row));
			default: null;
		};

	/** How many blocks a terminator row can go to. */
	public function successorCount(row:Int):Int
		return switch opcode(row) {
			case IrOpcode.Jump: 1;
			case IrOpcode.Branch: 2;
			case IrOpcode.Switch: auxInt(row, 1) + 1;
			default: 0;
		};

	/** The block id of a terminator's successor `index`; a switch's targets come first, then its otherwise. */
	public function successor(row:Int, index:Int):Int
		return switch opcode(row) {
			case IrOpcode.Jump: aux(row);
			case IrOpcode.Branch: auxInt(row, index);
			case IrOpcode.Switch: index < auxInt(row, 1) ? auxInt(row, 2 + index) : auxInt(row, 0);
			default: throw new InternalError('IR body row $row has no successors');
		};

	/** The rows, block by block in layout order, each block's terminator last: for a pass that reads them all and edits none. */
	public inline function rows():IrBodyRows
		return new IrBodyRows(this);

	/** The row after `row` in its block, or -1 after the last. */
	public inline function nextRow(row:Int):Int
		return rowData[row * ROW_STRIDE + ROW_NEXT];

	/** The row before `row` in its block, or -1 before the first. */
	public inline function previousRow(row:Int):Int
		return rowData[row * ROW_STRIDE + ROW_PREV];

	// Blocks, in layout order.

	public inline function blockCount():Int
		return numBlocks;

	public inline function blockId(block:Int):Int
		return blocks[block * BLOCK_STRIDE];

	/** The block's first row, or -1 when it has none. */
	public inline function firstRow(block:Int):Int
		return blocks[block * BLOCK_STRIDE + BLOCK_FIRST];

	/** The block's last row, or -1 when it has none. */
	public inline function lastRow(block:Int):Int
		return blocks[block * BLOCK_STRIDE + BLOCK_LAST];

	/** The block's terminator row, or -1 when it has none yet. */
	public function terminatorRow(block:Int):Int {
		var last = lastRow(block);
		return last >= 0 && opcode(last).isTerminator() ? last : -1;
	}

	/** How many linked rows are instructions, terminators left out. */
	public function instructionCount():Int {
		var terminators = 0;
		for (block in 0...numBlocks)
			if (terminatorRow(block) >= 0)
				terminators++;
		// A body no edit touched links every row it has.
		if (!edited)
			return opcodes.length - terminators;
		var rows = 0;
		for (block in 0...numBlocks) {
			var row = firstRow(block);
			while (row >= 0) {
				rows++;
				row = nextRow(row);
			}
		}
		return rows - terminators;
	}

	/** The block's index in the layout, or -1 when it has no block with id `id`. */
	public function blockIndex(id:Int):Int {
		for (block in 0...numBlocks)
			if (blocks[block * BLOCK_STRIDE] == id)
				return block;
		return -1;
	}

	// Values.

	/** Every value id is below it: it sizes a table indexed by value. */
	public inline function valueLimit():Int
		return values.length >> 1;

	public inline function hasValue(value:IrValueId):Bool {
		var idx = (value:Int) << 1;
		return idx < values.length && values[idx] >= 0;
	}

	public inline function valueTypeId(value:IrValueId):Int
		return values[(value:Int) << 1];

	public inline function valueType(value:IrValueId):IrType
		return IrTypeIds.type(values[(value:Int) << 1]);

	/**
	 * The process-wide `SymbolId` of `value`'s named type (`Obj`, `Enum`, `EnumTag`, `Virtual`, `Abstract`),
	 * or `SymbolId.NONE` for unnamed types. Lock-free single array load.
	 */
	public inline function valueSymbolId(value:IrValueId):SymbolId
		return IrTypeIds.symbolId(values[(value:Int) << 1]);

	public inline function valueName(value:IrValueId):String
		return valueNames[value];

	/** Value `value` as an `IrValue` (its id, name and type), for code that reads values as objects. */
	public function value(value:IrValueId):IrValue
		return new IrValue(value, valueNames[value], valueType(value));

	/** The operands of `row` from `from` on, as `IrValue`s (`value`). */
	public function operandValues(row:Int, from:Int):Array<IrValue>
		return [for (index in from...operandCount(row)) this.value(operand(row, index))];

	/** The row defining the value, or -1 for an argument or a value no linked row defines. */
	public inline function definingRow(value:IrValueId):Int
		return values[((value:Int) << 1) | 1];

	public inline function argumentCount():Int
		return argumentIds.length;

	public inline function argument(index:Int):IrValueId
		return IrValueId.of(argumentIds[index]);

	// Debug bindings.

	public inline function bindingCount():Int
		return bindingIdentities.length;

	public inline function bindingValue(index:Int):IrValueId
		return IrValueId.of(bindings[(index << 2) | BINDING_VALUE]);

	public inline function bindingIdentity(index:Int):String
		return bindingIdentities[index];

	public inline function bindingName(index:Int):String
		return bindingNames[index];

	public inline function bindingAnchor(index:Int):Int
		return bindings[index << 2];

	public inline function bindingScopeStart(index:Int):Int
		return bindings[(index << 2) | BINDING_START];

	public inline function bindingScopeEnd(index:Int):Int
		return bindings[(index << 2) | BINDING_END];

	// Ownership.

	/** Whether the body has let its columns go (`release`). */
	public var released(default, null) = false;

	/**
	 * Lets the columns go, for the holder of the body's last reference once it has read it for the last time (a backend that
	 * consumes its program, `CompileOptions.keepIr`). Blocks no other body shares go back to the collector at once, to hold the
	 * next allocations; shared ones are only dropped. The body is empty after: a read of a row is out of range.
	 */
	public function release():Void {
		if (released)
			return;
		released = true;
		var shared = lender != null || lends > 0;
		stopSharing();
		if (!shared) {
			if (opcodes.length > 0)
				opcodes.release();
			var slabFreed = false;
			slabFreed = releaseBodyColumn(rowData, slabFreed);
			slabFreed = releaseBodyColumn(operandPool, slabFreed);
			slabFreed = releaseBodyColumn(ints, slabFreed);
			slabFreed = releaseBodyColumn(blocks, slabFreed);
			slabFreed = releaseBodyColumn(values, slabFreed);
			slabFreed = releaseBodyColumn(argumentIds, slabFreed);
			releaseBodyColumn(bindings, slabFreed);
		}
		numBlocks = 0;
		aliases = null;
		opcodes = EMPTY_BYTES;
		rowData = EMPTY_COLUMN;
		operandPool = EMPTY_COLUMN;
		ints = EMPTY_COLUMN;
		blocks = EMPTY_COLUMN;
		values = EMPTY_COLUMN;
		argumentIds = EMPTY_COLUMN;
		bindings = EMPTY_COLUMN;
		floats = EMPTY_FLOATS;
		strings = EMPTY_STRINGS;
		valueNames = EMPTY_STRINGS;
		bindingIdentities = EMPTY_STRINGS;
		bindingNames = EMPTY_STRINGS;
	}

	/**
	 * This body for the holder of its only reference to edit in place though it was frozen, or null when another body shares its
	 * columns: for a backend that consumes its program, where no cache holds it.
	 */
	public function claim():Null<IrBody> {
		if (lender != null || lends > 0)
			return null;
		frozen = false;
		return this;
	}

	/** Stops sharing the lender's columns, which this body copied or lets go. */
	function stopSharing():Void {
		var from = lender;
		if (from != null) {
			from.lends--;
			lender = null;
		}
	}

	/**
	 * This body, frozen, for holders that never edit it. Garbage left by edits costs only as long as the body lives: a body
	 * `retained` past this compile (a session's caches) is compacted first, so what a session keeps holds only what it reads;
	 * one the compile drops when it ends is frozen as it is.
	 */
	public function freeze(retained:Bool, ?builder:IrBodyBuilder):IrBody {
		var result = edited && retained ? IrBodyBuilder.compact(this, builder) : this;
		if (!result.frozen) {
			result.frozen = true;
			result.repackIfGrown();
			result.shareEmptyColumns();
		}
		return result;
	}

	/**
	 * When a frozen, unshared body has grown columns, trims trailing spare capacity on `rowData`/`operandPool` and repacks the
	 * 5 small columns into one exact-size slab if any of them detached from the small slab, freeing the old blocks immediately.
	 */
	function repackIfGrown():Void {
		if (lender != null || lends > 0)
			return;
		if (rowData.hasSpareCapacity()) {
			var old = rowData;
			rowData = old.length == 0 ? EMPTY_COLUMN : old.copy();
			old.release();
		}
		if (operandPool.hasSpareCapacity()) {
			var old = operandPool;
			operandPool = old.length == 0 ? EMPTY_COLUMN : old.copy();
			old.release();
		}
		if (ints.isOwned() || blocks.isOwned() || values.isOwned() || argumentIds.isOwned() || bindings.isOwned()) {
			var oldInts = ints,
				oldBlocks = blocks,
				oldValues = values,
				oldArgs = argumentIds,
				oldBindings = bindings;
			var total = oldInts.length + oldBlocks.length + oldValues.length + oldArgs.length + oldBindings.length;
			if (total == 0) {
				ints = EMPTY_COLUMN;
				blocks = EMPTY_COLUMN;
				values = EMPTY_COLUMN;
				argumentIds = EMPTY_COLUMN;
				bindings = EMPTY_COLUMN;
			} else {
				var packer = new IrColumnPacker(total);
				ints = packOrEmpty(packer, oldInts);
				blocks = packOrEmpty(packer, oldBlocks);
				values = packOrEmpty(packer, oldValues);
				argumentIds = packOrEmpty(packer, oldArgs);
				bindings = packOrEmpty(packer, oldBindings);
			}
			var slabFreed = false;
			slabFreed = releaseBodyColumn(oldInts, slabFreed);
			slabFreed = releaseBodyColumn(oldBlocks, slabFreed);
			slabFreed = releaseBodyColumn(oldValues, slabFreed);
			slabFreed = releaseBodyColumn(oldArgs, slabFreed);
			releaseBodyColumn(oldBindings, slabFreed);
		}
	}

	/** Replaces empty columns on a frozen body with shared empty singletons so retained bodies hold no idle backing arrays. */
	function shareEmptyColumns():Void {
		if (lender != null)
			return;
		var shared = lends > 0;
		inline function shareColumn(col:IrColumn):IrColumn {
			if (col.length == 0 && col != EMPTY_COLUMN) {
				if (!shared)
					col.release();
				return EMPTY_COLUMN;
			}
			return col;
		}
		if (opcodes.length == 0 && opcodes != EMPTY_BYTES) {
			if (!shared)
				opcodes.release();
			opcodes = EMPTY_BYTES;
		}
		rowData = shareColumn(rowData);
		operandPool = shareColumn(operandPool);
		ints = shareColumn(ints);
		blocks = shareColumn(blocks);
		values = shareColumn(values);
		argumentIds = shareColumn(argumentIds);
		bindings = shareColumn(bindings);
		if (floats.length == 0 && floats != EMPTY_FLOATS)
			floats = EMPTY_FLOATS;
		if (strings.length == 0 && strings != EMPTY_STRINGS)
			strings = EMPTY_STRINGS;
		if (valueNames.length == 0 && valueNames != EMPTY_STRINGS)
			valueNames = EMPTY_STRINGS;
		if (bindingIdentities.length == 0 && bindingIdentities != EMPTY_STRINGS)
			bindingIdentities = EMPTY_STRINGS;
		if (bindingNames.length == 0 && bindingNames != EMPTY_STRINGS)
			bindingNames = EMPTY_STRINGS;
		if (aliases != null && aliases.length == 0)
			aliases = null;
	}

	/** The body a pass edits for this one: this one when no cache holds it (it is not frozen), else a copy (`thaw`). */
	public inline function forEditing(?builder:IrBodyBuilder):IrBody
		return frozen ? thaw(builder) : this;

	/** A copy of this body that a pass may edit: compacted, or column for column when no edit left anything to drop. */
	public function thaw(?builder:IrBodyBuilder):IrBody {
		if (edited)
			return IrBodyBuilder.compact(this, builder);
		return thawAs(name, kind, this.result, inlineHint, retention, builder);
	}

	/**
	 * A copy of this body that a pass may edit, as the function `name` of `kind` returning the type with id `result`: for a pass
	 * that makes another function of this one's code. A frozen body that no edit made shares its columns until the first edit.
	 */
	public function thawAs(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool, retention:IrRetention,
			?builder:IrBodyBuilder):IrBody {
		if (frozen && !edited) {
			var shared = new IrBody(null, name, kind, result, inlineHint, retention, this);
			shared.sharing = true;
			return shared;
		}
		return IrBodyBuilder.copyAs(edited ? IrBodyBuilder.compact(this, builder) : this, name, kind, result,
			inlineHint,
			retention, builder);
	}

	// Edits, in place. Each requires the body not to be frozen.

	inline function editing():Void {
		if (frozen)
			throw new InternalError('IR body $name is frozen: a cache holds it, and a pass may only change a copy');
		if (sharing)
			unshare();
		edited = true;
		edits++;
	}

	/** Copies the columns this body shares with the frozen body it was thawed from into one slab, before its first edit. */
	function unshare():Void {
		sharing = false;
		stopSharing();
		opcodes = opcodes.length == 0 ? EMPTY_BYTES : opcodes.copy();
		rowData = rowData.length == 0 ? EMPTY_COLUMN : rowData.copy();
		operandPool = operandPool.length == 0 ? EMPTY_COLUMN : operandPool.copy();
		var total = ints.length + blocks.length + values.length + argumentIds.length + bindings.length;
		if (total == 0) {
			ints = EMPTY_COLUMN;
			blocks = EMPTY_COLUMN;
			values = EMPTY_COLUMN;
			argumentIds = EMPTY_COLUMN;
			bindings = EMPTY_COLUMN;
		} else {
			var packer = new IrColumnPacker(total);
			ints = packOrEmpty(packer, ints);
			blocks = packOrEmpty(packer, blocks);
			values = packOrEmpty(packer, values);
			argumentIds = packOrEmpty(packer, argumentIds);
			bindings = packOrEmpty(packer, bindings);
		}
		floats = floats.length == 0 ? EMPTY_FLOATS : floats.copy();
		strings = strings.length == 0 ? EMPTY_STRINGS : strings.copy();
		valueNames = valueNames.length == 0 ? EMPTY_STRINGS : valueNames.copy();
		bindingIdentities = bindingIdentities.length == 0 ? EMPTY_STRINGS : bindingIdentities.copy();
		bindingNames = bindingNames.length == 0 ? EMPTY_STRINGS : bindingNames.copy();
	}

	/** An edit that overwrites a pool entry or a binding, which a trial does not remember. */
	inline function overwriting():Void {
		editing();
		if (trial != null)
			throw new InternalError('IR body $name has a trial open, which could not undo this edit');
	}

	/** Unlinks `row` from block `block` (an index); its output loses its defining row. */
	public function removeRow(block:Int, row:Int):Void {
		editing();
		var rBase = row * ROW_STRIDE, bBase = block * BLOCK_STRIDE;
		var previous = rowData[rBase + ROW_PREV], next = rowData[rBase + ROW_NEXT];
		if (previous >= 0)
			rowData[previous * ROW_STRIDE + ROW_NEXT] = next;
		else if (blocks[bBase + BLOCK_FIRST] == row)
			blocks[bBase + BLOCK_FIRST] = next;
		else
			throw new InternalError('IR body row $row is not in block ${blocks[bBase]}');
		if (next >= 0)
			rowData[next * ROW_STRIDE + ROW_PREV] = previous;
		else
			blocks[bBase + BLOCK_LAST] = previous;
		rowData[rBase + ROW_PREV] = UNLINKED;
		rowData[rBase + ROW_NEXT] = UNLINKED;
		var out = rowData[rBase];
		if (out >= 0 && values[(out << 1) | 1] == row)
			values[(out << 1) | 1] = -1;
	}

	/** Removes block `block` (an index) from the layout, and its rows from the body. */
	public function removeBlock(block:Int):Void {
		editing();
		var bBase = block * BLOCK_STRIDE;
		var row = blocks[bBase + BLOCK_FIRST];
		while (row >= 0) {
			var rBase = row * ROW_STRIDE;
			var next = rowData[rBase + ROW_NEXT];
			var out = rowData[rBase];
			if (out >= 0 && values[(out << 1) | 1] == row)
				values[(out << 1) | 1] = -1;
			rowData[rBase + ROW_PREV] = UNLINKED;
			rowData[rBase + ROW_NEXT] = UNLINKED;
			row = next;
		}
		blocks.splice(bBase, BLOCK_STRIDE);
		numBlocks--;
	}

	public function setAux(row:Int, value:Int):Void {
		overwriting();
		rowData[row * ROW_STRIDE + ROW_AUX] = value;
	}

	/**
	 * Makes `row` another operation, `opcode` with auxiliary field `aux`, keeping its output and operands: for an operation
	 * whose operands are the same values in the same order, and whose auxiliary field is no run in a pool.
	 */
	public function setOperation(row:Int, opcode:IrOpcode, aux:Int):Void {
		overwriting();
		mark(opcode);
		opcodes[row] = opcode;
		rowData[row * ROW_STRIDE + ROW_AUX] = aux;
	}

	/** Sets entry `index` of the row's run in the int pool. */
	public function setAuxInt(row:Int, index:Int, value:Int):Void {
		overwriting();
		ints[rowData[row * ROW_STRIDE + ROW_AUX] + index] = value;
	}

	/** Removes input `index` of phi `row`, keeping the others in order. */
	public function removePhiInput(row:Int, index:Int):Void {
		overwriting();
		var rBase = row * ROW_STRIDE;
		var start = rowData[rBase + ROW_OP_START], end = rowData[rBase + ROW_OP_END], aux = rowData[rBase + ROW_AUX];
		for (from in index + 1...end - start) {
			operandPool[start + from - 1] = operandPool[start + from];
			ints[aux + from - 1] = ints[aux + from];
		}
		rowData[rBase + ROW_OP_END] = end - 1;
	}

	/** Adds an input to phi `row`, `value` from block `block`, after the others. */
	public function addPhiInput(row:Int, block:Int, value:IrValueId):Void {
		overwriting();
		if (operandPool == EMPTY_COLUMN)
			operandPool = new IrColumn();
		if (ints == EMPTY_COLUMN)
			ints = new IrColumn();
		var rBase = row * ROW_STRIDE;
		var start = rowData[rBase + ROW_OP_START],
			end = rowData[rBase + ROW_OP_END],
			aux = rowData[rBase + ROW_AUX],
			count = end - start;
		// The runs grow where they are when both end their pools; otherwise they move to the ends.
		if (end != operandPool.length || aux + count != ints.length) {
			var newStart = operandPool.length, newAux = ints.length;
			for (index in 0...count) {
				operandPool.push(operandPool[start + index]);
				ints.push(ints[aux + index]);
			}
			rowData[rBase + ROW_OP_START] = newStart;
			rowData[rBase + ROW_AUX] = newAux;
		}
		operandPool.push(value);
		ints.push(block);
		rowData[rBase + ROW_OP_END] = operandPool.length;
	}

	/** Sets operand `index` of `row`. */
	public function setOperand(row:Int, index:Int, value:IrValueId):Void {
		overwriting();
		operandPool[rowData[row * ROW_STRIDE + ROW_OP_START] + index] = value;
	}

	/** Makes `ids` the function's arguments, in order: for a pass that changes how the function is called. */
	public function setArguments(ids:Array<IrValueId>):Void {
		overwriting();
		argumentIds = ids.length == 0 ? EMPTY_COLUMN : IrColumn.of([for (id in ids)(id:Int)]);
	}

	/** Gives value `value` the type with id `typeId`: for a pass that changes how a type is represented. */
	public function setValueType(value:IrValueId, typeId:Int):Void {
		overwriting();
		values[(value:Int) << 1] = typeId;
	}

	/** Gives the function the result type with id `typeId`. */
	public function setResult(typeId:Int):Void {
		if (frozen)
			throw new InternalError('IR body $name is frozen: a cache holds it, and a pass may only change a copy');
		if (trial != null)
			throw new InternalError('IR body $name has a trial open, which could not undo this edit');
		edited = true;
		edits++;
		result = typeId;
	}

	/**
	 * Declares value `id` with `name` and the type with id `typeId`, for a builder that numbers the values itself; ids it skips have
	 * no type. An id already declared must keep its type.
	 */
	public function declareValue(value:IrValueId, name:String, typeId:Int):Void {
		editing();
		if (values == EMPTY_COLUMN)
			values = new IrColumn();
		if (valueNames == EMPTY_STRINGS)
			valueNames = [];
		var id:Int = value, targetLen = (id + 1) << 1;
		while (values.length < targetLen) {
			values.push2(-1, -1);
			valueNames.push("");
		}
		var idx = id << 1, known = values[idx];
		if (known < 0) {
			values[idx] = typeId;
			valueNames[id] = name;
		} else if (known != typeId && !IrTypeIdentity.same(IrTypeIds.type(known), IrTypeIds.type(typeId)))
			throw new InternalError('IR body value $id is ${IrTypeIds.type(known)} and ${IrTypeIds.type(typeId)}');
	}

	/** A new value of this body, with the next id. */
	public function newValue(name:String, typeId:Int):IrValueId {
		editing();
		if (values == EMPTY_COLUMN)
			values = new IrColumn();
		if (valueNames == EMPTY_STRINGS)
			valueNames = [];
		var id = values.length >> 1;
		values.push2(typeId, -1);
		valueNames.push(name);
		return IrValueId.of(id);
	}

	/** The id of `type` (`IrTypeIds`). */
	public inline function typeId(type:IrType):Int
		return IrTypeIds.id(type);

	/**
	 * Starts a row: its operands are the ones `pushOperand` appends until `endRow` makes it. Its auxiliary run, when it has one,
	 * starts where `pushInt` appends next.
	 */
	public function beginRow():Void {
		editing();
		rowOperandsFrom = operandPool.length;
	}

	public inline function pushOperand(value:IrValueId):Void {
		editing();
		if (operandPool == EMPTY_COLUMN)
			operandPool = new IrColumn();
		operandPool.push(value);
	}

	/** Appends `value` to the int pool and gives its index. */
	public inline function pushInt(value:Int):Int {
		editing();
		if (ints == EMPTY_COLUMN)
			ints = new IrColumn();
		ints.push(value);
		return ints.length - 1;
	}

	/** Adds a float to the pool and gives its index, for a `ConstFloat` row's auxiliary field. */
	public inline function addFloat(value:Float):Int {
		editing();
		if (floats == EMPTY_FLOATS)
			floats = [];
		floats.push(value);
		return floats.length - 1;
	}

	/** Adds a string to the pool and gives its index, for a `ConstString` row's auxiliary field. */
	public inline function addString(value:String):Int {
		editing();
		if (strings == EMPTY_STRINGS)
			strings = [];
		strings.push(value);
		return strings.length - 1;
	}

	/** Makes the row begun, unlinked: `linkBefore` or `linkAfter` puts it in a block. */
	public function endRow(opcode:IrOpcode, output:IrValueId, aux:Int, position:IrPosition):Int {
		if (opcodes == EMPTY_BYTES)
			opcodes = new IrByteColumn();
		if (rowData == EMPTY_COLUMN)
			rowData = new IrColumn();
		var row = opcodes.length;
		mark(opcode);
		opcodes.push(opcode);
		rowData.push7(output, aux, position.toInt(), rowOperandsFrom, operandPool.length, UNLINKED, UNLINKED);
		rowOperandsFrom = operandPool.length;
		return row;
	}

	/**
	 * Makes a copy of `source`'s row `row` here, unlinked: each operand and the output renamed through `values` (by source
	 * value id; -1 keeps the id), each block it names through `blocks` when given, its pool entries copied.
	 */
	public function copyRow(source:IrBody, row:Int, values:Array<Int>, ?blocks:Array<Int>):Int {
		beginRow();
		var srcBase = row * ROW_STRIDE;
		var start = source.rowData[srcBase + ROW_OP_START], end = source.rowData[srcBase + ROW_OP_END];
		if (start < end) {
			if (operandPool == EMPTY_COLUMN)
				operandPool = new IrColumn();
			for (index in start...end)
				operandPool.push(renamed(source.operandPool[index], values));
		}
		var aux = source.rowData[srcBase + ROW_AUX], opcode = source.opcode(row);
		var copied = switch opcode {
			case IrOpcode.ConstFloat: addFloat(source.floats[aux]);
			case IrOpcode.ConstString: addString(source.strings[aux]);
			case IrOpcode.StaticDataAddress: copyInts(source, aux, 1 + source.ints[aux]);
			case IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.ConstInt64, IrOpcode.StructureGet,
				IrOpcode.StructureSet: copyInts(source, aux, 2);
			case IrOpcode.Phi:
				if (ints == EMPTY_COLUMN)
					ints = new IrColumn();
				var intStart = ints.length;
				for (index in 0...end - start)
					ints.push(renamedBlock(source.ints[aux + index], blocks));
				intStart;
			case IrOpcode.BeginTry:
				var intStart = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(renamedBlock(source.ints[aux + 1], blocks));
				ints.push(source.ints[aux + 2]);
				intStart;
			case IrOpcode.EndTry:
				var intStart = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(source.ints[aux + 1]);
				intStart;
			case IrOpcode.Jump: renamedBlock(aux, blocks);
			case IrOpcode.Branch:
				var intStart = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(renamedBlock(source.ints[aux + 1], blocks));
				intStart;
			case IrOpcode.Switch:
				var intStart = pushInt(renamedBlock(source.ints[aux], blocks)), count = source.ints[aux + 1];
				ints.push(count);
				for (index in 0...count)
					ints.push(renamedBlock(source.ints[aux + 2 + index], blocks));
				intStart;
			default: aux;
		};
		var out = source.rowData[srcBase];
		return endRow(opcode, IrValueId.of(out >= 0 ? renamed(out, values) : -1), copied,
			IrPosition.ofInt(source.rowData[srcBase + ROW_POS]));
	}

	static inline function renamed(id:Int, values:Array<Int>):Int
		return id >= 0 && id < values.length && values[id] >= 0 ? values[id] : id;

	static inline function renamedBlock(id:Int, blocks:Null<Array<Int>>):Int
		return blocks == null ? id : blocks[id];

	function copyInts(source:IrBody, start:Int, count:Int):Int {
		if (ints == EMPTY_COLUMN)
			ints = new IrColumn();
		var result = ints.length;
		for (index in start...start + count)
			ints.push(source.ints[index]);
		return result;
	}

	/** Links `row`, made by `endRow` or `copyRow`, into block `block` (an index) after `after`, or first when `after` is -1. */
	public function linkAfter(block:Int, after:Int, row:Int):Void {
		editing();
		var bBase = block * BLOCK_STRIDE, rBase = row * ROW_STRIDE;
		var next = after >= 0 ? rowData[after * ROW_STRIDE + ROW_NEXT] : blocks[bBase + BLOCK_FIRST];
		rowData[rBase + ROW_PREV] = after;
		rowData[rBase + ROW_NEXT] = next;
		if (after >= 0)
			rowData[after * ROW_STRIDE + ROW_NEXT] = row;
		else
			blocks[bBase + BLOCK_FIRST] = row;
		if (next >= 0)
			rowData[next * ROW_STRIDE + ROW_PREV] = row;
		else
			blocks[bBase + BLOCK_LAST] = row;
		var out = rowData[rBase];
		if (out >= 0)
			values[(out << 1) | 1] = row;
	}

	/** Links `row` into block `block` (an index) before `before`, or last when `before` is -1. */
	public inline function linkBefore(block:Int, before:Int, row:Int):Void
		linkAfter(block, before >= 0 ? previousRow(before) : lastRow(block), row);

	/** Adds an empty block with id `id` to the layout at index `at`. */
	public function addBlock(at:Int, id:Int):Void {
		editing();
		if (blocks == EMPTY_COLUMN)
			blocks = new IrColumn();
		blocks.insert3(at * BLOCK_STRIDE, id, -1, -1);
		numBlocks++;
	}

	/** Moves `row` and every row after it in block `from` (an index) to the end of block `to`. */
	public function moveTail(from:Int, row:Int, to:Int):Void {
		editing();
		var rBase = row * ROW_STRIDE, fromBase = from * BLOCK_STRIDE, toBase = to * BLOCK_STRIDE;
		var previous = rowData[rBase + ROW_PREV], last = blocks[fromBase + BLOCK_LAST];
		if (previous >= 0)
			rowData[previous * ROW_STRIDE + ROW_NEXT] = -1;
		else
			blocks[fromBase + BLOCK_FIRST] = -1;
		blocks[fromBase + BLOCK_LAST] = previous;
		var tail = blocks[toBase + BLOCK_LAST];
		rowData[rBase + ROW_PREV] = tail;
		if (tail >= 0)
			rowData[tail * ROW_STRIDE + ROW_NEXT] = row;
		else
			blocks[toBase + BLOCK_FIRST] = row;
		blocks[toBase + BLOCK_LAST] = last;
	}

	/**
	 * Makes `replacement` stand for `value` in every row and binding that reads it. The reads change when the pass sweeps
	 * (`sweepAliases`), which it does before it returns; until then `resolve` gives what a read will become.
	 */
	public function alias(value:IrValueId, replacement:IrValueId):Void {
		editing();
		var map = aliases;
		if (map == null) {
			map = [];
			aliases = map;
		}
		var limit = valueLimit();
		if (map.length < limit) {
			var from = map.length;
			map.resize(limit);
			for (index in from...limit)
				map[index] = -1;
		}
		map[value] = replacement;
	}

	/** The value `value` stands for once the aliases are swept: itself, or the end of its chain of aliases. */
	public function resolve(value:IrValueId):IrValueId {
		var map = aliases;
		if (map == null)
			return value;
		var current:Int = value;
		while (current < map.length && map[current] >= 0)
			current = map[current];
		return IrValueId.of(current);
	}

	/** Rewrites every operand and binding that reads an aliased value to what it stands for, and forgets the aliases. */
	public function sweepAliases():Void {
		var map = aliases;
		if (map == null || map.length == 0)
			return;
		overwriting();
		for (index in 0...operandPool.length)
			operandPool[index] = resolve(IrValueId.of(operandPool[index]));
		var bCount = bindingIdentities.length;
		for (index in 0...bCount) {
			var idx = (index << 2) | BINDING_VALUE;
			bindings[idx] = resolve(IrValueId.of(bindings[idx]));
		}
		map.truncate(0);
	}

	/**
	 * Opens a trial: until `endTrial`, `rollback` brings the body back to this point. Within it rows and values may be made,
	 * linked and unlinked, blocks added, removed and split, and aliases set; an edit that overwrites a pool entry or a binding
	 * is an internal error. For a pass that only knows whether a change pays once it has made it.
	 */
	public function beginTrial(into:IrBodyTrial):Void {
		// What the body was before the trial: `editing` below marks it edited.
		into.edits = edits;
		into.edited = edited;
		editing();
		if (trial != null)
			throw new InternalError('IR body $name has a trial open already');
		trial = into;
		into.rows = opcodes.length;
		into.operands = operandPool.length;
		into.ints = ints.length;
		into.floats = floats.length;
		into.strings = strings.length;
		into.values = valueLimit();
		into.numBlocks = numBlocks;
		into.rowData.assign(rowData);
		into.blocks.assign(blocks);
		into.valueData.assign(values);
		if (aliases != null)
			IrBodyTrial.save(into.aliases, aliases);
		else
			into.aliases.truncate(0);
	}

	/** Keeps what the open trial did. */
	public function endTrial():Void {
		if (trial == null)
			throw new InternalError('IR body $name has no trial open');
		trial = null;
	}

	/** Undoes what the open trial did, and ends it. */
	public function rollback():Void {
		var saved = trial;
		if (saved == null)
			throw new InternalError('IR body $name has no trial open');
		trial = null;
		opcodes.truncate(saved.rows);
		operandPool.truncate(saved.operands);
		ints.truncate(saved.ints);
		floats.truncate(saved.floats);
		strings.truncate(saved.strings);
		valueNames.truncate(saved.values);
		if (saved.rowData.length > 0 && rowData == EMPTY_COLUMN)
			rowData = new IrColumn();
		if (rowData != EMPTY_COLUMN)
			rowData.assign(saved.rowData);
		if (saved.blocks.length > 0 && blocks == EMPTY_COLUMN)
			blocks = new IrColumn();
		if (blocks != EMPTY_COLUMN)
			blocks.assign(saved.blocks);
		numBlocks = saved.numBlocks;
		if (saved.valueData.length > 0 && values == EMPTY_COLUMN)
			values = new IrColumn();
		if (values != EMPTY_COLUMN)
			values.assign(saved.valueData);
		if (saved.aliases.length > 0) {
			var map = aliases;
			if (map == null) {
				map = [];
				aliases = map;
			}
			IrBodyTrial.save(map, saved.aliases);
		} else if (aliases != null)
			aliases.truncate(0);
		rowOperandsFrom = operandPool.length;
		edited = saved.edited;
		edits = saved.edits;
	}

	public function removeBinding(index:Int):Void {
		overwriting();
		bindingIdentities.splice(index, 1);
		bindingNames.splice(index, 1);
		bindings.splice(index << 2, BINDING_STRIDE);
	}

	/**
	 * Where this body's layout is broken, or null: each linked row is in one block and reached once, `previousRow` mirrors
	 * `nextRow`, a terminator only last, operand and int-pool runs inside their pools, a defining row for every linked output and
	 * none for an unlinked one, distinct block ids, no aliases left unswept.
	 */
	public function layoutDifference():Null<String> {
		if (aliases != null && aliases.length > 0)
			return 'aliases are left unswept';
		var totalRows = opcodes.length, totalValues = valueLimit();
		var seen:Array<Bool> = [];
		seen.resize(totalRows);
		var ids:Map<Int, Bool> = [];
		for (block in 0...numBlocks) {
			var bBase = block * BLOCK_STRIDE;
			var id = blocks[bBase];
			if (ids.exists(id))
				return 'block $id appears twice';
			ids.set(id, true);
			var row = blocks[bBase + BLOCK_FIRST], previous = -1;
			while (row >= 0) {
				if (row >= totalRows)
					return 'block $id links to row $row, past the rows';
				if (seen[row])
					return 'row $row is linked twice (block $id)';
				seen[row] = true;
				var rBase = row * ROW_STRIDE;
				if (rowData[rBase + ROW_PREV] != previous)
					return 'row $row of block $id has previous ${rowData[rBase + ROW_PREV]}, not $previous';
				if (opcode(row).isTerminator() && rowData[rBase + ROW_NEXT] != -1)
					return 'terminator row $row of block $id is not last';
				var start = rowData[rBase + ROW_OP_START], end = rowData[rBase + ROW_OP_END];
				if (start < 0 || end < start || end > operandPool.length)
					return 'row $row has operands $start...$end outside the pool';
				for (index in start...end)
					if (operandPool[index] < 0 || operandPool[index] >= totalValues
						|| values[operandPool[index] << 1] < 0)
						return 'row $row reads value ${operandPool[index]}, which the body does not have';
				var out = rowData[rBase];
				if (out >= 0 && (out >= totalValues || values[(out << 1) | 1] != row))
					return 'row $row defines value $out, whose defining row is ${out < totalValues ? values[(out << 1) | 1] : -1}';
				if (opcode(row) == IrOpcode.Phi && rowData[rBase + ROW_AUX] + (end - start) > ints.length)
					return 'phi row $row has predecessors outside the int pool';
				previous = row;
				row = rowData[rBase + ROW_NEXT];
			}
			if (blocks[bBase + BLOCK_LAST] != previous)
				return 'block $id ends at row ${blocks[bBase + BLOCK_LAST]}, not $previous';
		}
		for (value in 0...totalValues) {
			var row = values[(value << 1) | 1];
			if (row >= 0 && (row >= totalRows || !seen[row] || rowData[row * ROW_STRIDE] != value))
				return 'value $value has defining row $row, which is not linked or defines another value';
		}
		return null;
	}

	/** The arguments of the function this body is (`IrFunction.ofBody`), as values. */
	public function decodeArguments():Array<IrValue>
		return [for (id in argumentIds) new IrValue(id, valueNames[id], IrTypeIds.type(values[id << 1]))];
}

/** The rows of a body in layout order, block by block, each block's terminator last (`IrBody.rows`). */
@:nullSafety(Strict)
class IrBodyRows {
	final body:IrBody;
	var block = 0;
	var row:Int;

	public function new(body:IrBody) {
		this.body = body;
		row = body.blockCount() > 0 ? body.firstRow(0) : -1;
		skipEmpty();
	}

	function skipEmpty():Void
		while (row < 0 && ++block < body.blockCount())
			row = body.firstRow(block);

	public inline function hasNext():Bool
		return row >= 0;

	public function next():Int {
		var current = row;
		row = body.nextRow(row);
		skipEmpty();
		return current;
	}
}

/**
 * What `IrBody.beginTrial` remembers of a body for `rollback`: the sizes of its columns, and copies of the ones that edits
 * change in place.
 */
@:allow(compiler.ir.model.IrBody)
@:nullSafety(Strict)
class IrBodyTrial {
	var edited = false;
	var edits = 0;
	var rows = 0;
	var operands = 0;
	var ints = 0;
	var floats = 0;
	var strings = 0;
	var values = 0;
	var numBlocks = 0;
	final rowData = new IrColumn();
	final blocks = new IrColumn();
	final valueData = new IrColumn();
	final aliases:Array<Int> = [];

	public function new() {}

	/** Makes `into` a copy of `from`, in its own storage. */
	static function save(into:Array<Int>, from:Array<Int>):Void {
		into.resize(from.length);
		for (index in 0...from.length)
			into[index] = from[index];
	}
}

/**
 * The columns of a body as a store holds them (`IrBodyCodec`), for `IrBody.ofColumns`: rows in block order, `blockRows` rows to
 * each block, each row's operands by where they end, values, arguments and bindings by id. The reader sets every field.
 */
@:nullSafety(Off)
class IrBodyColumns {
	public var opcodes:IrByteColumn;
	public var outputs:IrColumn;
	public var auxes:IrColumn;
	public var positions:IrColumn;
	public var operandEnds:IrColumn;
	public var operands:IrColumn;
	public var ints:IrColumn;
	public var floats:Array<Float>;
	public var strings:Array<String>;
	public var blockIds:IrColumn;
	public var blockRows:IrColumn;
	public var valueTypes:IrColumn;
	public var valueNames:Array<String>;
	public var argumentIds:IrColumn;
	public var bindingIdentities:Array<String>;
	public var bindingNames:Array<String>;
	public var bindingAnchors:IrColumn;
	public var bindingStarts:IrColumn;
	public var bindingEnds:IrColumn;
	public var bindingValues:IrColumn;

	public function new() {}
}
