package compiler.ir.model;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.SourceLocation;

/**
 * A function body as a table (docs/design/IR_CORE_COLUMNS.md): one row per instruction or terminator in parallel `Int` columns
 * (opcode, output value or none, operand range in one operand pool, auxiliary field, position (`IrPosition`), and the previous and next
 * row of its block), blocks as linked lists of rows in layout order, and values as `IrValueId`s with their name, type and defining
 * row in columns indexed by id.
 *
 * Passes edit a body in place. Rows never move: a removed row is unlinked, an added one appended and linked where it goes, and a
 * phi that gains inputs moves its runs to the end of the pools. So every walk follows the links (`firstRow`, `nextRow`), never a
 * range of row numbers. A body a cache holds is frozen (`freeze`): editing it is an internal error, and a pass that would change
 * it changes a copy (`thaw`). One no cache holds is owned by the stage that has it, which edits it in place (`forEditing`).
 *
 * The auxiliary field by opcode: a constant (`ConstInt`, `ConstBool` 0 or 1, `MemoryStore` size, `MemoryLoad` and
 * `SpanGet` size << 1 | signed, `Jump` target); an index into the float or string pool (`ConstFloat`, `ConstString`); a type id (`TypeValue`, the intrinsics);
 * a symbol id (`Call`, `StaticClosure`, `InstanceClosure`, `CNativeCall`, `GlobalGet`, `GlobalSet`, `NewObject`, `FieldGet`,
 * `FieldSet`; `MethodCall` as symbol << 1 | terminal receiver); or the start of a run in the int pool: `Phi` one predecessor block
 * per operand, `StaticDataAddress` [count, bytes], `BeginTry` [catch, after, preserve], `EndTry` [catch, preserve], `MakeEnum`
 * [type symbol, constructor], `EnumField` [constructor, field], `Branch` [when true, when false], `Switch` [otherwise, count,
 * targets]. Operands are the row's input values, in a fixed order per opcode, the output left out.
 */
@:allow(compiler.ir.model.IrBodyBuilder)
@:allow(compiler.ir.codec.IrBodyCodec)
@:nullSafety(Strict)
class IrBody {
	/** The `nextRow` of a row no block holds any more. */
	static inline final UNLINKED = -2;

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
	 * The opcodes the body may hold (`IrOpcode.setBit`): set as rows are made or changed, never cleared by an edit that drops a
	 * row, so a clear bit means no row has the opcode, and a pass that looks only at rows of opcodes the body cannot hold skips
	 * it unread.
	 */
	var opcodeSet = 0;

