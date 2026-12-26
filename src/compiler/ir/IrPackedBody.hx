package compiler.ir;

import compiler.ir.IrBody.IrBodyBlock;
import compiler.ir.IrFunction;
import haxe.io.Bytes;

/**
 * A frozen body held packed (`IrFunction.holdPacked`): its block LZ4-compressed, beside the header and the pools it shares with the body it
 * was made from. Before compressing, each row's output, position, operand run and links, and each value's type and defining row,
 * are written as their difference from what the row or value before predicts: a compacted body's rows follow each other, so these
 * differ by little and compress to a fraction of their words. A read decodes a new body each time and keeps nothing, so readers on
 * several threads share no state. Each decode carries the number a query store gave the body (`IrBody.storeNumber`): the store
 * then writes a packed body once, and holds none of its decodes.
 */
@:allow(compiler.ir.IrBody)
class IrPackedBody implements IrBodySource {
	final name:String;
	final kind:IrFunctionKind;
	final result:Int;
	final inlineHint:Bool;
	final retention:IrRetention;
	final nonNullMask:Int;
	final edited:Bool;
	final edits:Int;
	final opcodeSet0:Int;
	final opcodeSet1:Int;
	final opcodeSet2:Int;
	final numBlocks:Int;
	final rowDataLength:Int;
	final operandPoolLength:Int;
	final intsLength:Int;
	final blocksLength:Int;
	final valuesLength:Int;
	final argumentIdsLength:Int;
	final bindingsLength:Int;
	final opcodesLength:Int;

	final floats:Array<Float>;
	final strings:Array<String>;
	final valueNames:Array<String>;
	final bindingIdentities:Array<String>;
	final bindingNames:Array<String>;
	final wideRanges:Array<Int>;

	/** The block as `predict` rewrote it, LZ4-compressed when `compressed`. */
	final columns:Bytes;

	final compressed:Bool;

	/** `IrBody.storeEpoch` and `IrBody.storeNumber` of the body packed, or as the store's table noted them since (`numberedIn`). */
	var storeEpoch:Int;

	var storeNumber:Int;

	/**
	 * `body` packed, or null when it is not a body a packed form can stand for: one not frozen, or whose block another body lends
	 * it, or with room past its columns or aliases left, which only a body being edited has.
	 */
	public static function of(body:IrBody, scratch:portable.Lz4Scratch):Null<IrPackedBody>
		return !body.frozen || body.released || body.lender != null || body.draftOf != null || body.aliases != null
			|| body.hasRoom() ? null : new IrPackedBody(body, scratch);

	function new(body:IrBody, scratch:portable.Lz4Scratch) {
		name = body.name;
		kind = body.kind;
		result = body.result;
		inlineHint = body.inlineHint;
		retention = body.retention;
		nonNullMask = body.nonNullMask;
		edited = body.edited;
		edits = body.edits;
		opcodeSet0 = body.opcodeSet0;
		opcodeSet1 = body.opcodeSet1;
		opcodeSet2 = body.opcodeSet2;
		numBlocks = body.numBlocks;
		rowDataLength = body.rowDataLength;
		operandPoolLength = body.operandPoolLength;
		intsLength = body.intsLength;
		blocksLength = body.blocksLength;
		valuesLength = body.valuesLength;
		argumentIdsLength = body.argumentIdsLength;
		bindingsLength = body.bindingsLength;
		opcodesLength = body.opcodesLength;
		storeEpoch = body.storeEpoch;
		storeNumber = body.storeNumber;
		floats = body.floats;
		strings = body.strings;
		valueNames = body.valueNames;
		bindingIdentities = body.bindingIdentities;
		bindingNames = body.bindingNames;
		wideRanges = body.wideRanges;
		var size = body.length << 2, raw = scratch.raw(size);
		IrBody.copyOut(body.currentBlock(), raw, size);
		predict(IrBody.blockOf(raw), Std.int(rowDataLength / IrBody.ROW_STRIDE), body.valuesAt, valuesLength);
		var transposed = scratch.extra(size);
		portable.Lz4.transpose4(raw, 0, transposed, 0, body.length, true);
		var room = portable.Lz4.maxCompressedSize(size),
			target = scratch.compressed(room),
			made = portable.Lz4.compressInto(transposed, size, target, portable.Lz4.FAST);
		compressed = made > 0 && made < size;
		columns = compressed ? target.sub(0, made) : raw.sub(0, size);
	}

	public function body():IrBody {
		var made = new IrBody(null, name, kind, result, inlineHint, retention, null, null, null, null, nonNullMask,
			this);
		made.frozen = true;
		made.edited = edited;
		made.edits = edits;
		made.storeEpoch = storeEpoch;
		made.storeNumber = storeNumber;
		return made;
	}

