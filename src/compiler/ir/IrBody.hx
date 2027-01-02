package compiler.ir;

import compiler.core.AtomicSlab;
import compiler.core.AtomicSlab.AtomicIntSpan;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.SourceProvenance;
import compiler.ir.SourceProvenance.SourceLocation;

/** The block an `IrBody`'s columns lie in: a pointer-free collector slab read as 32-bit words and trailing opcode bytes. */
typedef IrBodyBlock = AtomicSlab;

/**
 * A function body as a table (docs/design/IR_CORE_COLUMNS.md): one row per instruction or terminator with its 1-byte opcode
 * (`OPCODES`) and 6 interleaved 32-bit fields (`ROW_DATA`: output value or none, auxiliary field, position (`IrPosition`), operand
 * range in `OPERAND_POOL`, and previous/next row of its block), blocks as 3 interleaved fields (`BLOCKS`: id, first row, last
 * row), values as 2 interleaved fields (`VALUES`: type id, defining row), debug bindings as 4 interleaved fields (`BINDINGS`:
 * anchor, scope start, scope end, value), plus `OPERAND_POOL`, `INTS`, and `ARGUMENT_IDS`.
 *
 * All the columns lie in one block the collector owns, which holds no pointers, so a body is one object and one block beside its
 * pools of floats, strings and overflow operand ranges. The integer columns lie in a fixed order from word 0, `ROW_DATA` first, then the opcodes, a byte
 * each; the body holds where each column starts and how many entries it has, as fields, so that a read is one span read: on
 * Haxeon the body is a span over its block (`base`, `length` its size in words). A read is checked against the block, a write
 * against its column too (see the column accessors). A column's room runs to where the next one starts. A body a builder or a
 * store made has no room to spare. An edit that needs more moves every column to a larger block
 * (`grow`), and freezing packs them back at their exact sizes. A body without columns has no block (`length` 0).
 *
 * Passes edit a body in place. Rows never move: a removed row is unlinked, an added one appended and linked where it goes, and a
 * phi that gains inputs moves its runs to the end of the pools. So every walk follows the links (`firstRow`, `nextRow`), never a
 * range of row numbers. A body a cache holds is frozen (`freeze`): editing it is an internal error, and a pass that would change
 * it changes a copy (`thaw`). One no cache holds is owned by the stage that has it, which edits it in place (`forEditing`).
 *
 * The auxiliary field by opcode: a constant (`ConstInt`, `ConstBool` 0 or 1, `MemoryStore` size, `MemoryLoad` and
 * `SpanGet` size << 1 | signed, `PointerOffset` `ELEMENT_OFFSET`, `Jump` target, `SafeCast` `IrBuilder.PROVEN_CAST` for a cast the typer proved, `ArraySet` flags: `OWN_STORAGE`, `IrBoundsCheckElimination.UNCHECKED_AUX`, `ArrayGet` flags: `IrBoundsCheckElimination.UNCHECKED_AUX`, `NON_NULL_ELEMENT`, `StringByteAt` flags: `IrBoundsCheckElimination.UNCHECKED_AUX`); an index into the float or string pool (`ConstFloat`, `ConstString`); a type id (`TypeValue`);
 * a symbol id (`Call`, `StaticClosure`, `InstanceClosure`, `CNativeCall`, `GlobalGet`, `GlobalSet`, `NewObject`, `FieldGet`,
 * `FieldSet`, `StructureGet`, `StructureSet`; `MethodCall` as symbol << 1 | terminal receiver); or the start of a run in the
 * int pool: `Phi` one predecessor block per operand, `StaticDataAddress` [count, bytes], `BeginTry` [catch, after, preserve], `EndTry` [catch, preserve], `MakeEnum`
 * [type symbol, constructor], `EnumField` [constructor, field], `Branch` [when true, when false], `Switch` [otherwise, count,
 * targets]. Operands are the row's input values, in a fixed order per opcode, the output left out.
 */
@:allow(compiler.ir.IrBodyBuilder)
@:allow(compiler.ir.codec.IrBodyCodec)
@:allow(compiler.ir.IrPackedBody)
class IrBody extends AtomicIntSpan {
	/**
	 * The auxiliary field of an `ArraySet` into storage its function has just made with the array's own element type (a
	 * literal's, a comprehension's), which needs no conversion where an array of Dynamic or nullable elements may be a view of
	 * another (`IrTypeTools.mayViewOtherStorage`, `IrTargetLowering`); only a store into such an array records it. The target
	 * lowering clears it, as a later stage's nonzero auxiliary field marks a proven in-bounds store.
	 */
	public static inline final OWN_STORAGE = 1;

	/**
	 * The auxiliary field of a `PointerOffset` whose byte offset is a number of elements times their size (`RawPtr.offset`): the
	 * product is an address's, and does not wrap at 32 bits. The C backend scales it as wide as a pointer, so that a C compiler
	 * sees a loop's addresses go up evenly.
	 */
	public static inline final ELEMENT_OFFSET = 1;

	/**
	 * Bit 1 of `aux` on `ArrayGet`: the array's element type is a declared non-nullable reference type in a
	 * `@:nullSafety(Strict)` function (ADR 0041), so the read is guaranteed to produce a non-null value.
	 */
	public static inline final NON_NULL_ELEMENT = 2;

	/** Whether the auxiliary field `aux` of an `ArrayGet` marks its element proven non-null (ADR 0041). */
	public static inline function nonNullElement(aux:Int):Bool
		return (aux & NON_NULL_ELEMENT) != 0;

	/** The `nextRow` of a row no block holds any more. */
	static inline final UNLINKED = -2;

	static inline final ROW_STRIDE = 6;
	static inline final ROW_OUTPUT = 0;
	static inline final ROW_AUX = 1;
	static inline final ROW_POS = 2;
	static inline final ROW_OPERANDS = 3;
	static inline final ROW_PREV = 4;
	static inline final ROW_NEXT = 5;

	static inline final BLOCK_STRIDE = 3;
	static inline final BLOCK_ID = 0;
	static inline final BLOCK_FIRST = 1;
	static inline final BLOCK_LAST = 2;

	static inline final VALUE_STRIDE = 2;
	static inline final VALUE_TYPE = 0;
	static inline final VALUE_ROW = 1;

	static inline final BINDING_STRIDE = 4;
	/** The anchor of a binding of an inlined function's variable (`addInlineBinding`). */
	public static inline final INLINE_ANCHOR = -1;
	static inline final BINDING_ANCHOR = 0;
	static inline final BINDING_START = 1;
	static inline final BINDING_END = 2;
	static inline final BINDING_VALUE = 3;

	// The columns, in the order they lie in the block.
	static inline final ROW_DATA = 0;
	static inline final OPERAND_POOL = 1;
	static inline final INTS = 2;
	static inline final BLOCKS = 3;
	static inline final VALUES = 4;
	static inline final ARGUMENT_IDS = 5;
	static inline final BINDINGS = 6;

	/** The last column, a byte per entry; the others are 32-bit words. */
	static inline final OPCODES = 7;

	/** Bit 0 of `nonNullMask`: declared non-nullable reference return in a `@:nullSafety(Strict)` function (ADR 0041). */
	public static inline final NON_NULL_RETURN = 1;

	/**
	 * Bit 31 of `nonNullMask`, which no argument uses: the function is a `@:noGc` one, whose optimized body is audited
	 * (`IrNoGcAudit`). Every copy of a function in another ABI or for particular calls keeps the bit.
	 */
	public static inline final NO_GC = 1 << 31;

	/**
	 * Bit 30 of `nonNullMask`, which no argument uses: the function's body is not null-checked (`@:nullSafety(Off)` or `nullSafety = "off"`),
	 * so a value it makes may be null where its type says otherwise (`IrUncheckedNulls`, ADR 0041).
	 */
	public static inline final UNCHECKED = 1 << 30;

	/** Bit 29 of `nonNullMask`: the function is declared `@:noInline`, so the IR inliner never splices it. */
	public static inline final NO_INLINE = 1 << 29;

	/** How many arguments, from the first, `nonNullMask` has a bit for. */
	public static inline final MASKED_ARGUMENTS = 28;

	/** The bits of `nonNullMask` that mark the function, which every copy of it keeps. */
	public static inline final FUNCTION_MARKS = NO_GC | UNCHECKED | NO_INLINE;

	/** The bits of `nonNullMask` that say an argument is not null. */
	public static inline final NON_NULL_ARGUMENTS = ~(NON_NULL_RETURN | FUNCTION_MARKS);

	public final name:String;
	public final kind:IrFunctionKind;
	public final inlineHint:Bool;
	public var retention(default, null):IrRetention;

	/**
	 * Declared non-nullability bitmask for a `@:nullSafety(Strict)` function (ADR 0041):
	 * bit 0 (`NON_NULL_RETURN`) for the return value, bit `index + 1` for argument `index` (`0 <= index < MASKED_ARGUMENTS`), and beside them bit 29, `NO_INLINE`, bit 30, `UNCHECKED`, and bit 31, `NO_GC`.
	 */
	public final nonNullMask:Int;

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
	 * The epoch of the query store's function table that numbered this body, and the number it gave (`IrFunctionTable.numberOfBody`);
	 * 0 for a body no table numbered. The body carries them, and its packed form after it (`IrPackedBody`), so the table holds no
	 * body to know it by. Only the thread that writes or loads the store writes them, while no build reads the body.
	 */
	public var storeEpoch = 0;

	public var storeNumber = 0;

	/**
	 * The opcodes the body may hold, a bit each in three words (`IrOpcode.setWord`): set as rows are made or changed, never cleared
	 * by an edit that drops a row, so a clear bit means no row has the opcode, and a pass that looks only at rows of opcodes the
	 * body cannot hold skips it unread.
	 */
	var opcodeSet0 = 0;

	var opcodeSet1 = 0;
	var opcodeSet2 = 0;

	/** Number of blocks in `BLOCKS` (its length / `BLOCK_STRIDE`), cached to avoid division. */
	var numBlocks = 0;

	// Where each column starts in the block, in words (`ROW_DATA` at 0; the opcodes' bytes from word `opcodesAt`).
	var operandPoolAt = 0;
	var intsAt = 0;
	var blocksAt = 0;
	var valuesAt = 0;
	var argumentIdsAt = 0;
	var bindingsAt = 0;
	var opcodesAt = 0;

	// How many entries each column has.
	var rowDataLength = 0;
	var operandPoolLength = 0;
	var intsLength = 0;
	var blocksLength = 0;
	var valuesLength = 0;
	var argumentIdsLength = 0;
	var bindingsLength = 0;
	var opcodesLength = 0;

	var floats:Array<Float>;
	var strings:Array<String>;
	// Only the prefix through the last named value is stored. Later ids are unnamed temporaries.
	var valueNames:Array<String>;
	var bindingIdentities:Array<String>;
	var bindingNames:Array<String>;

	/**
	 * When non-null, the pools whose bits are set in `packedPoolMask` are still stored in `packedPools`'s compressed blob and
	 * decoded lazily on demand (thread-safely via `IrPackedBody`'s per-thread cache) instead of materialized on this body.
	 */
	var packedPools:Null<IrPackedBody> = null;

	var packedPoolMask = 0;

	// The pools, a bit each in `sharedPools`; the bindings' identities and names go together.
	static inline final FLOAT_POOL = 1;
	static inline final STRING_POOL = 2;
	static inline final VALUE_NAME_POOL = 4;
	static inline final BINDING_POOLS = 8;
	static inline final ALL_POOLS = 15;

	/**
	 * The pools another body may hold too, which this one copies before it writes one (`ownValueNames` and the like): a thaw
	 * shares its frozen body's, and a compaction the value and binding names, which it keeps as they are. A frozen body writes
	 * none, so it is not told when a thaw shares them; `claim`, which lets one be edited, takes them all as shared.
	 */
	var sharedPools = 0;

	/** Whether the columns are a frozen body's, which the first edit copies (`unshare`): a thaw that is never edited copies nothing. */
	var sharing = false;