	// The columns. A thawed copy of a body no edit touched shares its source's until its first edit (`sharing`).
	var opcodes:IrByteColumn;
	var outputs:IrColumn;
	var auxes:IrColumn;
	var positions:IrColumn;
	var operandStarts:IrColumn;
	var operandEnds:IrColumn;
	var previousRows:IrColumn;
	var nextRows:IrColumn;
	var operandPool:IrColumn;
	var ints:IrColumn;
	var floats:Array<Float>;
	var strings:Array<String>;
	var blockIds:IrColumn;
	var blockFirstRows:IrColumn;
	var blockLastRows:IrColumn;
	var valueTypes:IrColumn;
	var valueNames:Array<String>;
	var valueRows:IrColumn;
	var argumentIds:IrColumn;
	var bindingIdentities:Array<String>;
	var bindingNames:Array<String>;
	var bindingAnchors:IrColumn;
	var bindingStarts:IrColumn;
	var bindingEnds:IrColumn;
	var bindingValues:IrColumn;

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
	 * Copies the builder's columns at their exact size, or takes them as they are when `borrow` (`IrBodyBuilder.draft`); or, given
	 * a frozen body `shared`, takes its columns as they are but for a copy of the auxiliary column: frozen bodies are never
	 * edited, so they can share what they have in common; or takes the columns a store held (`ofColumns`).
	 */
	function new(builder:Null<IrBodyBuilder>, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?shared:IrBody, borrow = false, ?stored:IrBodyColumns) {
		this.name = name;
		this.kind = kind;
		this.result = result;
		this.inlineHint = inlineHint;
		this.retention = retention;
		if (shared != null) {
			opcodeSet = shared.opcodeSet;
			shared.lends++;
			lender = shared;
			opcodes = shared.opcodes;
			outputs = shared.outputs;
			auxes = shared.auxes;
			positions = shared.positions;
			operandStarts = shared.operandStarts;
			operandEnds = shared.operandEnds;
			previousRows = shared.previousRows;
			nextRows = shared.nextRows;
			operandPool = shared.operandPool;
			ints = shared.ints;
			floats = shared.floats;
			strings = shared.strings;
			blockIds = shared.blockIds;
			blockFirstRows = shared.blockFirstRows;
			blockLastRows = shared.blockLastRows;
			valueTypes = shared.valueTypes;
			valueNames = shared.valueNames;
			valueRows = shared.valueRows;
			argumentIds = shared.argumentIds;
			bindingIdentities = shared.bindingIdentities;
			bindingNames = shared.bindingNames;
			bindingAnchors = shared.bindingAnchors;
			bindingStarts = shared.bindingStarts;
			bindingEnds = shared.bindingEnds;
			bindingValues = shared.bindingValues;
		} else if (stored != null) {
			opcodes = stored.opcodes;
			outputs = stored.outputs;
			auxes = stored.auxes;
			positions = stored.positions;
			operandEnds = stored.operandEnds;
			operandPool = stored.operands;
			ints = stored.ints;
			floats = stored.floats;
			strings = stored.strings;
			blockIds = stored.blockIds;
			valueTypes = stored.valueTypes;
			valueNames = stored.valueNames;
			argumentIds = stored.argumentIds;
			bindingIdentities = stored.bindingIdentities;
			bindingNames = stored.bindingNames;
			bindingAnchors = stored.bindingAnchors;
			bindingStarts = stored.bindingStarts;
			bindingEnds = stored.bindingEnds;
			bindingValues = stored.bindingValues;
			var rows = opcodes.length, blocks = blockIds.length;
			operandStarts = new IrColumn();
			previousRows = new IrColumn();
			nextRows = new IrColumn();
			blockFirstRows = new IrColumn();
			blockLastRows = new IrColumn();
			valueRows = new IrColumn();
			operandStarts.resize(rows);
			previousRows.resize(rows);
			nextRows.resize(rows);
			blockFirstRows.resize(blocks);
			blockLastRows.resize(blocks);
			valueRows.resize(valueTypes.length);
			for (value in 0...valueTypes.length)
				valueRows[value] = -1;
			var row = 0, set = 0;
			for (block in 0...blocks) {
				var first = row, end = row + stored.blockRows[block];
				blockFirstRows[block] = first < end ? first : -1;
				blockLastRows[block] = first < end ? end - 1 : -1;
				while (row < end) {
					previousRows[row] = row > first ? row - 1 : -1;
					nextRows[row] = row + 1 < end ? row + 1 : -1;
					operandStarts[row] = row == 0 ? 0 : operandEnds[row - 1];
					var output = outputs[row];
					if (output >= 0 && valueRows[output] < 0)
						valueRows[output] = row;
					var opcode:IrOpcode = opcodes[row];
					set |= opcode.setBit();
					row++;
				}
			}
			opcodeSet = set;
		} else {
			if (builder == null)
				throw new InternalError('IR body $name has neither a builder nor a body to share');
			opcodeSet = builder.opcodeSet;
			opcodes = byteColumn(builder.opcodes, borrow);
			outputs = column(builder.outputs, borrow);
			auxes = column(builder.auxes, borrow);
			positions = column(builder.positions, borrow);
			operandStarts = column(builder.operandStarts, borrow);
			operandEnds = column(builder.operandEnds, borrow);
			previousRows = column(builder.previousRows, borrow);
			nextRows = column(builder.nextRows, borrow);
			operandPool = column(builder.operands, borrow);
			ints = column(builder.ints, borrow);
			floats = floatsList(builder.floats, borrow);
			strings = stringsList(builder.strings, borrow);
			blockIds = column(builder.blockIds, borrow);
			blockFirstRows = column(builder.blockFirstRows, borrow);
			blockLastRows = column(builder.blockLastRows, borrow);
			valueTypes = column(builder.valueTypes, borrow);
			valueNames = stringsList(builder.valueNames, borrow);
			valueRows = column(builder.valueRows, borrow);
			argumentIds = column(builder.argumentIds, borrow);
			bindingIdentities = stringsList(builder.bindingIdentities, borrow);
			bindingNames = stringsList(builder.bindingNames, borrow);
			bindingAnchors = column(builder.bindingAnchors, borrow);
			bindingStarts = column(builder.bindingStarts, borrow);
			bindingEnds = column(builder.bindingEnds, borrow);
			bindingValues = column(builder.bindingValues, borrow);
		}
	}

	static final EMPTY_BYTES = new IrByteColumn();
	static final EMPTY_COLUMN = new IrColumn();
	static final EMPTY_FLOATS:Array<Float> = [];
	static final EMPTY_STRINGS:Array<String> = [];

	static inline function byteColumn(from:IrByteColumn, borrow:Bool):IrByteColumn
		return borrow ? from : from.copy();

	/**
	 * A frozen body over the columns a store held (`IrBodyCodec`), taken as they are. Its rows are in block order, each linked to
	 * the next in its block, and each row's operands start where the row before's end: the links, operand starts, block bounds,
	 * value rows and opcode set are made from them.
	 */
	public static function ofColumns(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention,
			stored:IrBodyColumns):IrBody {
		var body = new IrBody(null, name, kind, result, inlineHint, retention, null, false, stored);
		body.frozen = true;
		return body;
	}