	public function numberIn(epoch:Int):Int
		return storeEpoch == epoch ? storeNumber : -1;

	public function numberedIn(epoch:Int, number:Int):Void {
		storeEpoch = epoch;
		storeNumber = number;
	}

	/** Conservative header check against a decoded body, rejecting structural mismatches without decompressing `columns`. */
	public function matchesHeader(other:IrBody):Bool
		return name == other.name
			&& inlineHint == other.inlineHint
			&& retention == other.retention
			&& nonNullMask == other.nonNullMask
			&& result == other.result
			&& numBlocks == other.blockCount()
			&& argumentIdsLength == other.argumentCount()
			&& bindingIdentities.length == other.bindingCount();

	public inline function mayContain(opcode:IrOpcode):Bool
		return (switch opcode.setWord() {
			case 0: opcodeSet0;
			case 1: opcodeSet1;
			default: opcodeSet2;
		}) & opcode.setBit() != 0;

	/** Lays the columns out in a new block of `body` (`IrBody.new`), which has taken the pools, with what they held. */
	function decodeInto(body:IrBody):Void {
		body.opcodeSet0 = opcodeSet0;
		body.opcodeSet1 = opcodeSet1;
		body.opcodeSet2 = opcodeSet2;
		body.numBlocks = numBlocks;
		body.wideRanges = wideRanges;
		body.layOutFull(rowDataLength, operandPoolLength, intsLength, blocksLength, valuesLength, argumentIdsLength,
			bindingsLength, opcodesLength);
		var size = body.length << 2;
		if (size == 0)
			return;
		IrBody.copyIn(body.currentBlock(), columns, compressed, size);
		restore(body, Std.int(rowDataLength / IrBody.ROW_STRIDE));
	}

	/** Rewrites the words of a block laid out in `raw` as their difference from what `restore` predicts them to be. */
	static function predict(raw:IrBodyBlock, rows:Int, valuesAt:Int, values:Int):Void {
		inline function get(word:Int):Int
			return IrBody.load(raw, word);
		inline function set(word:Int, value:Int):Void
			IrBody.store(raw, word, value);
		var row = rows;
		while (row-- > 0) {
			var at = row * IrBody.ROW_STRIDE;
			if (row > 0) {
				var before = at - IrBody.ROW_STRIDE;
				set(at + IrBody.ROW_OUTPUT, get(at + IrBody.ROW_OUTPUT) - get(before + IrBody.ROW_OUTPUT));
				set(at + IrBody.ROW_POS, get(at + IrBody.ROW_POS) - get(before + IrBody.ROW_POS));
				set(at + IrBody.ROW_OPERANDS, get(at + IrBody.ROW_OPERANDS) - get(before + IrBody.ROW_OPERANDS));
			}
			set(at + IrBody.ROW_PREV, get(at + IrBody.ROW_PREV) - (row - 1));
			set(at + IrBody.ROW_NEXT, get(at + IrBody.ROW_NEXT) - (row + 1));
		}
		var index = values;
		while (index-- > IrBody.VALUE_STRIDE)
			set(valuesAt + index, get(valuesAt + index) - get(valuesAt + index - IrBody.VALUE_STRIDE));
	}

	/** Undoes `predict` on `body`'s block: each row, and each value, from the one before it. */
	static function restore(body:IrBody, rows:Int):Void {
		var block = body.currentBlock();
		for (row in 0...rows) {
			var at = row * IrBody.ROW_STRIDE;
			if (row > 0) {
				var before = at - IrBody.ROW_STRIDE;
				IrBody.store(block, at + IrBody.ROW_OUTPUT,
					IrBody.load(block, at + IrBody.ROW_OUTPUT) + IrBody.load(block, before + IrBody.ROW_OUTPUT));
				IrBody.store(block, at + IrBody.ROW_POS,
					IrBody.load(block, at + IrBody.ROW_POS) + IrBody.load(block, before + IrBody.ROW_POS));
				IrBody.store(block, at + IrBody.ROW_OPERANDS,
					IrBody.load(block, at + IrBody.ROW_OPERANDS) + IrBody.load(block, before + IrBody.ROW_OPERANDS));
			}
			IrBody.store(block, at + IrBody.ROW_PREV, IrBody.load(block, at + IrBody.ROW_PREV) + row - 1);
			IrBody.store(block, at + IrBody.ROW_NEXT, IrBody.load(block, at + IrBody.ROW_NEXT) + row + 1);
		}
		var valuesAt = body.valuesAt;
		for (index in IrBody.VALUE_STRIDE...body.valuesLength)
			IrBody.store(block, valuesAt + index,
				IrBody.load(block, valuesAt + index) + IrBody.load(block, valuesAt + index - IrBody.VALUE_STRIDE));
	}
}