	/** How many bodies share this one's columns (made with `shared`): its block is not its alone while any does. */
	var lends = 0;

	/** The body whose columns this one shares, until it copies them (`unshare`) or lets them go (`release`). */
	var lender:Null<IrBody> = null;

	/** The builder whose block this draft lies in (`IrBodyBuilder.draft`), which keeps the block the draft last moved to. */
	var draftOf:Null<IrBodyBuilder> = null;

	/** Where the operands of the row being made (`beginRow`) start in the operand pool. */
	var rowOperandsFrom = 0;

	// Common ranges fit one word: 23 bits of start and 8 bits of count. A negative word
	// indexes an append-only pair of full-width integers. Copies own their overflow entries.
	static inline final COUNT_BITS = 8;
	static inline final COUNT_MASK = (1 << COUNT_BITS) - 1;
	@:processWide("shared immutable empty range sentinel, never mutated")
	static final NO_RANGES:Array<Int> = [];
	var wideRanges:Array<Int> = NO_RANGES;

	static inline function packRange(start:Int, end:Int):Int {
		var count = end - start;
		return (start >>> (31 - COUNT_BITS)) == 0 && (count >>> COUNT_BITS) == 0 ? (start << COUNT_BITS) | count : -1;
	}

	static function appendRange(ranges:Array<Int>, start:Int, end:Int):Int {
		var index = ranges.length;
		ranges.push(start);
		ranges.push(end - start);
		return ~index;
	}

	inline function rangeWord(start:Int, end:Int):Int {
		var packed = packRange(start, end);
		return packed >= 0 ? packed : wideRange(start, end);
	}

	function wideRange(start:Int, end:Int):Int {
		if (wideRanges == NO_RANGES)
			wideRanges = [];
		return appendRange(wideRanges, start, end);
	}

	inline function rangeStart(word:Int):Int
		return word >= 0 ? word >>> COUNT_BITS : wideRanges[~word];

	inline function rangeCount(word:Int):Int
		return word >= 0 ? word & COUNT_MASK : wideRanges[(~word) + 1];

	inline function operandEnd(row:Int):Int {
		var word = rowDataCell(row * ROW_STRIDE + ROW_OPERANDS);
		return rangeStart(word) + rangeCount(word);
	}

	/** By value id, the value that replaces it (`alias`), or -1; null when the body has no alias. */
	var aliases:Null<Array<Int>> = null;

	/** The trial open on this body (`beginTrial`), or null. */
	var trial:Null<IrBodyTrial> = null;

	/**
	 * Copies the builder's columns into a block of their exact size; or, for a `draft`, into the draft builder's own block, taking
	 * its pools as they are (`IrBodyBuilder.draft`); or, given a frozen body `shared`, takes its block and pools as they are; or
	 * lays out the columns a store held (`ofColumns`) in a block of their exact size; or, given `packed`, decodes the columns it
	 * holds into one, taking its pools. Given `names`, a body whose value and binding names the builder's are (a compaction of
	 * it), shares those pools with it instead of copying the builder's.
	 */
	function new(builder:Null<IrBodyBuilder>, name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention, ?shared:IrBody, ?draft:IrBodyBuilder, ?stored:IrBodyColumns, ?names:IrBody,
			nonNullMask:Int = 0, ?packed:IrPackedBody) {
		super();
		this.name = name;
		this.kind = kind;
		this.result = result;
		this.inlineHint = inlineHint;
		this.retention = retention;
		this.nonNullMask = nonNullMask;
		if (shared != null) {
			opcodeSet0 = shared.opcodeSet0;
			opcodeSet1 = shared.opcodeSet1;
			opcodeSet2 = shared.opcodeSet2;
			numBlocks = shared.numBlocks;
			shared.lends++;
			lender = shared;
			floats = shared.floats;
			strings = shared.strings;
			valueNames = shared.valueNames;
			bindingIdentities = shared.bindingIdentities;
			bindingNames = shared.bindingNames;
			packedPools = shared.packedPools;
			packedPoolMask = shared.packedPoolMask;
			sharedPools = ALL_POOLS;
			if (shared.wideRanges.length > 0)
				wideRanges = shared.wideRanges.copy();
			useLayoutOf(shared);
		} else if (packed != null) {
			floats = packed.floatPool();
			strings = EMPTY_STRINGS;
			valueNames = EMPTY_STRINGS;
			bindingIdentities = EMPTY_STRINGS;
			bindingNames = EMPTY_STRINGS;
			// Whatever else holds the pools (the packed form, the body it was made from) never writes them either.
			sharedPools = ALL_POOLS;
			packed.decodeInto(this);
		} else if (stored != null) {
			var rowCount = stored.opcodes.length,
				blockCount = stored.blockIds.length,
				valueCount = stored.valueTypes.length,
				bindingCount = stored.bindingValues.length;
			numBlocks = blockCount;
			floats = stored.floats.length == 0 ? EMPTY_FLOATS : stored.floats;
			strings = stored.strings.length == 0 ? EMPTY_STRINGS : stored.strings;
			valueNames = stored.valueNames.length == 0 ? EMPTY_STRINGS : stored.valueNames;
			bindingIdentities = stored.bindingIdentities.length == 0 ? EMPTY_STRINGS : stored.bindingIdentities;
			bindingNames = stored.bindingNames.length == 0 ? EMPTY_STRINGS : stored.bindingNames;

			layOutFull(rowCount * ROW_STRIDE, stored.operands.length, stored.ints.length, blockCount * BLOCK_STRIDE,
				valueCount * VALUE_STRIDE, stored.argumentIds.length, bindingCount * BINDING_STRIDE, rowCount);
			var block = currentBlock();
			writeColumn(block, operandPoolAt, stored.operands);
			writeColumn(block, intsAt, stored.ints);
			writeColumn(block, argumentIdsAt, stored.argumentIds);
			writeByteColumn(block, opcodesAt << 2, stored.opcodes);
			var valuesAt = this.valuesAt, blocksAt = this.blocksAt, bindingsAt = this.bindingsAt;
			for (v in 0...valueCount) {
				var at = valuesAt + (v << 1);
				store(block, at, stored.valueTypes[v]);
				store(block, at + 1, -1);
			}
			var row = 0;
			for (index in 0...blockCount) {
				var bAt = blocksAt + index * BLOCK_STRIDE;
				store(block, bAt, stored.blockIds[index]);
				var first = row, end = row + stored.blockRows[index];
				store(block, bAt + BLOCK_FIRST, first < end ? first : -1);
				store(block, bAt + BLOCK_LAST, first < end ? end - 1 : -1);
				while (row < end) {
					var rAt = row * ROW_STRIDE;
					var output = stored.outputs[row];
					store(block, rAt, output);
					store(block, rAt + ROW_AUX, stored.auxes[row]);
					store(block, rAt + ROW_POS, stored.positions[row]);
					store(block, rAt + ROW_OPERANDS,
						rangeWord(row == 0 ? 0 : stored.operandEnds[row - 1], stored.operandEnds[row]));
					store(block, rAt + ROW_PREV, row > first ? row - 1 : -1);
					store(block, rAt + ROW_NEXT, row + 1 < end ? row + 1 : -1);
					if (output >= 0 && load(block, valuesAt + ((output << 1) | 1)) < 0)
						store(block, valuesAt + ((output << 1) | 1), row);
					mark(stored.opcodes[row]);
					row++;
				}
			}
			for (index in 0...bindingCount) {
				var at = bindingsAt + (index << 2);
				store(block, at, stored.bindingAnchors[index]);
				store(block, at + 1, stored.bindingStarts[index]);
				store(block, at + 2, stored.bindingEnds[index]);
				store(block, at + 3, stored.bindingValues[index]);
			}

			if (stored.opcodes.length > 0)
				stored.opcodes.release();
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
			if (draft != null)
				builder = draft;
			if (builder == null)
				throw new InternalError('IR body $name has neither a builder nor a body to share');
			if (builder.wideRanges.length > 0)
				wideRanges = builder.wideRanges.copy();
			opcodeSet0 = builder.opcodeSet0;
			opcodeSet1 = builder.opcodeSet1;
			opcodeSet2 = builder.opcodeSet2;
			numBlocks = builder.numBlocks;
			if (draft != null) {
				floats = builder.floats;
				strings = builder.strings;
				valueNames = builder.valueNames;
				bindingIdentities = builder.bindingIdentities;
				bindingNames = builder.bindingNames;
			} else {
				floats = builder.floats.length == 0 ? EMPTY_FLOATS : builder.floats.copy();
				strings = builder.strings.length == 0 ? EMPTY_STRINGS : builder.strings.copy();
				if (names != null) {
					valueNames = names.valueNames;
					bindingIdentities = names.bindingIdentities;
					bindingNames = names.bindingNames;
					var inheritedMask = names.packedPoolMask & (VALUE_NAME_POOL | BINDING_POOLS);
					if (inheritedMask != 0) {
						packedPools = names.packedPools;
						packedPoolMask = inheritedMask;
					}
					// A frozen body writes no pool (`claim` takes them all as shared), and is not written to.
					if (!names.frozen)
						names.sharedPools |= VALUE_NAME_POOL | BINDING_POOLS;
					sharedPools = VALUE_NAME_POOL | BINDING_POOLS;
				} else {
					valueNames = builder.valueNames.length == 0 ? EMPTY_STRINGS : builder.valueNames.copy();
					bindingIdentities = builder.bindingIdentities.length == 0
						? EMPTY_STRINGS : builder.bindingIdentities.copy();
					bindingNames = builder.bindingNames.length == 0 ? EMPTY_STRINGS : builder.bindingNames.copy();
				}
			}
			if (draft != null)
				layOutDraft(draft);
			else
				layOutFull(builder.rowData.length, builder.operands.length, builder.ints.length, builder.blocks.length,
					builder.values.length, builder.argumentIds.length, builder.bindings.length, builder.opcodes.length);
			var block = currentBlock();
			writeColumn(block, 0, builder.rowData);
			writeColumn(block, operandPoolAt, builder.operands);
			writeColumn(block, intsAt, builder.ints);
			writeColumn(block, blocksAt, builder.blocks);
			writeColumn(block, valuesAt, builder.values);
			writeColumn(block, argumentIdsAt, builder.argumentIds);
			writeColumn(block, bindingsAt, builder.bindings);
			writeByteColumn(block, opcodesAt << 2, builder.opcodes);
			rowDataLength = builder.rowData.length;
			operandPoolLength = builder.operands.length;
			intsLength = builder.ints.length;
			blocksLength = builder.blocks.length;
			valuesLength = builder.values.length;
			argumentIdsLength = builder.argumentIds.length;
			bindingsLength = builder.bindings.length;
			opcodesLength = builder.opcodes.length;
		}
	}

	@:processWide("the pool of every body without floats: a body writes it only through `ownFloats`, which makes its own")
	static final EMPTY_FLOATS:Array<Float> = [];
	@:processWide("the pool of every body without strings or names: a body adds to one only through `own*`, which makes its own")
	static final EMPTY_STRINGS:Array<String> = [];

	/** No block, which a body without columns has: it is never read, as every column of it is empty, nor written. */
	static final EMPTY_BLOCK:IrBodyBlock = AtomicSlab.nullSlab();

	/**
	 * A frozen body over the columns a store held (`IrBodyCodec`), laid out in one block. Its rows are in block order, each
	 * linked to the next in its block, and each row's operands start where the row before's end: the links, operand starts,
	 * block bounds, value rows and opcode set are made from them.
	 */
	public static function ofColumns(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool,
			retention:IrRetention,
			stored:IrBodyColumns, nonNullMask:Int = 0):IrBody {
		var body = new IrBody(null, name, kind, result, inlineHint, retention, null, null, stored, null, nonNullMask);
		body.frozen = true;
		return body;
	}

	static inline function releaseColumn(column:IrColumn):Void
		if (column.length > 0)
			column.release();

	// The block, as words and bytes.
	static inline function allocateBlock(words:Int):IrBodyBlock
		return AtomicSlab.alloc(words << 2);