	static inline function column(from:IrColumn, borrow:Bool):IrColumn
		return borrow ? from : from.copy();

	static inline function floatsList(from:Array<Float>, borrow:Bool):Array<Float>
		return borrow ? from : from.copy();

	static inline function stringsList(from:Array<String>, borrow:Bool):Array<String>
		return borrow ? from : from.copy();

	static inline function releaseColumn(column:IrColumn):Void
		if (column.length > 0)
			column.release();

	/**
	 * This frozen body with auxiliary field `values[i]` in row `rows[i]`, frozen: it shares every other column with this one.
	 * For a field that stays meaningful for the row's opcode, a constant or a symbol id.
	 */
	public function withAuxes(rows:Array<Int>, values:Array<Int>):IrBody {
		if (!frozen)
			throw new InternalError('IR body $name is not frozen, so another body cannot share its columns');
		var result = new IrBody(null, name, kind, this.result, inlineHint, retention, this);
		result.auxes = auxes.copy();
		for (index in 0...rows.length)
			result.auxes[rows[index]] = values[index];
		result.frozen = true;
		return result;
	}

	/**
	 * This body with `retention`: itself, changed in place, when no cache holds it; else a frozen body that shares every column
	 * with this one.
	 */
	public function withRetention(retention:IrRetention):IrBody {
		if (!frozen) {
			editing();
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
		return opcodeSet & opcode.setBit() != 0;

	/** The value the row defines; one that does not `exist` when it defines none. */
	public inline function output(row:Int):IrValueId
		return IrValueId.of(outputs[row]);

	public inline function operandCount(row:Int):Int
		return operandEnds[row] - operandStarts[row];

	/** The row's operand `index`. */
	public inline function operand(row:Int, index:Int):IrValueId
		return IrValueId.of(operandPool[operandStarts[row] + index]);

	public inline function aux(row:Int):Int
		return auxes[row];

	/** How many entries the row's run in the int pool has: 0 unless its auxiliary field starts one (`IrOpcode.aux`). */
	public function runLength(row:Int):Int
		return switch opcode(row) {
			case IrOpcode.Phi: operandCount(row);
			case IrOpcode.StaticDataAddress: 1 + ints[auxes[row]];
			case IrOpcode.BeginTry: 3;
			case IrOpcode.ConstInt64: 2;
			case IrOpcode.Switch: 2 + ints[auxes[row] + 1];
			case IrOpcode.EndTry, IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.Branch: 2;
			default: 0;
		};

	/** Entry `index` of the row's run in the int pool, for the opcodes whose auxiliary field starts one. */
	public inline function auxInt(row:Int, index:Int):Int
		return ints[auxes[row] + index];

	/** Where the row comes from. */
	public inline function position(row:Int):IrPosition
		return IrPosition.ofInt(positions[row]);

	/** The row's position as an object, made for a reader of objects. */
	public inline function provenance(row:Int):SourceProvenance
		return position(row).provenance();

	/** The location of the first instruction that has one, in block order, read from the rows without decoding them. */
	public function firstLocation():Null<SourceLocation> {
		for (block in 0...blockIds.length) {
			var terminator = terminatorRow(block), row = blockFirstRows[block];
			while (row >= 0 && row != terminator) {
				var position = position(row);
				if (position.located())
					return position.location();
				row = nextRows[row];
			}
		}
		return null;
	}

	/** Each position of an instruction that has a location, in block order, read from the rows without decoding them. */
	public function eachLocated(visit:IrPosition->Void):Void
		for (block in 0...blockIds.length) {
			var terminator = terminatorRow(block), row = blockFirstRows[block];
			while (row >= 0 && row != terminator) {
				var position = position(row);
				if (position.located())
					visit(position);
				row = nextRows[row];
			}
		}

	public inline function float(row:Int):Float
		return floats[auxes[row]];

	public inline function string(row:Int):String
		return strings[auxes[row]];

	/** The name a row refers to, for the opcodes whose auxiliary field is a symbol id. */
	public function symbol(row:Int):IrSymbol
		return IrSymbol.at(switch opcode(row) {
			case IrOpcode.MethodCall: auxes[row] >> 1;
			case IrOpcode.MakeEnum: auxInt(row, 0);
			default: auxes[row];
		});

	/** The type a `TypeValue` row or an intrinsic names. */
	public inline function typeOperand(row:Int):IrType
		return IrTypeIds.type(auxes[row]);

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
			case IrOpcode.Jump: auxes[row];
			case IrOpcode.Branch: auxInt(row, index);
			case IrOpcode.Switch: index < auxInt(row, 1) ? auxInt(row, 2 + index) : auxInt(row, 0);
			default: throw new InternalError('IR body row $row has no successors');
		};

	/** The rows, block by block in layout order, each block's terminator last: for a pass that reads them all and edits none. */
	public inline function rows():IrBodyRows
		return new IrBodyRows(this);

	/** The row after `row` in its block, or -1 after the last. */
	public inline function nextRow(row:Int):Int
		return nextRows[row];

	/** The row before `row` in its block, or -1 before the first. */
	public inline function previousRow(row:Int):Int
		return previousRows[row];

	// Blocks, in layout order.

	public inline function blockCount():Int
		return blockIds.length;

	public inline function blockId(block:Int):Int
		return blockIds[block];

	/** The block's first row, or -1 when it has none. */
	public inline function firstRow(block:Int):Int
		return blockFirstRows[block];

	/** The block's last row, or -1 when it has none. */
	public inline function lastRow(block:Int):Int
		return blockLastRows[block];

	/** The block's terminator row, or -1 when it has none yet. */
	public function terminatorRow(block:Int):Int {
		var last = blockLastRows[block];
		return last >= 0 && opcode(last).isTerminator() ? last : -1;
	}

	/** How many linked rows are instructions, terminators left out. */
	public function instructionCount():Int {
		var terminators = 0;
		for (block in 0...blockIds.length)
			if (terminatorRow(block) >= 0)
				terminators++;
		// A body no edit touched links every row it has.
		if (!edited)
			return opcodes.length - terminators;
		var rows = 0;
		for (block in 0...blockIds.length) {
			var row = blockFirstRows[block];
			while (row >= 0) {
				rows++;
				row = nextRows[row];
			}
		}
		return rows - terminators;
	}

	/** The block's index in the layout, or -1 when it has no block with id `id`. */
	public function blockIndex(id:Int):Int {
		for (block in 0...blockIds.length)
			if (blockIds[block] == id)
				return block;
		return -1;
	}

	// Values.

	/** Every value id is below it: it sizes a table indexed by value. */
	public inline function valueLimit():Int
		return valueTypes.length;

	public inline function hasValue(value:IrValueId):Bool
		return (value:Int) < valueTypes.length && valueTypes[value] >= 0;

	public inline function valueTypeId(value:IrValueId):Int
		return valueTypes[value];

	public inline function valueType(value:IrValueId):IrType
		return IrTypeIds.type(valueTypes[value]);

	/**
	 * The process-wide `SymbolId` of `value`'s named type (`Obj`, `Enum`, `EnumTag`, `Virtual`, `Abstract`),
	 * or `SymbolId.NONE` for unnamed types. Lock-free single array load.
	 */
	public inline function valueSymbolId(value:IrValueId):SymbolId
		return IrTypeIds.symbolId(valueTypes[value]);

	public inline function valueName(value:IrValueId):String
		return valueNames[value];

	/** The row defining the value, or -1 for an argument or a value no linked row defines. */
	/** Value `value` as an `IrValue` (its id, name and type), for code that reads values as objects. */
	public function value(value:IrValueId):IrValue
		return new IrValue(value, valueNames[value], valueType(value));

	/** The operands of `row` from `from` on, as `IrValue`s (`value`). */
	public function operandValues(row:Int, from:Int):Array<IrValue>
		return [for (index in from...operandCount(row)) this.value(operand(row, index))];

	public inline function definingRow(value:IrValueId):Int
		return valueRows[value];

	public inline function argumentCount():Int
		return argumentIds.length;

	public inline function argument(index:Int):IrValueId
		return IrValueId.of(argumentIds[index]);

	// Debug bindings.

	public inline function bindingCount():Int
		return bindingIdentities.length;

	public inline function bindingValue(index:Int):IrValueId
		return IrValueId.of(bindingValues[index]);

	public inline function bindingIdentity(index:Int):String
		return bindingIdentities[index];

	public inline function bindingName(index:Int):String
		return bindingNames[index];

	public inline function bindingAnchor(index:Int):Int
		return bindingAnchors[index];

	public inline function bindingScopeStart(index:Int):Int
		return bindingStarts[index];

	public inline function bindingScopeEnd(index:Int):Int
		return bindingEnds[index];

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
			releaseColumn(outputs);
			releaseColumn(auxes);
			releaseColumn(positions);
			releaseColumn(operandStarts);
			releaseColumn(operandEnds);
			releaseColumn(previousRows);
			releaseColumn(nextRows);
			releaseColumn(operandPool);
			releaseColumn(ints);
			releaseColumn(blockIds);
			releaseColumn(blockFirstRows);
			releaseColumn(blockLastRows);
			releaseColumn(valueTypes);
			releaseColumn(valueRows);
			releaseColumn(argumentIds);
			releaseColumn(bindingAnchors);
			releaseColumn(bindingStarts);
			releaseColumn(bindingEnds);
			releaseColumn(bindingValues);
		}
		aliases = null;
		opcodes = EMPTY_BYTES;
		outputs = EMPTY_COLUMN;
		auxes = EMPTY_COLUMN;
		positions = EMPTY_COLUMN;
		operandStarts = EMPTY_COLUMN;
		operandEnds = EMPTY_COLUMN;
		previousRows = EMPTY_COLUMN;
		nextRows = EMPTY_COLUMN;
		operandPool = EMPTY_COLUMN;
		ints = EMPTY_COLUMN;
		blockIds = EMPTY_COLUMN;
		blockFirstRows = EMPTY_COLUMN;
		blockLastRows = EMPTY_COLUMN;
		valueTypes = EMPTY_COLUMN;
		valueRows = EMPTY_COLUMN;
		argumentIds = EMPTY_COLUMN;
		bindingAnchors = EMPTY_COLUMN;
		bindingStarts = EMPTY_COLUMN;
		bindingEnds = EMPTY_COLUMN;
		bindingValues = EMPTY_COLUMN;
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
			result.shareEmptyColumns();
		}
		return result;
	}

	/** Replaces empty columns on a frozen body with shared empty singletons so retained bodies hold no idle backing arrays. */
	function shareEmptyColumns():Void {
		if (lender != null)
			return;
		var shared = lends > 0;
		var replaced = false;
		inline function shareColumn(col:IrColumn):IrColumn {
			if (col.length == 0 && col != EMPTY_COLUMN) {
				if (!shared)
					col.release();
				replaced = true;
				return EMPTY_COLUMN;
			}
			return col;
		}
		if (opcodes.length == 0 && opcodes != EMPTY_BYTES) {
			opcodes = EMPTY_BYTES;
			replaced = true;
		}
		outputs = shareColumn(outputs);
		auxes = shareColumn(auxes);
		positions = shareColumn(positions);
		operandStarts = shareColumn(operandStarts);
		operandEnds = shareColumn(operandEnds);
		previousRows = shareColumn(previousRows);
		nextRows = shareColumn(nextRows);
		operandPool = shareColumn(operandPool);
		ints = shareColumn(ints);
		blockIds = shareColumn(blockIds);
		blockFirstRows = shareColumn(blockFirstRows);
		blockLastRows = shareColumn(blockLastRows);
		valueTypes = shareColumn(valueTypes);
		valueRows = shareColumn(valueRows);
		argumentIds = shareColumn(argumentIds);
		bindingAnchors = shareColumn(bindingAnchors);
		bindingStarts = shareColumn(bindingStarts);
		bindingEnds = shareColumn(bindingEnds);
		bindingValues = shareColumn(bindingValues);
		if (floats.length == 0 && floats != EMPTY_FLOATS) {
			floats = EMPTY_FLOATS;
			replaced = true;
		}
		if (strings.length == 0 && strings != EMPTY_STRINGS) {
			strings = EMPTY_STRINGS;
			replaced = true;
		}
		if (valueNames.length == 0 && valueNames != EMPTY_STRINGS) {
			valueNames = EMPTY_STRINGS;
			replaced = true;
		}
		if (bindingIdentities.length == 0 && bindingIdentities != EMPTY_STRINGS) {
			bindingIdentities = EMPTY_STRINGS;
			replaced = true;
		}
		if (bindingNames.length == 0 && bindingNames != EMPTY_STRINGS) {
			bindingNames = EMPTY_STRINGS;
			replaced = true;
		}
		if (aliases != null && aliases.length == 0)
			aliases = null;
		if (replaced)
			sharing = true;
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

	/** Copies the columns this body shares with the frozen body it was thawed from, before its first edit. */
	function unshare():Void {
		sharing = false;
		stopSharing();
		opcodes = opcodes.copy();
		outputs = outputs.copy();
		auxes = auxes.copy();
		positions = positions.copy();
		operandStarts = operandStarts.copy();
		operandEnds = operandEnds.copy();
		previousRows = previousRows.copy();
		nextRows = nextRows.copy();
		operandPool = operandPool.copy();
		ints = ints.copy();
		floats = floats.copy();
		strings = strings.copy();
		blockIds = blockIds.copy();
		blockFirstRows = blockFirstRows.copy();
		blockLastRows = blockLastRows.copy();
		valueTypes = valueTypes.copy();
		valueNames = valueNames.copy();
		valueRows = valueRows.copy();
		argumentIds = argumentIds.copy();
		bindingIdentities = bindingIdentities.copy();
		bindingNames = bindingNames.copy();
		bindingAnchors = bindingAnchors.copy();
		bindingStarts = bindingStarts.copy();
		bindingEnds = bindingEnds.copy();
		bindingValues = bindingValues.copy();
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
		var previous = previousRows[row], next = nextRows[row];
		if (previous >= 0)
			nextRows[previous] = next;
		else if (blockFirstRows[block] == row)
			blockFirstRows[block] = next;
		else
			throw new InternalError('IR body row $row is not in block ${blockIds[block]}');
		if (next >= 0)
			previousRows[next] = previous;
		else
			blockLastRows[block] = previous;
		previousRows[row] = UNLINKED;
		nextRows[row] = UNLINKED;
		var out = outputs[row];
		if (out >= 0 && valueRows[out] == row)
			valueRows[out] = -1;
	}

	/** Removes block `block` (an index) from the layout, and its rows from the body. */
	public function removeBlock(block:Int):Void {
		editing();
		var row = blockFirstRows[block];
		while (row >= 0) {
			var next = nextRows[row];
			var out = outputs[row];
			if (out >= 0 && valueRows[out] == row)
				valueRows[out] = -1;
			previousRows[row] = UNLINKED;
			nextRows[row] = UNLINKED;
			row = next;
		}
		blockIds.splice(block, 1);
		blockFirstRows.splice(block, 1);
		blockLastRows.splice(block, 1);
	}

	public function setAux(row:Int, value:Int):Void {
		overwriting();
		auxes[row] = value;
	}

	/**
	 * Makes `row` another operation, `opcode` with auxiliary field `aux`, keeping its output and operands: for an operation
	 * whose operands are the same values in the same order, and whose auxiliary field is no run in a pool.
	 */
	public function setOperation(row:Int, opcode:IrOpcode, aux:Int):Void {
		overwriting();
		opcodeSet |= opcode.setBit();
		opcodes[row] = opcode;
		auxes[row] = aux;
	}

	/** Sets entry `index` of the row's run in the int pool. */
	public function setAuxInt(row:Int, index:Int, value:Int):Void {
		overwriting();
		ints[auxes[row] + index] = value;
	}

	/** Removes input `index` of phi `row`, keeping the others in order. */
	public function removePhiInput(row:Int, index:Int):Void {
		overwriting();
		var start = operandStarts[row], end = operandEnds[row], aux = auxes[row];
		for (from in index + 1...end - start) {
			operandPool[start + from - 1] = operandPool[start + from];
			ints[aux + from - 1] = ints[aux + from];
		}
		operandEnds[row] = end - 1;
	}

	/** Adds an input to phi `row`, `value` from block `block`, after the others. */
	public function addPhiInput(row:Int, block:Int, value:IrValueId):Void {
		overwriting();
		var start = operandStarts[row], end = operandEnds[row], aux = auxes[row], count = end - start;
		// The runs grow where they are when both end their pools; otherwise they move to the ends.
		if (end != operandPool.length || aux + count != ints.length) {
			var newStart = operandPool.length, newAux = ints.length;
			for (index in 0...count) {
				operandPool.push(operandPool[start + index]);
				ints.push(ints[aux + index]);
			}
			operandStarts[row] = newStart;
			auxes[row] = newAux;
		}
		operandPool.push(value);
		ints.push(block);
		operandEnds[row] = operandPool.length;
	}

	/** Sets operand `index` of `row`. */
	public function setOperand(row:Int, index:Int, value:IrValueId):Void {
		overwriting();
		operandPool[operandStarts[row] + index] = value;
	}

	/** Makes `ids` the function's arguments, in order: for a pass that changes how the function is called. */
	public function setArguments(ids:Array<IrValueId>):Void {
		overwriting();
		argumentIds = IrColumn.of([for (id in ids)(id:Int)]);
	}

	/** Gives value `value` the type with id `typeId`: for a pass that changes how a type is represented. */
	public function setValueType(value:IrValueId, typeId:Int):Void {
		overwriting();
		valueTypes[value] = typeId;
	}

	/** Gives the function the result type with id `typeId`. */
	public function setResult(typeId:Int):Void {
		overwriting();
		result = typeId;
	}

	/**
	 * Declares value `id` with `name` and the type with id `typeId`, for a builder that numbers the values itself; ids it skips have
	 * no type. An id already declared must keep its type.
	 */
	public function declareValue(value:IrValueId, name:String, typeId:Int):Void {
		editing();
		var id:Int = value;
		while (valueTypes.length <= id) {
			valueTypes.push(-1);
			valueNames.push("");
			valueRows.push(-1);
		}
		var known = valueTypes[id];
		if (known < 0) {
			valueTypes[id] = typeId;
			valueNames[id] = name;
		} else if (known != typeId && !IrTypeIdentity.same(IrTypeIds.type(known), IrTypeIds.type(typeId)))
			throw new InternalError('IR body value $id is ${IrTypeIds.type(known)} and ${IrTypeIds.type(typeId)}');
	}

	/** A new value of this body, with the next id. */
	public function newValue(name:String, typeId:Int):IrValueId {
		editing();
		var id = valueTypes.length;
		valueTypes.push(typeId);
		valueNames.push(name);
		valueRows.push(-1);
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
		operandPool.push(value);
	}

	/** Appends `value` to the int pool and gives its index. */
	public inline function pushInt(value:Int):Int {
		editing();
		ints.push(value);
		return ints.length - 1;
	}

	/** Adds a float to the pool and gives its index, for a `ConstFloat` row's auxiliary field. */
	public inline function addFloat(value:Float):Int {
		editing();
		floats.push(value);
		return floats.length - 1;
	}

	/** Adds a string to the pool and gives its index, for a `ConstString` row's auxiliary field. */
	public inline function addString(value:String):Int {
		editing();
		strings.push(value);
		return strings.length - 1;
	}

	/** Makes the row begun, unlinked: `linkBefore` or `linkAfter` puts it in a block. */
	public function endRow(opcode:IrOpcode, output:IrValueId, aux:Int, position:IrPosition):Int {
		var row = opcodes.length;
		opcodeSet |= opcode.setBit();
		opcodes.push(opcode);
		outputs.push(output);
		auxes.push(aux);
		positions.push(position.toInt());
		operandStarts.push(rowOperandsFrom);
		operandEnds.push(operandPool.length);
		previousRows.push(UNLINKED);
		nextRows.push(UNLINKED);
		rowOperandsFrom = operandPool.length;
		return row;
	}

	/**
	 * Makes a copy of `source`'s row `row` here, unlinked: each operand and the output renamed through `values` (by source
	 * value id; -1 keeps the id), each block it names through `blocks` when given, its pool entries copied.
	 */
	public function copyRow(source:IrBody, row:Int, values:Array<Int>, ?blocks:Array<Int>):Int {
		beginRow();
		for (index in source.operandStarts[row]...source.operandEnds[row])
			operandPool.push(renamed(source.operandPool[index], values));
		var aux = source.auxes[row], opcode = source.opcode(row);
		var copied = switch opcode {
			case IrOpcode.ConstFloat: addFloat(source.floats[aux]);
			case IrOpcode.ConstString: addString(source.strings[aux]);
			case IrOpcode.StaticDataAddress: copyInts(source, aux, 1 + source.ints[aux]);
			case IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.ConstInt64: copyInts(source, aux, 2);
			case IrOpcode.Phi:
				var start = ints.length;
				for (index in 0...source.operandCount(row))
					ints.push(renamedBlock(source.ints[aux + index], blocks));
				start;
			case IrOpcode.BeginTry:
				var start = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(renamedBlock(source.ints[aux + 1], blocks));
				ints.push(source.ints[aux + 2]);
				start;
			case IrOpcode.EndTry:
				var start = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(source.ints[aux + 1]);
				start;
			case IrOpcode.Jump: renamedBlock(aux, blocks);
			case IrOpcode.Branch:
				var start = pushInt(renamedBlock(source.ints[aux], blocks));
				ints.push(renamedBlock(source.ints[aux + 1], blocks));
				start;
			case IrOpcode.Switch:
				var start = pushInt(renamedBlock(source.ints[aux], blocks)), count = source.ints[aux + 1];
				ints.push(count);
				for (index in 0...count)
					ints.push(renamedBlock(source.ints[aux + 2 + index], blocks));
				start;
			default: aux;
		};
		var out = source.outputs[row];
		return endRow(opcode, IrValueId.of(out >= 0 ? renamed(out, values) : -1), copied, source.position(row));
	}

	static inline function renamed(id:Int, values:Array<Int>):Int
		return id >= 0 && id < values.length && values[id] >= 0 ? values[id] : id;

	static inline function renamedBlock(id:Int, blocks:Null<Array<Int>>):Int
		return blocks == null ? id : blocks[id];

	function copyInts(source:IrBody, start:Int, count:Int):Int {
		var result = ints.length;
		for (index in start...start + count)
			ints.push(source.ints[index]);
		return result;
	}

	/** Links `row`, made by `endRow` or `copyRow`, into block `block` (an index) after `after`, or first when `after` is -1. */
	public function linkAfter(block:Int, after:Int, row:Int):Void {
		editing();
		var next = after >= 0 ? nextRows[after] : blockFirstRows[block];
		previousRows[row] = after;
		nextRows[row] = next;
		if (after >= 0)
			nextRows[after] = row;
		else
			blockFirstRows[block] = row;
		if (next >= 0)
			previousRows[next] = row;
		else
			blockLastRows[block] = row;
		var out = outputs[row];
		if (out >= 0)
			valueRows[out] = row;
	}

	/** Links `row` into block `block` (an index) before `before`, or last when `before` is -1. */
	public inline function linkBefore(block:Int, before:Int, row:Int):Void
		linkAfter(block, before >= 0 ? previousRows[before] : blockLastRows[block], row);

	/** Adds an empty block with id `id` to the layout at index `at`. */
	public function addBlock(at:Int, id:Int):Void {
		editing();
		blockIds.insert(at, id);
		blockFirstRows.insert(at, -1);
		blockLastRows.insert(at, -1);
	}

	/** Moves `row` and every row after it in block `from` (an index) to the end of block `to`. */
	public function moveTail(from:Int, row:Int, to:Int):Void {
		editing();
		var previous = previousRows[row], last = blockLastRows[from];
		if (previous >= 0)
			nextRows[previous] = -1;
		else
			blockFirstRows[from] = -1;
		blockLastRows[from] = previous;
		var tail = blockLastRows[to];
		previousRows[row] = tail;
		if (tail >= 0)
			nextRows[tail] = row;
		else
			blockFirstRows[to] = row;
		blockLastRows[to] = last;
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
		if (map.length < valueTypes.length) {
			var from = map.length;
			map.resize(valueTypes.length);
			for (index in from...valueTypes.length)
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
		for (index in 0...bindingValues.length)
			bindingValues[index] = resolve(IrValueId.of(bindingValues[index]));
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
		into.values = valueTypes.length;
		into.previousRows.assign(previousRows);
		into.nextRows.assign(nextRows);
		into.blockIds.assign(blockIds);
		into.blockFirstRows.assign(blockFirstRows);
		into.blockLastRows.assign(blockLastRows);
		into.valueRows.assign(valueRows);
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
		var rows = saved.rows;
		opcodes.truncate(rows);
		outputs.truncate(rows);
		auxes.truncate(rows);
		positions.truncate(rows);
		operandStarts.truncate(rows);
		operandEnds.truncate(rows);
		operandPool.truncate(saved.operands);
		ints.truncate(saved.ints);
		floats.truncate(saved.floats);
		strings.truncate(saved.strings);
		valueTypes.truncate(saved.values);
		valueNames.truncate(saved.values);
		previousRows.assign(saved.previousRows);
		nextRows.assign(saved.nextRows);
		blockIds.assign(saved.blockIds);
		blockFirstRows.assign(saved.blockFirstRows);
		blockLastRows.assign(saved.blockLastRows);
		valueRows.assign(saved.valueRows);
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
		bindingAnchors.splice(index, 1);
		bindingStarts.splice(index, 1);
		bindingEnds.splice(index, 1);
		bindingValues.splice(index, 1);
	}

	/**
	 * Where this body's layout is broken, or null: each linked row is in one block and reached once, `previousRow` mirrors
	 * `nextRow`, a terminator only last, operand and int-pool runs inside their pools, a defining row for every linked output and
	 * none for an unlinked one, distinct block ids, no aliases left unswept.
	 */
	public function layoutDifference():Null<String> {
		if (aliases != null && aliases.length > 0)
			return 'aliases are left unswept';
		var seen:Array<Bool> = [];
		seen.resize(opcodes.length);
		var ids:Map<Int, Bool> = [];
		for (block in 0...blockIds.length) {
			var id = blockIds[block];
			if (ids.exists(id))
				return 'block $id appears twice';
			ids.set(id, true);
			var row = blockFirstRows[block], previous = -1;
			while (row >= 0) {
				if (row >= opcodes.length)
					return 'block $id links to row $row, past the rows';
				if (seen[row])
					return 'row $row is linked twice (block $id)';
				seen[row] = true;
				if (previousRows[row] != previous)
					return 'row $row of block $id has previous ${previousRows[row]}, not $previous';
				if (opcode(row).isTerminator() && nextRows[row] != -1)
					return 'terminator row $row of block $id is not last';
				if (operandStarts[row] < 0 || operandEnds[row] < operandStarts[row]
					|| operandEnds[row] > operandPool.length)
					return 'row $row has operands ${operandStarts[row]}...${operandEnds[row]} outside the pool';
				for (index in operandStarts[row]...operandEnds[row])
					if (operandPool[index] < 0 || operandPool[index] >= valueTypes.length
						|| valueTypes[operandPool[index]] < 0)
						return 'row $row reads value ${operandPool[index]}, which the body does not have';
				var out = outputs[row];
				if (out >= 0 && (out >= valueTypes.length || valueRows[out] != row))
					return 'row $row defines value $out, whose defining row is ${out < valueRows.length ? valueRows[out] : -1}';
				if (opcode(row) == IrOpcode.Phi && auxes[row] + operandCount(row) > ints.length)
					return 'phi row $row has predecessors outside the int pool';
				previous = row;
				row = nextRows[row];
			}
			if (blockLastRows[block] != previous)
				return 'block $id ends at row ${blockLastRows[block]}, not $previous';
		}
		for (value in 0...valueRows.length) {
			var row = valueRows[value];
			if (row >= 0 && (row >= opcodes.length || !seen[row] || outputs[row] != value))
				return 'value $value has defining row $row, which is not linked or defines another value';
		}
		return null;
	}

	/** The arguments of the function this body is (`IrFunction.ofBody`), as values. */
	public function decodeArguments():Array<IrValue>
		return [for (id in argumentIds) new IrValue(id, valueNames[id], IrTypeIds.type(valueTypes[id]))];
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
	final previousRows = new IrColumn();
	final nextRows = new IrColumn();
	final blockIds = new IrColumn();
	final blockFirstRows = new IrColumn();
	final blockLastRows = new IrColumn();
	final valueRows = new IrColumn();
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