	static inline function freeBlock(block:IrBodyBlock):Void
		block.free();

	static inline function load(block:IrBodyBlock, at:Int):Int
		return block.getInt(at);

	static inline function store(block:IrBodyBlock, at:Int, value:Int):Void
		block.setInt(at, value);

	static inline function loadByte(block:IrBodyBlock, at:Int):Int
		return block.getByte(at);

	static inline function storeByte(block:IrBodyBlock, at:Int, value:Int):Void
		block.setByte(at, value);

	/** Copies `size` bytes of `source` from byte `sourceAt` to `target` from byte `targetAt`; the ranges may overlap. */
	static inline function copyBytes(target:IrBodyBlock, targetAt:Int, source:IrBodyBlock, sourceAt:Int, size:Int):Void
		target.copyFrom(targetAt, source, sourceAt, size);

	static inline function writeColumn(block:IrBodyBlock, at:Int, from:IrColumn):Void
		from.writeToSlab(block, at);

	static inline function writeByteColumn(block:IrBodyBlock, at:Int, from:IrByteColumn):Void
		from.writeToSlab(block, at);

	/** Word `at` of the block, read in place as a span reads: checked against the block, so a read outside it raises. */
	inline function word(at:Int):Int
		return get(at);

	/** `bytes` read and written as a block (`load`, `store`), for as long as they are. */
	static inline function blockOf(bytes:std.bytes.Bytes):IrBodyBlock
		return AtomicSlab.ofBytes(bytes);

	/**
	 * Throws when `index` is outside a column of `length` entries, column `column`: as every column lies inside the block, a
	 * read or write it lets through does too. Two signed tests jump directly, where an unsigned one is made a value first.
	 */
	inline function check(column:Int, index:Int, length:Int):Void {
		if (index >= length)
			throw outsideColumn(column, index);
		if (index < 0)
			throw outsideColumn(column, index);
	}

	static inline function copyWords(target:IrBodyBlock, targetAt:Int, source:IrBodyBlock, sourceAt:Int, words:Int):Void
		copyBytes(target, targetAt << 2, source, sourceAt << 2, words << 2);

	function outsideColumn(column:Int, index:Int):InternalError
		return new InternalError('IR body $name has no entry $index in its column $column of ${columnLength(column)} entries');

	// The layout: where each column starts, how long it is, and the block's size.

	/** Takes `shared`'s block and layout as they are. */
	function useLayoutOf(shared:IrBody):Void {
		operandPoolAt = shared.operandPoolAt;
		intsAt = shared.intsAt;
		blocksAt = shared.blocksAt;
		valuesAt = shared.valuesAt;
		argumentIdsAt = shared.argumentIdsAt;
		bindingsAt = shared.bindingsAt;
		opcodesAt = shared.opcodesAt;
		rowDataLength = shared.rowDataLength;
		operandPoolLength = shared.operandPoolLength;
		intsLength = shared.intsLength;
		blocksLength = shared.blocksLength;
		valuesLength = shared.valuesLength;
		argumentIdsLength = shared.argumentIdsLength;
		bindingsLength = shared.bindingsLength;
		opcodesLength = shared.opcodesLength;
		useBlock(shared.currentBlock(), shared.length);
	}

	/**
	 * Sets where each column starts for room for the given number of entries in each, and gives the size in words that needs:
	 * the lengths are left as they are.
	 */
	function layOut(rowData:Int, operandPool:Int, ints:Int, blocks:Int, values:Int, argumentIds:Int, bindings:Int,
			opcodes:Int):Int {
		operandPoolAt = rowData;
		intsAt = operandPoolAt + operandPool;
		blocksAt = intsAt + ints;
		valuesAt = blocksAt + blocks;
		argumentIdsAt = valuesAt + values;
		bindingsAt = argumentIdsAt + argumentIds;
		opcodesAt = bindingsAt + bindings;
		var size = opcodesAt + AtomicSlab.intSlotsForBytes(opcodes);
		if (size < 0 || opcodes < 0)
			throw new InternalError('IR body $name has columns of more words than a block holds');
		return size;
	}

	/** Lays out columns of exactly the given lengths in a new block (none when all are empty), their entries to be written. */
	function layOutFull(rowData:Int, operandPool:Int, ints:Int, blocks:Int, values:Int, argumentIds:Int, bindings:Int,
			opcodes:Int):Void {
		var size = layOut(rowData, operandPool, ints, blocks, values, argumentIds, bindings, opcodes);
		useBlock(size == 0 ? EMPTY_BLOCK : allocateBlock(size), size);
		rowDataLength = rowData;
		operandPoolLength = operandPool;
		intsLength = ints;
		blocksLength = blocks;
		valuesLength = values;
		argumentIdsLength = argumentIds;
		bindingsLength = bindings;
		opcodesLength = opcodes;
	}

	/**
	 * Lays out a draft of `builder`'s columns (`IrBodyBuilder.draft`) in the builder's own block, which every draft it makes
	 * reuses: so the room it gives each column, twice its entries, costs nothing past the first draft, and spares the edits a
	 * draft takes (placing phis, dropping unreached rows) from moving it. A draft that needs a larger block takes one of at
	 * least twice the size, which the builder keeps instead, its last given back at once.
	 */
	function layOutDraft(builder:IrBodyBuilder):Void {
		inline function room(length:Int):Int
			return (length << 1) + 16;
		var size = layOut(room(builder.rowData.length), room(builder.operands.length), room(builder.ints.length),
			room(builder.blocks.length), room(builder.values.length), room(builder.argumentIds.length),
			room(builder.bindings.length), room(builder.opcodes.length));
		if (size > builder.draftWords) {
			if (builder.draftWords > 0)
				freeBlock(builder.draftBlock);
			var doubled = builder.draftWords << 1;
			if (size < doubled)
				size = doubled;
			builder.draftBlock = allocateBlock(size);
			builder.draftWords = size;
		}
		useBlock(builder.draftBlock, builder.draftWords);
		draftOf = builder;
	}

	inline function columnAt(column:Int):Int
		return switch column {
			case ROW_DATA: 0;
			case OPERAND_POOL: operandPoolAt;
			case INTS: intsAt;
			case BLOCKS: blocksAt;
			case VALUES: valuesAt;
			case ARGUMENT_IDS: argumentIdsAt;
			case BINDINGS: bindingsAt;
			default: opcodesAt;
		};

	inline function columnLength(column:Int):Int
		return switch column {
			case ROW_DATA: rowDataLength;
			case OPERAND_POOL: operandPoolLength;
			case INTS: intsLength;
			case BLOCKS: blocksLength;
			case VALUES: valuesLength;
			case ARGUMENT_IDS: argumentIdsLength;
			case BINDINGS: bindingsLength;
			default: opcodesLength;
		};

	function setColumnLength(column:Int, value:Int):Void
		switch column {
			case ROW_DATA: rowDataLength = value;
			case OPERAND_POOL: operandPoolLength = value;
			case INTS: intsLength = value;
			case BLOCKS: blocksLength = value;
			case VALUES: valuesLength = value;
			case ARGUMENT_IDS: argumentIdsLength = value;
			case BINDINGS: bindingsLength = value;
			default: opcodesLength = value;
		}

	/** How many entries column `column` has room for: up to where the next one starts, or the block's end. */
	function capacity(column:Int):Int
		return column == OPCODES ? (length - opcodesAt) << 2 : columnAt(column + 1) - columnAt(column);

	/** Whether the block has room past the entries of its columns, which a packed form (`IrPackedBody`) would drop. */
	public inline function hasRoom():Bool
		return length != usedWords();

	/** Whether any thawed body currently shares this body's column block. */
	public inline function hasLends():Bool
		return lends > 0;

	/** How many words the entries of the columns take. */
	inline function usedWords():Int
		return rowDataLength + operandPoolLength + intsLength + blocksLength + valuesLength + argumentIdsLength
			+ bindingsLength + AtomicSlab.intSlotsForBytes(opcodesLength);

	inline function hasEntries():Bool
		return rowDataLength + operandPoolLength + intsLength + blocksLength + valuesLength + argumentIdsLength
			+ bindingsLength + opcodesLength > 0;

	/** Whether the block is this body's alone, so it may give it back: no other body shares it. */
	inline function ownsBlock():Bool
		return length > 0 && lender == null && lends == 0;

	/**
	 * Moves every column to a new block with room for the given entries in each, at least its length, giving the block it had
	 * to the worker for reuse or back to the collector when it was the body's alone. A draft's blocks are its builder's,
	 * which keeps the new one for the next draft. A body `growing` takes any spare block of the worker's that fits, one `settling`
	 * only one with little room past the entries (`sparesLittle`).
	 */
	function relayOut(rowData:Int, operandPool:Int, ints:Int, blocks:Int, values:Int, argumentIds:Int, bindings:Int,
			opcodes:Int, growing:Bool = false, settling:Bool = false):Void {
		var old = currentBlock(),
			oldSize = length,
			owned = ownsBlock(),
			oldOperandPool = operandPoolAt,
			oldInts = intsAt,
			oldBlocks = blocksAt,
			oldValues = valuesAt,
			oldArgumentIds = argumentIdsAt,
			oldBindings = bindingsAt,
			oldOpcodes = opcodesAt;
		var size = layOut(rowData, operandPool, ints, blocks, values, argumentIds, bindings, opcodes);
		var spare = (growing || settling) && draftOf == null ? IrEditBlock.find(size, true) : null;
		if (settling && spare != null && !sparesLittle(spare.words, size))
			spare = null;
		var block:IrBodyBlock;
		if (spare != null) {
			block = spare.block;
			size = spare.words;
			spare.words = 0;
			spare.block = EMPTY_BLOCK;
		} else
			block = size == 0 ? EMPTY_BLOCK : allocateBlock(size);
		if (size > 0) {
			copyWords(block, 0, old, 0, rowDataLength);
			copyWords(block, operandPoolAt, old, oldOperandPool, operandPoolLength);
			copyWords(block, intsAt, old, oldInts, intsLength);
			copyWords(block, blocksAt, old, oldBlocks, blocksLength);
			copyWords(block, valuesAt, old, oldValues, valuesLength);
			copyWords(block, argumentIdsAt, old, oldArgumentIds, argumentIdsLength);
			copyWords(block, bindingsAt, old, oldBindings, bindingsLength);
			copyBytes(block, opcodesAt << 2, old, oldOpcodes << 2, opcodesLength);
		}
		useBlock(block, size);
		var builder = draftOf;
		if (builder != null) {
			builder.draftBlock = block;
			builder.draftWords = size;
		}
		if (owned) {
			var slot = builder == null ? IrEditBlock.find(oldSize, false) : null;
			if (slot == null)
				freeBlock(old);
			else {
				if (slot.words > 0)
					freeBlock(slot.block);
				slot.block = old;
				slot.words = oldSize;
			}
		}
	}

	/**
	 * Gives back this thread's spare blocks, after the IR passes and between a server's builds. Bodies still in use own their
	 * blocks independently. A pool worker's go with its thread (`Parallel.releaseWorkers`).
	 */
	public static function releaseEditScratch():Void {
		var bins = IrEditBlock.spares.value;
		if (bins != null) {
			IrEditBlock.spares.value = null;
			for (slot in bins)
				if (slot.words > 0) {
					freeBlock(slot.block);
					slot.words = 0;
					slot.block = EMPTY_BLOCK;
				}
		}
		IrPackedBody.releaseDecodeScratch();
	}

	/** Moves the columns to a block of their exact size, or to none when they are all empty. */
	function pack():Void
		relayOut(rowDataLength, operandPoolLength, intsLength, blocksLength, valuesLength, argumentIdsLength,
			bindingsLength,
			opcodesLength);

	/**
	 * Room for `required` entries in column `column`: every column moves to a new block, this one with twice
	 * `required`, the others by half past their entries, as a pass that grows one column often grows others less. The
	 * room a column had is not kept: the last column of a draft has all of its builder's block past the others. With no column
	 * (-1), every column gets the others' room.
	 */
	function grow(column:Int, required:Int):Void {
		inline function room(of:Int):Int {
			if (of == column)
				return (required << 1) + 4;
			var length = columnLength(of);
			return length + (length >> 1) + 4;
		}
		// A row and its opcode are always appended together. Reserve whole rows and one opcode
		// per row so opcode growth never strands reserved row storage.
		var rows = Math.trunc((room(ROW_DATA) + ROW_STRIDE - 1) / ROW_STRIDE);
		relayOut(rows * ROW_STRIDE, room(OPERAND_POOL), room(INTS), room(BLOCKS), room(VALUES), room(ARGUMENT_IDS),
			room(BINDINGS), rows, true);
	}

	// The columns, read and written in place. A read is a span's, checked against the block, which bounds every column: an index
	// past its column reads a neighbour's entry, never memory outside the block. A write is checked against its column's length,
	// so an edit never changes another column.

	inline function rowDataCell(index:Int):Int
		return word(index);

	inline function setRowDataCell(index:Int, value:Int):Void {
		check(ROW_DATA, index, rowDataLength);
		store(currentBlock(), index, value);
	}

	inline function operandPoolCell(index:Int):Int
		return word(operandPoolAt + index);

	inline function setOperandPoolCell(index:Int, value:Int):Void {
		check(OPERAND_POOL, index, operandPoolLength);
		store(currentBlock(), operandPoolAt + index, value);
	}

	inline function intsCell(index:Int):Int
		return word(intsAt + index);

	inline function setIntsCell(index:Int, value:Int):Void {
		check(INTS, index, intsLength);
		store(currentBlock(), intsAt + index, value);
	}

	inline function blocksCell(index:Int):Int
		return word(blocksAt + index);

	inline function setBlocksCell(index:Int, value:Int):Void {
		check(BLOCKS, index, blocksLength);
		store(currentBlock(), blocksAt + index, value);
	}

	inline function valuesCell(index:Int):Int
		return word(valuesAt + index);

	inline function setValuesCell(index:Int, value:Int):Void {
		check(VALUES, index, valuesLength);
		store(currentBlock(), valuesAt + index, value);
	}

	inline function argumentIdsCell(index:Int):Int
		return word(argumentIdsAt + index);

	inline function bindingsCell(index:Int):Int
		return word(bindingsAt + index);

	inline function setBindingsCell(index:Int, value:Int):Void {
		check(BINDINGS, index, bindingsLength);
		store(currentBlock(), bindingsAt + index, value);
	}

	inline function opcodeAt(row:Int):Int {
		check(OPCODES, row, opcodesLength);
		return loadByte(currentBlock(), (opcodesAt << 2) + row);
	}

	inline function setOpcodeAt(row:Int, opcode:Int):Void {
		check(OPCODES, row, opcodesLength);
		storeByte(currentBlock(), (opcodesAt << 2) + row, opcode);
	}

	// Appends, one per column a push appends to: room is up to where the next column starts.

	inline function appendOperand(value:Int):Void {
		var at = operandPoolAt + operandPoolLength;
		if (at >= intsAt) {
			grow(OPERAND_POOL, operandPoolLength + 1);
			at = operandPoolAt + operandPoolLength;
		}
		store(currentBlock(), at, value);
		operandPoolLength++;
	}

	inline function appendInt(value:Int):Void {
		var at = intsAt + intsLength;
		if (at >= blocksAt) {
			grow(INTS, intsLength + 1);
			at = intsAt + intsLength;
		}
		store(currentBlock(), at, value);
		intsLength++;
	}

	inline function appendArgumentId(value:Int):Void {
		var at = argumentIdsAt + argumentIdsLength;
		if (at >= bindingsAt) {
			grow(ARGUMENT_IDS, argumentIdsLength + 1);
			at = argumentIdsAt + argumentIdsLength;
		}
		store(currentBlock(), at, value);
		argumentIdsLength++;
	}

	/** Appends 2 entries to `VALUES` in one room check. */
	inline function pushValue(type:Int, row:Int):Void {
		var count = valuesLength;
		if (valuesAt + count + 2 > argumentIdsAt)
			grow(VALUES, count + 2);
		var at = valuesAt + count;
		store(currentBlock(), at, type);
		store(currentBlock(), at + 1, row);
		valuesLength = count + 2;
	}

	/** Appends a row's 6 fields to `ROW_DATA` and its opcode to `OPCODES`. */
	inline function pushRow(opcode:Int, output:Int, aux:Int, position:Int, operandStart:Int, operandEnd:Int,
			previous:Int,
			next:Int):Void {
		var at = rowDataLength;
		if (at + ROW_STRIDE > operandPoolAt || (opcodesAt << 2) + opcodesLength >= length << 2)
			grow(ROW_DATA, at + ROW_STRIDE);
		var block = currentBlock();
		store(block, at, output);
		store(block, at + ROW_AUX, aux);
		store(block, at + ROW_POS, position);
		store(block, at + ROW_OPERANDS, rangeWord(operandStart, operandEnd));
		store(block, at + ROW_PREV, previous);
		store(block, at + ROW_NEXT, next);
		rowDataLength = at + ROW_STRIDE;
		storeByte(block, (opcodesAt << 2) + opcodesLength, opcode);
		opcodesLength++;
	}

	/** Inserts 3 entries at `at` of integer column `column`, moving the ones from `at` on. */
	function insert3(column:Int, at:Int, a:Int, b:Int, c:Int):Void {
		var length = columnLength(column);
		if (at < 0 || at > length)
			throw new InternalError('IR body $name cannot take 3 entries at $at in its column $column of $length entries');
		if (length + 3 > capacity(column))
			grow(column, length + 3);
		var block = currentBlock(), start = columnAt(column) + at;
		copyWords(block, start + 3, block, start, length - at);
		store(block, start, a);
		store(block, start + 1, b);
		store(block, start + 2, c);
		setColumnLength(column, length + 3);
	}

	/** Removes `count` entries of integer column `column` from `start`. */
	function splice(column:Int, start:Int, count:Int):Void {
		var length = columnLength(column);
		if (start < 0 || count < 0 || start + count > length)
			throw new InternalError('IR body $name has no entries $start...${start + count} in its column $column of $length entries');
		var block = currentBlock(), at = columnAt(column) + start;
		copyWords(block, at, block, at + count, length - start - count);
		setColumnLength(column, length - count);
	}

	/** Keeps the first `length` entries of column `column`: one no longer than that is left as it is. */
	inline function truncateColumn(column:Int, length:Int):Void
		if (length < columnLength(column))
			setColumnLength(column, length);

	/** Makes integer column `column` hold what `from` holds. */
	function assignColumn(column:Int, from:IrColumn):Void {
		var count = from.length;
		if (count > capacity(column))
			grow(column, count);
		if (count > 0)
			writeColumn(currentBlock(), columnAt(column), from);
		setColumnLength(column, count);
	}

	/** Makes `into` hold what integer column `column` holds. */
	function readColumn(column:Int, into:IrColumn):Void
		into.assignSlab(currentBlock(), columnAt(column), columnLength(column));

	/** Makes `into` hold the opcodes. */
	function readOpcodes(into:IrByteColumn):Void
		into.assignSlab(currentBlock(), opcodesAt << 2, opcodesLength);

	/** Copies integer column `column` into `target` from byte `at`, as little-endian 32-bit integers. */
	function writeColumnTo(column:Int, target:std.bytes.Bytes, at:Int):Void {
		var count = columnLength(column), from = columnAt(column);
		if (count > 0)
			currentBlock().copyToBytes(target, at, from << 2, count << 2);
	}

	/** Copies the opcodes into `target` from byte `at`, a byte each. */
	function writeOpcodesTo(target:std.bytes.Bytes, at:Int):Void {
		if (opcodesLength > 0)
			currentBlock().copyToBytes(target, at, opcodesAt << 2, opcodesLength);
	}

	/**
	 * This frozen body with auxiliary field `values[i]` in row `rows[i]`, frozen: a copy of this one's block, sharing its pools.
	 * For a field that stays meaningful for the row's opcode, a constant or a symbol id.
	 */
	public function withAuxes(rows:Array<Int>, values:Array<Int>):IrBody {
		if (!frozen)
			throw new InternalError('IR body $name is not frozen, so another body cannot share its pools');
		var result = new IrBody(null, name, kind, this.result, inlineHint, retention, this, null, null, null,
			nonNullMask);
		result.pack();
		result.stopSharing();
		for (index in 0...rows.length)
			result.setRowDataCell(rows[index] * ROW_STRIDE + ROW_AUX, values[index]);
		result.edited = edited;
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
		var result = new IrBody(null, name, kind, this.result, inlineHint, retention, this, null, null, null,
			nonNullMask);
		// The shared columns keep whatever an edit left in them, such as unlinked rows.
		result.edited = edited;
		result.frozen = true;
		return result;
	}

	// Rows.

	/** Every row number is below it, linked or not: it sizes a table indexed by row. */
	public inline function rowLimit():Int
		return opcodesLength;

	public inline function opcode(row:Int):IrOpcode
		return opcodeAt(row);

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
		return IrValueId.of(rowDataCell(row * ROW_STRIDE));

	public inline function operandCount(row:Int):Int {
		return rangeCount(rowDataCell(row * ROW_STRIDE + ROW_OPERANDS));
	}

	/** The row's operand `index`. */
	public inline function operand(row:Int, index:Int):IrValueId
		return IrValueId.of(operandPoolCell(rangeStart(rowDataCell(row * ROW_STRIDE + ROW_OPERANDS)) + index));

	public inline function aux(row:Int):Int
		return rowDataCell(row * ROW_STRIDE + ROW_AUX);

	/** How many entries the row's run in the int pool has: 0 unless its auxiliary field starts one (`IrOpcode.aux`). */
	public function runLength(row:Int):Int
		return switch opcode(row) {
			case IrOpcode.Phi: operandCount(row);
			case IrOpcode.StaticDataAddress: 1 + intsCell(aux(row));
			case IrOpcode.BeginTry: 3;
			case IrOpcode.ConstInt64: 2;
			case IrOpcode.Switch: 2 + intsCell(aux(row) + 1);
			case IrOpcode.EndTry, IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.Branch, IrOpcode.StructureGet,
				IrOpcode.StructureSet: 2;
			default: 0;
		};

	/** Entry `index` of the row's run in the int pool, for the opcodes whose auxiliary field starts one. */
	public inline function auxInt(row:Int, index:Int):Int
		return intsCell(rowDataCell(row * ROW_STRIDE + ROW_AUX) + index);

	/** Where the row comes from. */
	public inline function position(row:Int):IrPosition
		return IrPosition.ofInt(rowDataCell(row * ROW_STRIDE + ROW_POS));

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
	public function eachLocated(visit:(IrPosition) -> Void):Void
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

	public inline function string(row:Int):String {
		var packed = packedPools;
		return packed != null && (packedPoolMask & STRING_POOL) != 0 ? packed.stringAt(aux(row)) : strings[aux(row)];
	}

	/** Whether row `row`'s string constant equals `other`'s row `otherRow` without allocating Strings for packed pools. */
	public function sameString(row:Int, other:IrBody, otherRow:Int):Bool {
		var lp = (packedPoolMask & STRING_POOL) != 0 ? packedPools : null,
			rp = (other.packedPoolMask & STRING_POOL) != 0 ? other.packedPools : null;
		if (lp != null && rp != null)
			return lp.stringEqualsPacked(aux(row), rp, other.aux(otherRow));
		if (lp != null)
			return lp.stringEquals(aux(row), other.strings[other.aux(otherRow)]);
		if (rp != null)
			return rp.stringEquals(other.aux(otherRow), strings[aux(row)]);
		return strings[aux(row)] == other.strings[other.aux(otherRow)];
	}

	inline function hasStrings():Bool {
		var packed = packedPools;
		return packed != null && (packedPoolMask & STRING_POOL) != 0 ? packed.hasStrings() : strings.length > 0;
	}

	inline function stringCount():Int {
		var packed = packedPools;
		return packed != null && (packedPoolMask & STRING_POOL) != 0 ? packed.stringCount() : strings.length;
	}

	inline function valueNameLength():Int {
		var packed = packedPools;
		return packed != null && (packedPoolMask & VALUE_NAME_POOL) != 0 ? packed.valueNameLength() : valueNames.length;
	}

	function stringsForPack():Array<String> {
		var packed = packedPools;
		return packed != null && (packedPoolMask & STRING_POOL) != 0 ? packed.decodedStrings() : strings;
	}

	function valueNamesForPack():Array<String> {
		var packed = packedPools;
		return packed != null && (packedPoolMask & VALUE_NAME_POOL) != 0 ? packed.decodedValueNames() : valueNames;
	}

	function bindingIdentitiesForPack():Array<String> {
		var packed = packedPools;
		return packed != null && (packedPoolMask & BINDING_POOLS) != 0
			? packed.decodedBindingIdentities() : bindingIdentities;
	}

	function bindingNamesForPack():Array<String> {
		var packed = packedPools;
		return packed != null && (packedPoolMask & BINDING_POOLS) != 0 ? packed.decodedBindingNames() : bindingNames;
	}

	/** The name a row refers to, for the opcodes whose auxiliary field is a symbol id. */
	public function symbol(row:Int):IrSymbol
		return IrSymbol.at(switch opcode(row) {
			case IrOpcode.MethodCall: aux(row) >> 1;
			case IrOpcode.MakeEnum, IrOpcode.StructureGet, IrOpcode.StructureSet: auxInt(row, 0);
			default: aux(row);
		});

	/** The type a `TypeValue` row names. */
	public inline function typeOperand(row:Int):IrType
		return IrTypeIds.type(aux(row));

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
		return rowDataCell(row * ROW_STRIDE + ROW_NEXT);

	/** The row before `row` in its block, or -1 before the first. */
	public inline function previousRow(row:Int):Int
		return rowDataCell(row * ROW_STRIDE + ROW_PREV);

	// Blocks, in layout order.

	public inline function blockCount():Int
		return numBlocks;

	public inline function blockId(block:Int):Int
		return blocksCell(block * BLOCK_STRIDE);

	/** The block's first row, or -1 when it has none. */
	public inline function firstRow(block:Int):Int
		return blocksCell(block * BLOCK_STRIDE + BLOCK_FIRST);

	/** The block's last row, or -1 when it has none. */
	public inline function lastRow(block:Int):Int
		return blocksCell(block * BLOCK_STRIDE + BLOCK_LAST);

	/** The block's terminator row, or -1 when it has none yet. */
	public inline function terminatorRow(block:Int):Int {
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
			return opcodesLength - terminators;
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
			if (blocksCell(block * BLOCK_STRIDE) == id)
				return block;
		return -1;
	}

	// Values.

	/** Every value id is below it: it sizes a table indexed by value. */
	public inline function valueLimit():Int
		return valuesLength >> 1;

	public inline function hasValue(value:IrValueId):Bool {
		var idx = (value:Int) << 1;
		return idx < valuesLength && valuesCell(idx) >= 0;
	}

	public inline function valueTypeId(value:IrValueId):Int
		return valuesCell((value:Int) << 1);

	public inline function valueType(value:IrValueId):IrType
		return IrTypeIds.type(valuesCell((value:Int) << 1));

	/**
	 * The process-wide `SymbolId` of `value`'s named type (`Obj`, `Enum`, `EnumTag`, `Virtual`, `Abstract`),
	 * or `SymbolId.NONE` for unnamed types. Lock-free single array load.
	 */
	public inline function valueSymbolId(value:IrValueId):SymbolId
		return IrTypeIds.symbolId(valuesCell((value:Int) << 1));

	/** The source name of `value`, or `""` for a temporary. */
	public inline function valueName(value:IrValueId):String {
		var packed = packedPools;
		return packed != null && (packedPoolMask & VALUE_NAME_POOL) != 0 ? packed.valueNameAt(value)
			: (value:Int) < valueNames.length ? valueNames[value] : "";
	}

	/** Whether `value` is named `"this"`, avoiding string-pool decompression on packed bodies for value 0. */
	public inline function isThisValue(value:IrValueId):Bool {
		var packed = packedPools;
		return packed != null && (packedPoolMask & VALUE_NAME_POOL) != 0 ? packed.isThisValue(value)
			: (value:Int) < valueNames.length && valueNames[value] == "this";
	}

	/** Whether `value`'s name equals `other`'s `otherValue` without allocating Strings for packed pools. */
	public inline function sameValueName(value:IrValueId, other:IrBody, otherValue:IrValueId):Bool {
		var lp = (packedPoolMask & VALUE_NAME_POOL) != 0 ? packedPools : null,
			rp = (other.packedPoolMask & VALUE_NAME_POOL) != 0 ? other.packedPools : null;
		return if (lp != null && rp != null)
			lp.valueNameEqualsPacked(value, rp, otherValue);
		else if (lp != null)
			lp.valueNameEquals(value, (otherValue:Int) < other.valueNames.length ? other.valueNames[otherValue] : "");
		else if (rp != null)
			rp.valueNameEquals(otherValue, (value:Int) < valueNames.length ? valueNames[value] : "");
		else
			((value:Int) < valueNames.length ? valueNames[value] : "")
				== ((otherValue:Int) < other.valueNames.length ? other.valueNames[otherValue] : "");
	}

	/** Value `value` as an `IrValue` (its id, name and type), for code that reads values as objects. */
	public function value(value:IrValueId):IrValue
		return new IrValue(value, valueName(value), valueType(value));

	/** The operands of `row` from `from` on, as `IrValue`s (`value`). */
	public function operandValues(row:Int, from:Int):Array<IrValue>
		return [for (index in from...operandCount(row)) this.value(operand(row, index))];

	/** The row defining the value, or -1 for an argument or a value no linked row defines. */
	public inline function definingRow(value:IrValueId):Int
		return valuesCell(((value:Int) << 1) | 1);

	public inline function argumentCount():Int
		return argumentIdsLength;

	public inline function argument(index:Int):IrValueId
		return IrValueId.of(argumentIdsCell(index));

	// Debug bindings.

	public inline function bindingCount():Int
		return bindingsLength >> 2;

	public inline function bindingValue(index:Int):IrValueId
		return IrValueId.of(bindingsCell((index << 2) | BINDING_VALUE));

	public inline function bindingIdentity(index:Int):String {
		var packed = packedPools;
		return packed != null && (packedPoolMask & BINDING_POOLS) != 0
			? packed.bindingIdentityAt(index) : bindingIdentities[index];
	}

	public inline function bindingName(index:Int):String {
		var packed = packedPools;
		return packed != null && (packedPoolMask & BINDING_POOLS) != 0
			? packed.bindingNameAt(index) : bindingNames[index];
	}

	/** Whether binding `index`'s identity and name match `other`'s without allocating Strings for packed pools. */
	public function sameBindingStrings(index:Int, other:IrBody, otherIndex:Int):Bool {
		var lp = (packedPoolMask & BINDING_POOLS) != 0 ? packedPools : null,
			rp = (other.packedPoolMask & BINDING_POOLS) != 0 ? other.packedPools : null;
		if (lp != null && rp != null)
			return lp.bindingIdentityEqualsPacked(index, rp, otherIndex)
				&& lp.bindingNameEqualsPacked(index, rp, otherIndex);
		if (lp != null)
			return lp.bindingIdentityEquals(index, other.bindingIdentities[otherIndex])
				&& lp.bindingNameEquals(index, other.bindingNames[otherIndex]);
		if (rp != null)
			return rp.bindingIdentityEquals(otherIndex, bindingIdentities[index])
				&& rp.bindingNameEquals(otherIndex, bindingNames[index]);
		return bindingIdentities[index] == other.bindingIdentities[otherIndex]
			&& bindingNames[index] == other.bindingNames[otherIndex];
	}

	public inline function bindingAnchor(index:Int):Int
		return bindingsCell(index << 2);

	public inline function bindingScopeStart(index:Int):Int
		return bindingsCell((index << 2) | BINDING_START);

	public inline function bindingScopeEnd(index:Int):Int
		return bindingsCell((index << 2) | BINDING_END);

	// Ownership.

	/** Whether the body has let its columns go (`release`). */
	public var released(default, null) = false;

	/**
	 * Lets the columns go, for the holder of the body's last reference once it has read it for the last time (a backend that
	 * consumes its program, `CompileOptions.keepIr`). Blocks no other body shares go back to the collector at once, to hold the
	 * next allocations; shared ones are only dropped. The body is empty after: a read of a row is out of range.
	 */
	public function release():Void
		letGo(false);

	/**
	 * Lets the columns go as `release` does, with a block no other body shares kept as one of the thread's spare blocks, for
	 * the next body that grows: for a pass that edits one body after another and keeps a compacted copy of each, whose last
	 * and largest block would else be allocated again for every one.
	 */
	public function recycle():Void
		letGo(true);

	function letGo(spare:Bool):Void {
		if (released)
			return;
		released = true;
		if (ownsBlock()) {
			var slot = spare && draftOf == null ? IrEditBlock.find(length, false) : null;
			if (slot == null)
				freeBlock(currentBlock());
			else {
				if (slot.words > 0)
					freeBlock(slot.block);
				slot.block = currentBlock();
				slot.words = length;
			}
		}
		stopSharing();
		numBlocks = 0;
		aliases = null;
		useBlock(EMPTY_BLOCK, 0);
		rowDataLength = 0;
		operandPoolLength = 0;
		intsLength = 0;
		blocksLength = 0;
		valuesLength = 0;
		argumentIdsLength = 0;
		bindingsLength = 0;
		opcodesLength = 0;
		wideRanges = NO_RANGES;
		floats = EMPTY_FLOATS;
		strings = EMPTY_STRINGS;
		valueNames = EMPTY_STRINGS;
		bindingIdentities = EMPTY_STRINGS;
		bindingNames = EMPTY_STRINGS;
		packedPools = null;
		packedPoolMask = 0;
	}

	/**
	 * This body for the holder of its only reference to edit in place though it was frozen, or null when another body shares its
	 * columns: for a backend that consumes its program, where no cache holds it.
	 * Restricted to `IrBodyEdit` so all passes manage edit ownership and discard/re-freeze invariants uniformly.
	 */
	@:allow(compiler.ir.IrBodyEdit)
	function claim():Null<IrBody> {
		if (lender != null || lends > 0)
			return null;
		frozen = false;
		// A frozen body's pools may be shared with bodies thawed from it, which do not say so.
		sharedPools = ALL_POOLS;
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
	 * `retained` past this compile (a session's caches) is compacted first, so what a session keeps holds only what it reads,
	 * unless its edits left it as a compaction would (`compactedInPlace`); one the compile drops when it ends is frozen as it is.
	 * One frozen as it is that a session may still come to keep is `exact`: a block with room to spare has no packed form.
	 */
	public function freeze(retained:Bool, ?builder:IrBodyBuilder, exact:Bool = false):IrBody {
		var result = retained ? prepareForRetention(builder) : this;
		if (!result.frozen) {
			result.frozen = true;
			result.repackIfGrown(retained || exact);
			result.shareEmptyColumns();
		}
		return result;
	}

	/** Prepare an owned body for a cache. Workers may do this before the publishing thread freezes it. */
	public function prepareForRetention(?builder:IrBodyBuilder):IrBody
		return edited && !compactedInPlace() ? IrBodyBuilder.compact(this, builder) : this;

	/**
	 * Whether the columns are already what a compaction (`IrBodyBuilder.compact`) would make of them, which the body then
	 * takes as made by one: not edited, its opcode set exact. So are they when the edits only overwrote entries in place or
	 * added values: every row linked and numbered in block order, each row's operands and pool runs following the row
	 * before's, the pools holding only what the rows name, each value's defining row the first that defines it, no alias
	 * left. A compaction would copy such a body as it is.
	 */
	function compactedInPlace():Bool {
		if (frozen || sharing || draftOf != null || trial != null || (aliases != null && aliases.length > 0))
			return false;
		var limit = valueLimit();
		if (valueNameLength() > limit)
			return false;
		var row = 0, operandAt = 0, intAt = 0, floatAt = 0, stringAt = 0, set0 = 0, set1 = 0, set2 = 0;
		for (block in 0...numBlocks) {
			var bBase = block * BLOCK_STRIDE, first = row, next = blocksCell(bBase + BLOCK_FIRST);
			while (next >= 0) {
				if (next != row)
					return false;
				var rBase = row * ROW_STRIDE;
				if (rowDataCell(rBase + ROW_PREV) != (row == first ? -1 : row - 1)
					|| rangeStart(rowDataCell(rBase + ROW_OPERANDS)) != operandAt)
					return false;
				var end = operandEnd(row);
				if (end < operandAt)
					return false;
				operandAt = end;
				var opcode:IrOpcode = opcodeAt(row), aux = rowDataCell(rBase + ROW_AUX);
				switch opcode.aux() {
					case FloatIndex:
						if (aux != floatAt++)
							return false;
					case StringIndex:
						if (aux != stringAt++)
							return false;
					case IntRun, SymbolRun, SymbolPair:
						if (aux != intAt)
							return false;
						intAt += runLength(row);
					default:
				}
				var output = rowDataCell(rBase);
				if (output >= 0) {
					if (output >= limit)
						return false;
					var defining = valuesCell((output << 1) | 1);
					if (defining < 0 || defining > row || rowDataCell(defining * ROW_STRIDE) != output)
						return false;
				}
				switch opcode.setWord() {
					case 0: set0 |= opcode.setBit();
					case 1: set1 |= opcode.setBit();
					default: set2 |= opcode.setBit();
				}
				row++;
				next = rowDataCell(rBase + ROW_NEXT);
			}
			if (blocksCell(bBase + BLOCK_LAST) != (row > first ? row - 1 : -1))
				return false;
		}
		if (row != opcodesLength || operandAt != operandPoolLength || intAt != intsLength || floatAt != floats.length
			|| stringAt != stringCount())
			return false;
		for (value in 0...limit) {
			var defining = valuesCell((value << 1) | 1);
			if (defining >= 0 && (defining >= row || rowDataCell(defining * ROW_STRIDE) != value))
				return false;
		}
		opcodeSet0 = set0;
		opcodeSet1 = set1;
		opcodeSet2 = set2;
		edited = false;
		return true;
	}

	/**
	 * Packs the columns of a frozen body whose edits left its block room to spare: into a block of their `exact` size when a
	 * cache may hold the body. One the compile drops when it ends keeps a block with little room to spare (`sparesLittle`), its own
	 * or one the worker has spare, as copying it would allocate as much again for the room of a few rows. A body no edit marked
	 * is packed exactly, as `freeze(true)` later returns it as it is.
	 */
	function repackIfGrown(exact:Bool):Void {
		if (!ownsBlock() || !hasRoom())
			return;
		if (exact || !edited)
			pack();
		else if (!sparesLittle(length, usedWords()))
			relayOut(rowDataLength, operandPoolLength, intsLength, blocksLength, valuesLength, argumentIdsLength,
				bindingsLength, opcodesLength, false, true);
	}

	/** Whether a block of `words` words holds columns of `used` with at most a quarter of them to spare. */
	static inline function sparesLittle(words:Int, used:Int):Bool
		return words - used <= (used >> 2);

	/** Gives a frozen body without entries `EMPTY_BLOCK`, and empty pools the shared empty ones, so it holds nothing idle. */
	function shareEmptyColumns():Void {
		if (lender != null)
			return;
		if (lends == 0 && length > 0 && !hasEntries())
			pack();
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

	/**
	 * The body a pass edits for this one: this one when no cache holds it (it is not frozen), else a copy (`thaw`).
	 * Restricted to `IrBodyEdit` so passes always go through `IrBodyEdit`.
	 */
	@:allow(compiler.ir.IrBodyEdit)
	inline function forEditing(?builder:IrBodyBuilder):IrBody
		return frozen ? thaw(builder) : this;

	/**
	 * A copy of this body that a pass may edit: compacted, or column for column when no edit left anything to drop.
	 * Restricted to `IrBodyEdit` (and `IrBodyMain` for low-level `IrBody` unit tests) so passes always manage edit
	 * ownership and recycling through `IrBodyEdit`.
	 */
	@:allow(compiler.ir.IrBodyEdit)
	@:allow(IrBodyMain)
	function thaw(?builder:IrBodyBuilder):IrBody
		return thawAs(name, kind, this.result, inlineHint, retention, builder);

	/**
	 * A copy of this body that a pass may edit, as the function `name` of `kind` returning the type with id `result`: for a pass
	 * that makes another function of this one's code. A frozen body that no edit made shares its columns until the first edit.
	 */
	public function thawAs(name:String, kind:IrFunctionKind, result:Int, inlineHint:Bool, retention:IrRetention,
			?builder:IrBodyBuilder):IrBody {
		if (edited)
			return IrBodyBuilder.compactAs(this, name, kind, result, inlineHint, retention, builder);
		if (frozen) {
			var shared = new IrBody(null, name, kind, result, inlineHint, retention, this, null, null, null,
				nonNullMask);
			shared.sharing = true;
			return shared;
		}
		return IrBodyBuilder.copyAs(this, name, kind, result, inlineHint, retention, builder, nonNullMask);
	}

	// Edits, in place. Each requires the body not to be frozen.

	inline function editing():Void {
		if (frozen)
			throw new InternalError('IR body $name is frozen: a cache holds it, and a pass may only change a copy');
		if (sharing)
			unshare(false);
		edited = true;
		edits++;
	}

	/**
	 * A pass that plans insertions after other edits can detach with room for them on the first copy.
	 * Leaves private storage alone and does not count as an edit. Actual appends still check capacity.
	 */
	public inline function prepareForAppend():Void {
		if (sharing && !frozen)
			unshare(true);
	}

	inline function appending():Void {
		prepareForAppend();
		editing();
	}

	/**
	 * Copies the block this body shares with the frozen body it was thawed from, before its first edit: at its exact size, or
	 * with room for an edit that appends. The pools stay shared until the body writes one (`sharedPools`).
	 */
	function unshare(room:Bool):Void {
		sharing = false;
		if (room)
			grow(-1, 0);
		else
			pack();
		stopSharing();
	}

	// The pools, this body's own to write: each is copied first when another body may hold it (`sharedPools`), or made when it
	// is the shared empty one.

	function ownFloats():Array<Float> {
		if (floats == EMPTY_FLOATS)
			floats = [];
		else if (sharedPools & FLOAT_POOL != 0)
			floats = floats.copy();
		sharedPools &= ~FLOAT_POOL;
		return floats;
	}

	function ownStrings():Array<String> {
		var packed = packedPools;
		if (packed != null && (packedPoolMask & STRING_POOL) != 0) {
			strings = packed.copyStrings();
			packedPoolMask &= ~STRING_POOL;
			if (packedPoolMask == 0)
				packedPools = null;
		} else if (strings == EMPTY_STRINGS)
			strings = [];
		else if (sharedPools & STRING_POOL != 0)
			strings = strings.copy();
		sharedPools &= ~STRING_POOL;
		return strings;
	}

	function ownValueNames():Array<String> {
		var packed = packedPools;
		if (packed != null && (packedPoolMask & VALUE_NAME_POOL) != 0) {
			valueNames = packed.copyValueNames();
			packedPoolMask &= ~VALUE_NAME_POOL;
			if (packedPoolMask == 0)
				packedPools = null;
		} else if (valueNames == EMPTY_STRINGS)
			valueNames = [];
		else if (sharedPools & VALUE_NAME_POOL != 0)
			valueNames = valueNames.copy();
		sharedPools &= ~VALUE_NAME_POOL;
		return valueNames;
	}

	function ownBindingNames():Void {
		var packed = packedPools;
		if (packed != null && (packedPoolMask & BINDING_POOLS) != 0) {
			bindingIdentities = packed.copyBindingIdentities();
			bindingNames = packed.copyBindingNames();
			packedPoolMask &= ~BINDING_POOLS;
			if (packedPoolMask == 0)
				packedPools = null;
		} else if (sharedPools & BINDING_POOLS != 0) {
			bindingIdentities = bindingIdentities.copy();
			bindingNames = bindingNames.copy();
		} else {
			// the shared empty array, which every body without bindings holds, is never written
			if (bindingIdentities == EMPTY_STRINGS)
				bindingIdentities = [];
			if (bindingNames == EMPTY_STRINGS)
				bindingNames = [];
		}
		sharedPools &= ~BINDING_POOLS;
	}

	/** An edit that overwrites a pool entry or a binding, which a trial does not remember. */
	inline function overwriting():Void {
		editing();
		noTrial();
	}

	inline function noTrial():Void
		if (trial != null)
			throw new InternalError('IR body $name has a trial open, which could not undo this edit');

	/** Unlinks `row` from block `block` (an index); its output loses its defining row. */
	public function removeRow(block:Int, row:Int):Void {
		editing();
		var rBase = row * ROW_STRIDE, bBase = block * BLOCK_STRIDE;
		var previous = rowDataCell(rBase + ROW_PREV), next = rowDataCell(rBase + ROW_NEXT);
		if (previous >= 0)
			setRowDataCell(previous * ROW_STRIDE + ROW_NEXT, next);
		else if (blocksCell(bBase + BLOCK_FIRST) == row)
			setBlocksCell(bBase + BLOCK_FIRST, next);
		else
			throw new InternalError('IR body row $row is not in block ${blocksCell(bBase)}');
		if (next >= 0)
			setRowDataCell(next * ROW_STRIDE + ROW_PREV, previous);
		else
			setBlocksCell(bBase + BLOCK_LAST, previous);
		setRowDataCell(rBase + ROW_PREV, UNLINKED);
		setRowDataCell(rBase + ROW_NEXT, UNLINKED);
		var out = rowDataCell(rBase);
		if (out >= 0 && valuesCell((out << 1) | 1) == row)
			setValuesCell((out << 1) | 1, -1);
	}

	/** Removes block `block` (an index) from the layout, and its rows from the body. */
	public function removeBlock(block:Int):Void {
		editing();
		var bBase = block * BLOCK_STRIDE;
		var row = blocksCell(bBase + BLOCK_FIRST);
		while (row >= 0) {
			var rBase = row * ROW_STRIDE;
			var next = rowDataCell(rBase + ROW_NEXT);
			var out = rowDataCell(rBase);
			if (out >= 0 && valuesCell((out << 1) | 1) == row)
				setValuesCell((out << 1) | 1, -1);
			setRowDataCell(rBase + ROW_PREV, UNLINKED);
			setRowDataCell(rBase + ROW_NEXT, UNLINKED);
			row = next;
		}
		splice(BLOCKS, bBase, BLOCK_STRIDE);
		numBlocks--;
	}

	public function setAux(row:Int, value:Int):Void {
		overwriting();
		setRowDataCell(row * ROW_STRIDE + ROW_AUX, value);
	}

	/**
	 * Makes `row` another operation, `opcode` with auxiliary field `aux`, keeping its output and operands: for an operation
	 * whose operands are the same values in the same order, and whose auxiliary field is no run in a pool.
	 */
	public function setOperation(row:Int, opcode:IrOpcode, aux:Int):Void {
		overwriting();
		mark(opcode);
		setOpcodeAt(row, opcode);
		setRowDataCell(row * ROW_STRIDE + ROW_AUX, aux);
	}

	/** Sets entry `index` of the row's run in the int pool. */
	public function setAuxInt(row:Int, index:Int, value:Int):Void {
		overwriting();
		setIntsCell(rowDataCell(row * ROW_STRIDE + ROW_AUX) + index, value);
	}

	/** Removes input `index` of phi `row`, keeping the others in order. */
	public function removePhiInput(row:Int, index:Int):Void {
		shiftPhiInput(row, index, -1);
	}

	/** Replace the predecessor and keep the order produced by appending its input then dropping the old one. */
	public function redirectPhiInput(row:Int, index:Int, predecessor:Int):Void {
		shiftPhiInput(row, index, predecessor);
	}

	inline function shiftPhiInput(row:Int, index:Int, predecessor:Int):Void {
		overwriting();
		var rBase = row * ROW_STRIDE;
		var range = rowDataCell(rBase + ROW_OPERANDS),
			start = rangeStart(range),
			end = start + rangeCount(range),
			aux = rowDataCell(rBase + ROW_AUX),
			value = predecessor < 0 ? 0 : operandPoolCell(start + index);
		for (from in index + 1...end - start) {
			setOperandPoolCell(start + from - 1, operandPoolCell(start + from));
			setIntsCell(aux + from - 1, intsCell(aux + from));
		}
		if (predecessor < 0)
			setRowDataCell(rBase + ROW_OPERANDS, rangeWord(start, end - 1));
		else {
			setOperandPoolCell(end - 1, value);
			setIntsCell(aux + end - start - 1, predecessor);
		}
	}

	/** Adds an input to phi `row`, `value` from block `block`, after the others. */
	public function addPhiInput(row:Int, block:Int, value:IrValueId):Void {
		appending();
		noTrial();
		var rBase = row * ROW_STRIDE;
		var range = rowDataCell(rBase + ROW_OPERANDS),
			start = rangeStart(range),
			end = start + rangeCount(range),
			aux = rowDataCell(rBase + ROW_AUX),
			count = end - start;
		// The runs grow where they are when both end their pools; otherwise they move to the ends.
		if (end != operandPoolLength || aux + count != intsLength) {
			var newStart = operandPoolLength, newAux = intsLength;
			for (index in 0...count) {
				appendOperand(operandPoolCell(start + index));
				appendInt(intsCell(aux + index));
			}
			start = newStart;
			setRowDataCell(rBase + ROW_AUX, newAux);
		}
		appendOperand(value);
		appendInt(block);
		setRowDataCell(rBase + ROW_OPERANDS, rangeWord(start, operandPoolLength));
	}

	/** Sets operand `index` of `row`. */
	public function setOperand(row:Int, index:Int, value:IrValueId):Void {
		overwriting();
		setOperandPoolCell(rangeStart(rowDataCell(row * ROW_STRIDE + ROW_OPERANDS)) + index, value);
	}

	/** Makes `ids` the function's arguments, in order: for a pass that changes how the function is called. */
	public function setArguments(ids:Array<IrValueId>):Void {
		overwriting();
		truncateColumn(ARGUMENT_IDS, 0);
		for (id in ids)
			appendArgumentId(id);
	}

	/** Gives value `value` the type with id `typeId`: for a pass that changes how a type is represented. */
	public function setValueType(value:IrValueId, typeId:Int):Void {
		overwriting();
		setValuesCell((value:Int) << 1, typeId);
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
		appending();
		var id:Int = value, targetLen = (id + 1) << 1;
		while (valuesLength < targetLen)
			pushValue(-1, -1);
		var idx = id << 1, known = valuesCell(idx);
		if (known < 0) {
			setValuesCell(idx, typeId);
			if (name != "")
				IrBodyColumns.setName(ownValueNames(), id, name);
		} else if (known != typeId && !IrTypeIdentity.same(IrTypeIds.type(known), IrTypeIds.type(typeId)))
			throw new InternalError('IR body value $id is ${IrTypeIds.type(known)} and ${IrTypeIds.type(typeId)}');
	}

	/** A new value of this body, with the next id. */
	public function newValue(name:String, typeId:Int):IrValueId {
		appending();
		var id = valuesLength >> 1;
		pushValue(typeId, -1);
		if (name != "")
			IrBodyColumns.setName(ownValueNames(), id, name);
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
		appending();
		rowOperandsFrom = operandPoolLength;
	}

	public inline function pushOperand(value:IrValueId):Void {
		appending();
		appendOperand(value);
	}

	/** Appends `value` to the int pool and gives its index. */
	public inline function pushInt(value:Int):Int {
		appending();
		appendInt(value);
		return intsLength - 1;
	}

	/** Adds a float to the pool and gives its index, for a `ConstFloat` row's auxiliary field. */
	public inline function addFloat(value:Float):Int {
		editing();
		return ownFloats().push(value) - 1;
	}

	/** Adds a string to the pool and gives its index, for a `ConstString` row's auxiliary field. */
	public inline function addString(value:String):Int {
		editing();
		return ownStrings().push(value) - 1;
	}

	/** Makes the row begun, unlinked: `linkBefore` or `linkAfter` puts it in a block. */
	public function endRow(opcode:IrOpcode, output:IrValueId, aux:Int, position:IrPosition):Int {
		var row = opcodesLength, operandEnd = operandPoolLength;
		mark(opcode);
		pushRow(opcode, output, aux, position.toInt(), rowOperandsFrom, operandEnd, UNLINKED, UNLINKED);
		rowOperandsFrom = operandEnd;
		return row;
	}

	/**
	 * Makes a copy of `source`'s row `row` here, unlinked: each operand and the output renamed through `values` (by source
	 * value id; -1 keeps the id), each block it names through `blocks` when given, its pool entries copied.
	 */
	public function copyRow(source:IrBody, row:Int, values:Array<Int>, ?blocks:Array<Int>):Int {
		beginRow();
		var srcBase = row * ROW_STRIDE;
		var range = source.rowDataCell(srcBase + ROW_OPERANDS),
			start = source.rangeStart(range),
			end = start + source.rangeCount(range);
		if (start < end) {
			for (index in start...end)
				appendOperand(renamed(source.operandPoolCell(index), values));
		}
		var aux = source.rowDataCell(srcBase + ROW_AUX), opcode = source.opcode(row);
		var copied = switch opcode {
			case IrOpcode.ConstFloat: addFloat(source.floats[aux]);
			case IrOpcode.ConstString: addString(source.string(row));
			case IrOpcode.StaticDataAddress: copyInts(source, aux, 1 + source.intsCell(aux));
			case IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.ConstInt64, IrOpcode.StructureGet,
				IrOpcode.StructureSet: copyInts(source, aux, 2);
			case IrOpcode.Phi:
				var intStart = intsLength;
				for (index in 0...end - start)
					appendInt(renamedBlock(source.intsCell(aux + index), blocks));
				intStart;
			case IrOpcode.BeginTry:
				var intStart = pushInt(renamedBlock(source.intsCell(aux), blocks));
				appendInt(renamedBlock(source.intsCell(aux + 1), blocks));
				appendInt(source.intsCell(aux + 2));
				intStart;
			case IrOpcode.EndTry:
				var intStart = pushInt(renamedBlock(source.intsCell(aux), blocks));
				appendInt(source.intsCell(aux + 1));
				intStart;
			case IrOpcode.Jump: renamedBlock(aux, blocks);
			case IrOpcode.Branch:
				var intStart = pushInt(renamedBlock(source.intsCell(aux), blocks));
				appendInt(renamedBlock(source.intsCell(aux + 1), blocks));
				intStart;
			case IrOpcode.Switch:
				var intStart = pushInt(renamedBlock(source.intsCell(aux), blocks)),
					count = source.intsCell(aux + 1);
				appendInt(count);
				for (index in 0...count)
					appendInt(renamedBlock(source.intsCell(aux + 2 + index), blocks));
				intStart;
			default: aux;
		};
		var out = source.rowDataCell(srcBase);
		return endRow(opcode, IrValueId.of(out >= 0 ? renamed(out, values) : -1), copied,
			IrPosition.ofInt(source.rowDataCell(srcBase + ROW_POS)));
	}

	static inline function renamed(id:Int, values:Array<Int>):Int
		return id >= 0 && id < values.length && values[id] >= 0 ? values[id] : id;

	static inline function renamedBlock(id:Int, blocks:Null<Array<Int>>):Int
		return blocks == null ? id : blocks[id];

	function copyInts(source:IrBody, start:Int, count:Int):Int {
		var result = intsLength;
		for (index in start...start + count)
			appendInt(source.intsCell(index));
		return result;
	}

	/** Links `row`, made by `endRow` or `copyRow`, into block `block` (an index) after `after`, or first when `after` is -1. */
	public function linkAfter(block:Int, after:Int, row:Int):Void {
		editing();
		var bBase = block * BLOCK_STRIDE, rBase = row * ROW_STRIDE;
		var next = after >= 0 ? rowDataCell(after * ROW_STRIDE + ROW_NEXT) : blocksCell(bBase + BLOCK_FIRST);
		setRowDataCell(rBase + ROW_PREV, after);
		setRowDataCell(rBase + ROW_NEXT, next);
		if (after >= 0)
			setRowDataCell(after * ROW_STRIDE + ROW_NEXT, row);
		else
			setBlocksCell(bBase + BLOCK_FIRST, row);
		if (next >= 0)
			setRowDataCell(next * ROW_STRIDE + ROW_PREV, row);
		else
			setBlocksCell(bBase + BLOCK_LAST, row);
		var out = rowDataCell(rBase);
		if (out >= 0)
			setValuesCell((out << 1) | 1, row);
	}

	/** Links `row` into block `block` (an index) before `before`, or last when `before` is -1. */
	public inline function linkBefore(block:Int, before:Int, row:Int):Void
		linkAfter(block, before >= 0 ? previousRow(before) : lastRow(block), row);

	/** Adds an empty block with id `id` to the layout at index `at`. */
	public function addBlock(at:Int, id:Int):Void {
		appending();
		insert3(BLOCKS, at * BLOCK_STRIDE, id, -1, -1);
		numBlocks++;
	}

	/** Moves `row` and every row after it in block `from` (an index) to the end of block `to`. */
	public function moveTail(from:Int, row:Int, to:Int):Void {
		editing();
		var rBase = row * ROW_STRIDE, fromBase = from * BLOCK_STRIDE, toBase = to * BLOCK_STRIDE;
		var previous = rowDataCell(rBase + ROW_PREV), last = blocksCell(fromBase + BLOCK_LAST);
		if (previous >= 0)
			setRowDataCell(previous * ROW_STRIDE + ROW_NEXT, -1);
		else
			setBlocksCell(fromBase + BLOCK_FIRST, -1);
		setBlocksCell(fromBase + BLOCK_LAST, previous);
		var tail = blocksCell(toBase + BLOCK_LAST);
		setRowDataCell(rBase + ROW_PREV, tail);
		if (tail >= 0)
			setRowDataCell(tail * ROW_STRIDE + ROW_NEXT, row);
		else
			setBlocksCell(toBase + BLOCK_FIRST, row);
		setBlocksCell(toBase + BLOCK_LAST, last);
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
		for (index in 0...operandPoolLength)
			setOperandPoolCell(index, resolve(IrValueId.of(operandPoolCell(index))));
		var bCount = bindingCount();
		for (index in 0...bCount) {
			var idx = (index << 2) | BINDING_VALUE;
			setBindingsCell(idx, resolve(IrValueId.of(bindingsCell(idx))));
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
		into.rows = opcodesLength;
		into.operands = operandPoolLength;
		into.wide = wideRanges.length;
		into.ints = intsLength;
		into.floats = floats.length;
		into.strings = stringCount();
		into.nameCount = valueNameLength();
		into.numBlocks = numBlocks;
		readColumn(ROW_DATA, into.rowData);
		readColumn(BLOCKS, into.blocks);
		readColumn(VALUES, into.valueData);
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
		truncateColumn(OPCODES, saved.rows);
		truncateColumn(OPERAND_POOL, saved.operands);
		if (wideRanges.length > saved.wide)
			wideRanges.truncate(saved.wide);
		truncateColumn(INTS, saved.ints);
		floats.truncate(saved.floats);
		if ((packedPoolMask & STRING_POOL) == 0 && strings.length > saved.strings)
			strings.truncate(saved.strings);
		if ((packedPoolMask & VALUE_NAME_POOL) == 0 && valueNames.length > saved.nameCount)
			valueNames.truncate(saved.nameCount);
		assignColumn(ROW_DATA, saved.rowData);
		assignColumn(BLOCKS, saved.blocks);
		numBlocks = saved.numBlocks;
		assignColumn(VALUES, saved.valueData);
		if (saved.aliases.length > 0) {
			var map = aliases;
			if (map == null) {
				map = [];
				aliases = map;
			}
			IrBodyTrial.save(map, saved.aliases);
		} else if (aliases != null)
			aliases.truncate(0);
		rowOperandsFrom = operandPoolLength;
		edited = saved.edited;
		edits = saved.edits;
	}

	/**
	 * Records that `value` is the variable `name` of a function inlined here: the frame `marker`'s inline chain names
	 * (`IrPosition.isInlined`). Such a binding describes the value to a debugger and no more: no pass may keep a value or
	 * change a row for it, and it may be left naming a value that no row makes any more.
	 */
	/** Ensures room for `extra` more bindings so a batch of inline bindings grows the slab at most once. */
	public function reserveBindings(extra:Int):Void {
		if (extra <= 0)
			return;
		overwriting();
		var required = bindingsLength + extra * BINDING_STRIDE;
		if (required > capacity(BINDINGS))
			grow(BINDINGS, required);
	}

	public function addInlineBinding(identity:String, name:String, marker:IrPosition, value:IrValueId):Void {
		overwriting();
		ownBindingNames();
		bindingIdentities.push(identity);
		bindingNames.push(name);
		var length = bindingsLength;
		if (length + BINDING_STRIDE > capacity(BINDINGS))
			grow(BINDINGS, length + BINDING_STRIDE);
		var at = bindingsAt + length, block = currentBlock();
		store(block, at, INLINE_ANCHOR);
		store(block, at + BINDING_START, marker.toInt());
		store(block, at + BINDING_END, 0);
		store(block, at + BINDING_VALUE, value);
		bindingsLength = length + BINDING_STRIDE;
	}

	/** Whether binding `index` is of a variable of an inlined function (`addInlineBinding`), which has a marker and no scope. */
	public inline function isInlineBinding(index:Int):Bool
		return bindingAnchor(index) == INLINE_ANCHOR;

	/** The position whose inline chain names the frame of inline binding `index`. */
	public inline function inlineBindingMarker(index:Int):IrPosition
		return IrPosition.ofInt(bindingScopeStart(index));

	/** Whether any binding is not an inlined function's (`isInlineBinding`). */
	public function hasSourceBindings():Bool {
		for (index in 0...bindingCount())
			if (!isInlineBinding(index))
				return true;
		return false;
	}

	/** Gives the row another position: one just copied from a callee takes its inline chain. */
	public inline function setRowPosition(row:Int, position:IrPosition):Void {
		editing();
		setRowDataCell(row * ROW_STRIDE + ROW_POS, position.toInt());
	}

	public function removeBinding(index:Int):Void {
		overwriting();
		ownBindingNames();
		bindingIdentities.splice(index, 1);
		bindingNames.splice(index, 1);
		splice(BINDINGS, index << 2, BINDING_STRIDE);
	}

	/**
	 * Where this body's layout is broken, or null: each linked row is in one block and reached once, `previousRow` mirrors
	 * `nextRow`, a terminator only last, operand and int-pool runs inside their pools, a defining row for every linked output and
	 * none for an unlinked one, distinct block ids, no aliases left unswept.
	 */
	public function layoutDifference():Null<String> {
		if (aliases != null && aliases.length > 0)
			return 'aliases are left unswept';
		var totalRows = opcodesLength, totalValues = valueLimit();
		var seen:Array<Bool> = [];
		seen.resize(totalRows);
		var ids:Map<Int, Bool> = [];
		for (block in 0...numBlocks) {
			var bBase = block * BLOCK_STRIDE;
			var id = blocksCell(bBase);
			if (ids.exists(id))
				return 'block $id appears twice';
			ids.set(id, true);
			var row = blocksCell(bBase + BLOCK_FIRST), previous = -1;
			while (row >= 0) {
				if (row >= totalRows)
					return 'block $id links to row $row, past the rows';
				if (seen[row])
					return 'row $row is linked twice (block $id)';
				seen[row] = true;
				var rBase = row * ROW_STRIDE;
				if (rowDataCell(rBase + ROW_PREV) != previous)
					return 'row $row of block $id has previous ${rowDataCell(rBase + ROW_PREV)}, not $previous';
				if (opcode(row).isTerminator() && rowDataCell(rBase + ROW_NEXT) != -1)
					return 'terminator row $row of block $id is not last';
				var range = rowDataCell(rBase + ROW_OPERANDS),
					start = rangeStart(range),
					end = start + rangeCount(range);
				if (start < 0 || end < start || end > operandPoolLength)
					return 'row $row has operands $start...$end outside the pool';
				for (index in start...end)
					if (operandPoolCell(index) < 0 || operandPoolCell(index) >= totalValues
						|| valuesCell(operandPoolCell(index) << 1) < 0)
						return 'row $row reads value ${operandPoolCell(index)}, which the body does not have';
				var out = rowDataCell(rBase);
				if (out >= 0 && (out >= totalValues || valuesCell((out << 1) | 1) != row))
					return 'row $row defines value $out, whose defining row is ${out < totalValues ? valuesCell((out << 1) | 1) : -1}';
				if (opcode(row) == IrOpcode.Phi && rowDataCell(rBase + ROW_AUX) + (end - start) > intsLength)
					return 'phi row $row has predecessors outside the int pool';
				previous = row;
				row = rowDataCell(rBase + ROW_NEXT);
			}
			if (blocksCell(bBase + BLOCK_LAST) != previous)
				return 'block $id ends at row ${blocksCell(bBase + BLOCK_LAST)}, not $previous';
		}
		for (value in 0...totalValues) {
			var row = valuesCell((value << 1) | 1);
			if (row >= 0 && (row >= totalRows || !seen[row] || rowDataCell(row * ROW_STRIDE) != value))
				return 'value $value has defining row $row, which is not linked or defines another value';
		}
		return null;
	}

	/** Reuse the previous immutable signature only when every argument still describes its value in this body. */
	public function decodeArguments(?previous:Array<IrValue>):Array<IrValue> {
		var count = argumentCount();
		if (previous != null && previous.length == count) {
			var index = 0;
			while (index < count) {
				var id = argument(index), old = previous[index];
				if (old.id != id || old.name != valueName(id) || !IrTypeIdentity.same(old.type, valueType(id)))
					break;
				index++;
			}
			if (index == count)
				return previous;
		}
		return [for (index in 0...count) value(argument(index))];
	}
}

/** The rows of a body in layout order, block by block, each block's terminator last (`IrBody.rows`). */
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
@:allow(compiler.ir.IrBody)
class IrBodyTrial {
	var edited = false;
	var edits = 0;
	var rows = 0;
	var operands = 0;
	var wide = 0;
	var ints = 0;
	var floats = 0;
	var strings = 0;
	var nameCount = 0;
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
 * each block, each row's operands by where they end, values, arguments and bindings by id.
 */
class IrBodyColumns {
	/** Keep names indexed by value id without extending the array for trailing temporaries. */
	public static function setName(names:Array<String>, id:Int, name:String):Void {
		if (id < names.length)
			names[id] = name;
		else if (name != "") {
			while (names.length < id)
				names.push("");
			names.push(name);
		}
	}

	public final opcodes:IrByteColumn;
	public final outputs:IrColumn;
	public final auxes:IrColumn;
	public final positions:IrColumn;
	public final operandEnds:IrColumn;
	public final operands:IrColumn;
	public final ints:IrColumn;
	public final floats:Array<Float>;
	public final strings:Array<String>;
	public final blockIds:IrColumn;
	public final blockRows:IrColumn;
	public final valueTypes:IrColumn;
	public final valueNames:Array<String>;
	public final argumentIds:IrColumn;
	public final bindingIdentities:Array<String>;
	public final bindingNames:Array<String>;
	public final bindingAnchors:IrColumn;
	public final bindingStarts:IrColumn;
	public final bindingEnds:IrColumn;
	public final bindingValues:IrColumn;

	public function new(opcodes:IrByteColumn, outputs:IrColumn, auxes:IrColumn, positions:IrColumn,
			operandEnds:IrColumn, operands:IrColumn, ints:IrColumn, floats:Array<Float>, strings:Array<String>,
			blockIds:IrColumn, blockRows:IrColumn, valueTypes:IrColumn, valueNames:Array<String>,
			argumentIds:IrColumn, bindingIdentities:Array<String>, bindingNames:Array<String>,
			bindingAnchors:IrColumn, bindingStarts:IrColumn, bindingEnds:IrColumn, bindingValues:IrColumn) {
		this.opcodes = opcodes;
		this.outputs = outputs;
		this.auxes = auxes;
		this.positions = positions;
		this.operandEnds = operandEnds;
		this.operands = operands;
		this.ints = ints;
		this.floats = floats;
		this.strings = strings;
		this.blockIds = blockIds;
		this.blockRows = blockRows;
		this.valueTypes = valueTypes;
		this.valueNames = valueNames;
		this.argumentIds = argumentIds;
		this.bindingIdentities = bindingIdentities;
		this.bindingNames = bindingNames;
		this.bindingAnchors = bindingAnchors;
		this.bindingStarts = bindingStarts;
		this.bindingEnds = bindingEnds;
		this.bindingValues = bindingValues;
	}
}

/**
 * Scratch for growing bodies, and the blocks edited ones settle in (`IrBody.repackIfGrown`). Each worker keeps blocks by power of
 * two from 64 to 262,144 words: at most 16 in each class up to 16,384 words and four in each larger one (about 10 MiB in total if
 * every class filled with its largest), until `IrBody.releaseEditScratch`. The largest functions grow through the large
 * classes, one after another, so without them each would allocate its blocks again. A body settles only in a block with
 * little to spare, which one of 16 mostly has and one of four often does not. Several bodies can grow before any is packed.
 * Keep the larger blocks in each class and take the smallest that fits, so a small block cannot permanently prevent reuse. A
 * slot owns its block exclusively until a body takes it. Bodies packed for a cache and builder drafts never take a spare.
 */
private class IrEditBlock {
	static inline final PER_SMALL_CLASS = 16;
	static inline final PER_LARGE_CLASS = 4;
	static inline final SMALL_CLASSES = 9;
	static inline final CLASSES = 13;
	static inline final FIRST = 64;

	@:processWide("per-thread spare blocks for IR edits")
	public static final spares = new std.thread.ThreadLocal<Null<Array<IrEditBlock>>>();

	public var words = 0;
	public var block:IrBodyBlock = AtomicSlab.nullSlab();

	function new() {}

	/** The smallest block that fits when taking, or an empty slot or the smallest smaller block when returning. */
	public static function find(words:Int, taking:Bool):Null<IrEditBlock> {
		if (words <= 0 || words > (FIRST << (CLASSES - 1)))
			return null;
		var bins = spares.value;
		if (bins == null) {
			bins = [
				for (_ in 0...SMALL_CLASSES * PER_SMALL_CLASS + (CLASSES - SMALL_CLASSES) * PER_LARGE_CLASS)
					new IrEditBlock()
			];
			spares.value = bins;
		}
		var kind = 0, limit = FIRST;
		while (limit < words) {
			kind++;
			limit <<= 1;
		}
		var small = kind < SMALL_CLASSES,
			start = small ? kind * PER_SMALL_CLASS : SMALL_CLASSES * PER_SMALL_CLASS
				+ (kind - SMALL_CLASSES) * PER_LARGE_CLASS,
			end = start + (small ? PER_SMALL_CLASS : PER_LARGE_CLASS);
		var best:Null<IrEditBlock> = null;
		for (index in start...end) {
			var slot = bins[index];
			if (taking ? slot.words < words : slot.words >= words)
				continue;
			if (best == null || slot.words < best.words)
				best = slot;
		}
		return best;
	}
}
