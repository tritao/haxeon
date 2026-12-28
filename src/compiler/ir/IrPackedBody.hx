package compiler.ir;

import compiler.ir.IrBody.IrBodyBlock;
import compiler.ir.IrFunction;
import haxe.io.Bytes;

/**
 * A frozen body held packed (`IrFunction.holdPacked`): its block LZ4-compressed, beside the header and the pools it shares with the body it
 * was made from. Before compressing, the words are put in the order of their fields (`writeColumns`), every row's output, then every row's
 * operands and so on, each as its difference from what the row, block or value before predicts: a compacted body's rows follow each
 * other, so these differ by little and compress to a fraction of their words. What the rest of the body says is left out: the links
 * of rows in block order, and the row that defines each value. A read decodes a new body each time and keeps nothing, so readers on
 * several threads share no state. Each decode carries the number a query store gave the body (`IrBody.storeNumber`): the store
 * then writes a packed body once, and holds none of its decodes.
 *
 * What the stages made of one function differs little from one stage to the next, so the forms a build made of a function are
 * packed together (`packAll`): their blocks one after the other in one LZ4 block, each form after the first mostly a match of the
 * one before. A form holds the bytes its group shares and where its own words lie in them; a decode expands the whole group into
 * a buffer of its thread, which the next form of the group read there takes its words from. Their names are packed apart, together
 * too (`IrPackedStrings`): most readers of a form ask for none.
 */
@:allow(compiler.ir.IrBody)
class IrPackedBody implements IrBodySource {
	static inline final FLAG_COMPRESSED_COLUMNS = 1;
	static inline final FLAG_HAS_STRINGS = 2;
	static inline final FLAG_HAS_VALUE_NAMES = 4;
	static inline final FLAG_HAS_BINDINGS = 8;
	static inline final FLAG_VALUE0_IS_THIS = 16;
	static inline final FLAG_VALUE0_NAMED = 32;
	static inline final STRING_FLAGS_MASK = FLAG_HAS_STRINGS | FLAG_HAS_VALUE_NAMES | FLAG_HAS_BINDINGS
		| FLAG_VALUE0_IS_THIS | FLAG_VALUE0_NAMED;
	static inline final FLAG_INLINE_HINT = 64;
	static inline final FLAG_EDITED = 128;

	/** Where `flags` holds the body's `IrRetention`, in 4 bits, and above it how many words `columns` holds expanded. */
	static inline final RETENTION_SHIFT = 8;

	static inline final RETENTION_MASK = 0xF;

	static inline final GROUP_WORDS_SHIFT = 12;

	/** The words from which a body stays as it is: more than `flags` can count. */
	static inline final MOST_WORDS = 1 << 20;

	/**
	 * The most words the forms packed together lay out before another group is started. A signature edit reads most forms of the large
	 * functions once each, and a decode of one form expands them all: at 32768 words those edits took 2 to 4% longer.
	 */
	static inline final GROUP_WORDS = 4096;

	@:processWide("per-thread 2-slot decode cache and LZ4 scratch buffers for packed IR string pools")
	static final decodeCache = new sys.thread.Tls<Null<IrPackedStringCache>>();

	@:processWide("the columns of a form until its group is packed")
	static final NO_COLUMNS = Bytes.alloc(0);

	final name:String;
	final kind:IrFunctionKind;
	final result:Int;
	final nonNullMask:Int;
	final opcodeSet0:Int;
	final opcodeSet1:Int;
	final opcodeSet2:Int;
	final numBlocks:Int;
	final operandPoolLength:Int;
	final intsLength:Int;
	final blocksLength:Int;
	final valuesLength:Int;
	final argumentIdsLength:Int;
	final bindingsLength:Int;

	/** How many rows the body has: as many opcodes, and `IrBody.ROW_STRIDE` words of row data for each. */
	final rows:Int;

	/** The pools of floats and of overflow operand ranges, null when the body has neither, as nearly every body. */
	final pools:Null<IrPackedPools>;

	/**
	 * `strings`, sparse `valueNames`, `bindingIdentities`, and `bindingNames` as one run of UTF-8 text at `stringsAt` in the text of
	 * the forms packed together, or null when all four pools are empty. Indexed lazily on demand into a per-thread 2-slot cache so
	 * passes that never read names allocate nothing and equality checks allocate zero `String`s.
	 */
	var strings:Null<IrPackedStrings>;

	/**
	 * The blocks of the forms packed together as `predict` rewrote them, one after the other, LZ4-compressed when
	 * `FLAG_COMPRESSED_COLUMNS` is set in `flags`: the same object in each of the forms.
	 */
	var columns:Bytes;

	var stringsAt = 0;

	/**
	 * The words of `columns`, expanded, the body's opcodes and its other words start at (`placeOf`), and whether they hold its links and
	 * defining rows (`predictable`).
	 */
	var place = 0;

	/** The bits `place` has for where the other words start: only forms in a group of several, of `GROUP_WORDS`, start past its first. */
	static inline final PLACE_BITS = 14;

	static inline function placeOf(opcodes:Int, words:Int, whole:Bool):Int
		return (opcodes << PLACE_BITS | words) << 1 | (whole ? 1 : 0);

	var flags:Int;

	/** `IrBody.storeEpoch` and `IrBody.storeNumber` of the body packed, or as the store's table noted them since (`numberedIn`). */
	var storeEpoch:Int;

	var storeNumber:Int;

	/**
	 * `body` packed, or null when it is not a body a packed form can stand for: one not frozen, or whose block another body lends
	 * it, or with room past its columns or aliases left, which only a body being edited has.
	 */
	public static function of(body:IrBody, scratch:compiler.core.Lz4Scratch):Null<IrPackedBody> {
		if (!packable(body))
			return null;
		var forms:Array<Null<IrPackedBody>> = [null];
		packGroup([body], [0], 0, 1, forms, scratch);
		return forms[0];
	}

	static function packable(body:IrBody):Bool
		return body.length < MOST_WORDS && body.frozen && !body.released && body.lender == null && body.draftOf == null
			&& body.aliases == null
			&& !body.hasRoom();

	/**
	 * The packed form of each of `bodies`, null for one that has none (`of`), those with the same key in `keys` (the function they
	 * are forms of) packed together, on `threads` threads. The bodies are only read.
	 */
	public static function packAll(bodies:Array<Null<IrBody>>, keys:Array<Int>,
			threads:Int):Array<Null<IrPackedBody>> {
		var forms:Array<Null<IrPackedBody>> = [],
			order:Array<Int> = [],
			present:Array<IrBody> = [],
			places:Array<Int> = [];
		forms.resize(bodies.length);
		// The bodies by key, each key's in the order they came: a chain of places by key, walked from its first.
		var firsts = new haxe.ds.IntMap<Int>(),
			lasts = new haxe.ds.IntMap<Int>(),
			next:Array<Int> = [],
			heads:Array<Int> = [];
		for (index in 0...bodies.length) {
			var body = bodies[index];
			if (body == null || !packable(body))
				continue;
			var place = present.length, key = keys[index], last = lasts.get(key);
			present.push(body);
			places.push(index);
			next.push(-1);
			if (last == null) {
				firsts.set(key, place);
				heads.push(place);
			} else
				next[last] = place;
			lasts.set(key, place);
		}
		var starts:Array<Int> = [];
		for (head in heads) {
			var place = head, words = 0;
			starts.push(order.length);
			while (place >= 0) {
				var length = present[place].length;
				if (words > 0 && words + length > GROUP_WORDS) {
					starts.push(order.length);
					words = 0;
				}
				words += length;
				order.push(place);
				place = next[place];
			}
		}
		var made:Array<Null<IrPackedBody>> = [];
		made.resize(present.length);
		compiler.core.Parallel.forEachWith(starts.length, threads, () -> new compiler.core.Lz4Scratch(),
			(group, scratch) -> packGroup(present, order, starts[group],
			group + 1 < starts.length ? starts[group + 1] : order.length, made, scratch));
		for (place in 0...made.length)
			forms[places[place]] = made[place];
		return forms;
	}

	/** Packs the bodies `order` names from `start` to `end` together, each form at its body's place in `forms`. */
	static function packGroup(bodies:Array<IrBody>, order:Array<Int>, start:Int, end:Int,
			forms:Array<Null<IrPackedBody>>, scratch:compiler.core.Lz4Scratch):Void {
		var most = 0, opcodeWords = 0;
		for (index in start...end) {
			var body = bodies[order[index]];
			most += body.length;
			opcodeWords += body.length - body.opcodesAt;
		}
		// Every form's opcodes as they are, then every form's other words, so the group expands in one pass (`expanded`).
		var opcodes = 0,
			words = opcodeWords,
			alone = end - start == 1,
			before:Null<IrPackedBody> = null,
			group:Array<IrPackedBody> = [],
			text = new IrPackedText(),
			raw = scratch.raw(most << 2);
		for (index in start...end) {
			var body = bodies[order[index]],
				form = new IrPackedBody(body, before, text),
				whole = !predictable(body);
			form.place = alone ? (whole ? 1 : 0) : placeOf(opcodes, words, whole);
			words = writeColumns(body, whole, raw, opcodes, words);
			opcodes += body.length - body.opcodesAt;
			forms[order[index]] = form;
			group.push(form);
			before = form;
		}
		text.pack(scratch);
		var size = words << 2, prefix = opcodeWords << 2, planes = scratch.extra(size);
		if (prefix > 0)
			IrBody.copyBytes(IrBody.blockOf(planes), 0, IrBody.blockOf(raw), 0, prefix);
		std.compression.Lz4Block.transpose4(raw, prefix, planes, prefix, words - opcodeWords, true);
		var room = std.compression.Lz4Block.maxCompressedSize(size),
			target = scratch.compressed(room + 4),
			made = std.compression.Lz4Block.compressInto(planes, size, target, std.compression.Lz4Block.COMPACT);
		var compressed = made > 0 && made + 4 < size, columns:Bytes;
		if (compressed) {
			target.setInt32(made, opcodeWords);
			columns = target.sub(0, made + 4);
		} else
			columns = raw.sub(0, size);
		for (form in group) {
			form.columns = columns;
			form.flags |= words << GROUP_WORDS_SHIFT | (compressed ? FLAG_COMPRESSED_COLUMNS : 0);
		}
	}

	/** Releases this thread's decoded string-pool cache and LZ4 decompression scratch buffers. */
	public static function releaseDecodeScratch():Void
		decodeCache.value = null;

	/**
	 * The form of `body` but for its columns, its names put into `text`, unless they are those of `before`, the form packed before
	 * it, or a body decoded from a form and not renamed since has them there.
	 */
	function new(body:IrBody, before:Null<IrPackedBody>, text:IrPackedText) {
		name = body.name;
		kind = body.kind;
		result = body.result;
		nonNullMask = body.nonNullMask;
		opcodeSet0 = body.opcodeSet0;
		opcodeSet1 = body.opcodeSet1;
		opcodeSet2 = body.opcodeSet2;
		numBlocks = body.numBlocks;
		operandPoolLength = body.operandPoolLength;
		intsLength = body.intsLength;
		blocksLength = body.blocksLength;
		valuesLength = body.valuesLength;
		argumentIdsLength = body.argumentIdsLength;
		bindingsLength = body.bindingsLength;
		rows = body.opcodesLength;
		if (body.rowDataLength != rows * IrBody.ROW_STRIDE)
			throw new compiler.core.InternalError('IR body $name has $rows opcodes and ${body.rowDataLength} words of rows');
		storeEpoch = body.storeEpoch;
		storeNumber = body.storeNumber;
		pools = body.floats.length == 0 && body.wideRanges.length == 0 ? null
			: new IrPackedPools(body.floats, body.wideRanges);
		columns = NO_COLUMNS;
		var kept = (body.inlineHint ? FLAG_INLINE_HINT : 0) | (body.edited ? FLAG_EDITED : 0)
			| ((body.retention:Int) << RETENTION_SHIFT);
		var src = body.packedPools;
		if (src != null && canReusePackedStrings(body, src)) {
			strings = src.strings;
			stringsAt = src.stringsAt;
			flags = kept | (src.flags & STRING_FLAGS_MASK);
		} else {
			var from = text.length,
				stringFlags = writeStrings(body.stringsForPack(), body.valueNamesForPack(),
					body.bindingIdentitiesForPack(),
					body.bindingNamesForPack(), text);
			strings = stringFlags == 0 ? null : text.strings;
			stringsAt = from;
			if (before != null && before.strings == strings && text.takeBackRepeated(before.stringsAt, from))
				stringsAt = before.stringsAt;
			flags = kept | stringFlags;
		}
	}

	static function canReusePackedStrings(body:IrBody, src:IrPackedBody):Bool {
		var mask = body.packedPoolMask, srcMask = src.packedPoolMask();
		return mask == srcMask
			&& ((mask & IrBody.STRING_POOL) != 0 || body.strings.length == 0)
			&& ((mask & IrBody.VALUE_NAME_POOL) != 0 || body.valueNames.length == 0)
			&& ((mask & IrBody.BINDING_POOLS) != 0 || body.bindingIdentities.length == 0);
	}

	inline function packedPoolMask():Int {
		var mask = 0;
		if ((flags & FLAG_HAS_STRINGS) != 0)
			mask |= IrBody.STRING_POOL;
		if ((flags & FLAG_HAS_VALUE_NAMES) != 0)
			mask |= IrBody.VALUE_NAME_POOL;
		if ((flags & FLAG_HAS_BINDINGS) != 0)
			mask |= IrBody.BINDING_POOLS;
		return mask;
	}

	inline function inlineHint():Bool
		return (flags & FLAG_INLINE_HINT) != 0;

	inline function retention():IrRetention
		return flags >> RETENTION_SHIFT & RETENTION_MASK;

	/** How many words `columns` holds expanded. */
	inline function groupWords():Int
		return flags >>> GROUP_WORDS_SHIFT;

	public function body():IrBody {
		var made = new IrBody(null, name, kind, result, inlineHint(), retention(), null, null, null, null,
			nonNullMask, this);
		made.frozen = true;
		made.edited = (flags & FLAG_EDITED) != 0;
		made.storeEpoch = storeEpoch;
		made.storeNumber = storeNumber;
		return made;
	}

	function floatPool():Array<Float> {
		var held = pools;
		return held == null ? IrBody.EMPTY_FLOATS : held.floats;
	}

	public function numberIn(epoch:Int):Int
		return storeEpoch == epoch ? storeNumber : -1;

	public function numberedIn(epoch:Int, number:Int):Void {
		storeEpoch = epoch;
		storeNumber = number;
	}

	/** Whether `other` has its names in the same place of the same text. */
	public inline function sharesPackedStrings(other:IrPackedBody):Bool
		return strings == other.strings && stringsAt == other.stringsAt;

	/** Conservative header check against a decoded body, rejecting structural mismatches without decompressing `columns`. */
	public function matchesHeader(other:IrBody):Bool
		return name == other.name
			&& inlineHint() == other.inlineHint
			&& retention() == other.retention
			&& nonNullMask == other.nonNullMask
			&& result == other.result
			&& numBlocks == other.blockCount()
			&& argumentIdsLength == other.argumentCount()
			&& (bindingsLength >> 2) == other.bindingCount();

	public inline function mayContain(opcode:IrOpcode):Bool
		return (switch opcode.setWord() {
			case 0: opcodeSet0;
			case 1: opcodeSet1;
			default: opcodeSet2;
		}) & opcode.setBit() != 0;

	/** Lays the columns out in a new block of `body` (`IrBody.new`), which has taken the pools, with what they held. */
	function decodeInto(body:IrBody):Void {
		var mask = packedPoolMask();
		if (mask != 0) {
			body.packedPools = this;
			body.packedPoolMask = mask;
		}
		body.opcodeSet0 = opcodeSet0;
		body.opcodeSet1 = opcodeSet1;
		body.opcodeSet2 = opcodeSet2;
		body.numBlocks = numBlocks;
		if (pools != null)
			body.wideRanges = pools.wideRanges;
		body.layOutFull(rows * IrBody.ROW_STRIDE, operandPoolLength, intsLength, blocksLength, valuesLength,
			argumentIdsLength, bindingsLength, rows);
		if (body.length > 0)
			readColumns(body);
	}

	/**
	 * The words `columns` holds, in this thread's buffer until it expands another group: the opcodes of its forms, then their other
	 * words. A compressed group has those in 4 byte planes (`Lz4.transpose4`), and after it how many words of opcodes there are.
	 */
	function expanded():Bytes {
		if ((flags & FLAG_COMPRESSED_COLUMNS) == 0)
			return columns;
		var cache = threadCache();
		if (cache.group != columns) {
			var words = groupWords(),
				size = words << 2,
				packed = columns.length - 4,
				opcodeWords = columns.getInt32(packed);
			// No group until this one is expanded whole.
			cache.group = null;
			#if haxeon
			if (cache.groupBytes.length < size)
				cache.groupBytes = Bytes.alloc(size + (size >> 2));
			std.compression.Lz4Block.decompressTranspose4To(columns, 0, packed, cache.groupBytes.getData(),
				opcodeWords << 2,
				words - opcodeWords, true);
			#else
			cache.groupBytes = std.compression.Lz4Block.decompressTranspose4(columns, 0, packed, opcodeWords << 2,
				words - opcodeWords,
				true);
			#end
			cache.group = columns;
		}
		return cache.groupBytes;
	}

	inline function hasStrings():Bool
		return (flags & FLAG_HAS_STRINGS) != 0;

	inline function isThisValue(id:Int):Bool
		return id == 0 ? (flags & FLAG_VALUE0_IS_THIS) != 0 : valueNameEquals(id, "this");

	function stringAt(index:Int):String {
		var slot = indexedStrings();
		var len = slot.stringLen[index];
		return len == 0 ? "" : slot.rawBytes().getString(slot.stringPos[index], len);
	}

	function stringEquals(index:Int, expected:String):Bool {
		var slot = indexedStrings();
		return utf8Equals(slot.rawBytes(), slot.stringPos[index], slot.stringLen[index], expected);
	}

	function stringEqualsPacked(index:Int, other:IrPackedBody, otherIndex:Int):Bool {
		if (this == other && index == otherIndex)
			return true;
		var leftSlot = indexedStrings(), rightSlot = other.indexedStrings();
		return bytesEqual(leftSlot.rawBytes(), leftSlot.stringPos[index], leftSlot.stringLen[index],
			rightSlot.rawBytes(), rightSlot.stringPos[otherIndex], rightSlot.stringLen[otherIndex]);
	}

	function stringCount():Int
		return (flags & FLAG_HAS_STRINGS) == 0 ? 0 : indexedStrings().stringPos.length;

	function valueNameAt(id:Int):String {
		if ((flags & FLAG_HAS_VALUE_NAMES) == 0)
			return "";
		if (id == 0) {
			if ((flags & FLAG_VALUE0_IS_THIS) != 0)
				return "this";
			if ((flags & FLAG_VALUE0_NAMED) == 0)
				return "";
		}
		var slot = indexedValueNames(), k = slot.findValueName(id);
		if (k < 0)
			return "";
		var len = slot.valueNameLen[k];
		return len == 0 ? "" : slot.rawBytes().getString(slot.valueNamePos[k], len);
	}

	function valueNameEquals(id:Int, expected:String):Bool {
		if ((flags & FLAG_HAS_VALUE_NAMES) == 0)
			return expected == "";
		if (id == 0) {
			if ((flags & FLAG_VALUE0_IS_THIS) != 0)
				return expected == "this";
			if ((flags & FLAG_VALUE0_NAMED) == 0)
				return expected == "";
		}
		var slot = indexedValueNames(), k = slot.findValueName(id);
		if (k < 0)
			return expected == "";
		return utf8Equals(slot.rawBytes(), slot.valueNamePos[k], slot.valueNameLen[k], expected);
	}

	function valueNameEqualsPacked(id:Int, other:IrPackedBody, otherId:Int):Bool {
		if (this == other && id == otherId)
			return true;
		var leftHas = (flags & FLAG_HAS_VALUE_NAMES) != 0,
			rightHas = (other.flags & FLAG_HAS_VALUE_NAMES) != 0;
		if (!leftHas && !rightHas)
			return true;
		if (id == 0 && otherId == 0) {
			var leftNamed = (flags & FLAG_VALUE0_NAMED) != 0,
				rightNamed = (other.flags & FLAG_VALUE0_NAMED) != 0;
			if (!leftNamed && !rightNamed)
				return true;
			if (leftNamed != rightNamed)
				return false;
			if ((flags & FLAG_VALUE0_IS_THIS) != 0 && (other.flags & FLAG_VALUE0_IS_THIS) != 0)
				return true;
		}
		var leftSlot = leftHas ? indexedValueNames() : null,
			rightSlot = rightHas ? other.indexedValueNames() : null;
		var lk = leftSlot == null ? -1 : leftSlot.findValueName(id),
			rk = rightSlot == null ? -1 : rightSlot.findValueName(otherId);
		if (lk < 0 && rk < 0)
			return true;
		if (lk < 0 || rk < 0 || leftSlot == null || rightSlot == null)
			return false;
		return bytesEqual(leftSlot.rawBytes(), leftSlot.valueNamePos[lk], leftSlot.valueNameLen[lk],
			rightSlot.rawBytes(), rightSlot.valueNamePos[rk], rightSlot.valueNameLen[rk]);
	}

	function valueNameLength():Int
		return (flags & FLAG_HAS_VALUE_NAMES) == 0 ? 0 : indexedValueNames().valueNameLength;

	function bindingIdentityAt(index:Int):String {
		var slot = indexedBindings(), len = slot.bindingIdLen[index];
		return len == 0 ? "" : slot.rawBytes().getString(slot.bindingIdPos[index], len);
	}

	function bindingNameAt(index:Int):String {
		var slot = indexedBindings(), len = slot.bindingNameLen[index];
		return len == 0 ? "" : slot.rawBytes().getString(slot.bindingNamePos[index], len);
	}

	function bindingIdentityEquals(index:Int, expected:String):Bool {
		var slot = indexedBindings();
		return utf8Equals(slot.rawBytes(), slot.bindingIdPos[index], slot.bindingIdLen[index], expected);
	}

	function bindingNameEquals(index:Int, expected:String):Bool {
		var slot = indexedBindings();
		return utf8Equals(slot.rawBytes(), slot.bindingNamePos[index], slot.bindingNameLen[index], expected);
	}

	function bindingIdentityEqualsPacked(index:Int, other:IrPackedBody, otherIndex:Int):Bool {
		if (this == other && index == otherIndex)
			return true;
		var leftSlot = indexedBindings(), rightSlot = other.indexedBindings();
		return bytesEqual(leftSlot.rawBytes(), leftSlot.bindingIdPos[index], leftSlot.bindingIdLen[index],
			rightSlot.rawBytes(), rightSlot.bindingIdPos[otherIndex], rightSlot.bindingIdLen[otherIndex]);
	}

	function bindingNameEqualsPacked(index:Int, other:IrPackedBody, otherIndex:Int):Bool {
		if (this == other && index == otherIndex)
			return true;
		var leftSlot = indexedBindings(), rightSlot = other.indexedBindings();
		return bytesEqual(leftSlot.rawBytes(), leftSlot.bindingNamePos[index], leftSlot.bindingNameLen[index],
			rightSlot.rawBytes(), rightSlot.bindingNamePos[otherIndex], rightSlot.bindingNameLen[otherIndex]);
	}

	function copyStrings():Array<String> {
		if ((flags & FLAG_HAS_STRINGS) == 0)
			return [];
		var slot = indexedStrings(), raw = slot.rawBytes(), count = slot.stringPos.length;
		return [for (i in 0...count) {
			var len = slot.stringLen[i];
			len == 0 ? "" : raw.getString(slot.stringPos[i], len);
		}];
	}

	function copyValueNames():Array<String> {
		if ((flags & FLAG_HAS_VALUE_NAMES) == 0)
			return [];
		var slot = indexedValueNames(), raw = slot.rawBytes(), total = slot.valueNameLength;
		if (total == 0)
			return [];
		var list = [for (_ in 0...total) ""];
		for (k in 0...slot.valueNameIdx.length) {
			var len = slot.valueNameLen[k];
			if (len > 0)
				list[slot.valueNameIdx[k]] = raw.getString(slot.valueNamePos[k], len);
		}
		return list;
	}

	function copyBindingIdentities():Array<String> {
		if ((flags & FLAG_HAS_BINDINGS) == 0)
			return [];
		var slot = indexedBindings(), raw = slot.rawBytes(), count = slot.bindingIdPos.length;
		return [for (i in 0...count) {
			var len = slot.bindingIdLen[i];
			len == 0 ? "" : raw.getString(slot.bindingIdPos[i], len);
		}];
	}

	function copyBindingNames():Array<String> {
		if ((flags & FLAG_HAS_BINDINGS) == 0)
			return [];
		var slot = indexedBindings(), raw = slot.rawBytes(), count = slot.bindingNamePos.length;
		return [for (i in 0...count) {
			var len = slot.bindingNameLen[i];
			len == 0 ? "" : raw.getString(slot.bindingNamePos[i], len);
		}];
	}

	function decodedStrings():Array<String>
		return (flags & FLAG_HAS_STRINGS) == 0 ? IrBody.EMPTY_STRINGS : copyStrings();

	function decodedValueNames():Array<String>
		return (flags & FLAG_HAS_VALUE_NAMES) == 0 ? IrBody.EMPTY_STRINGS : copyValueNames();

	function decodedBindingIdentities():Array<String>
		return (flags & FLAG_HAS_BINDINGS) == 0 ? IrBody.EMPTY_STRINGS : copyBindingIdentities();

	function decodedBindingNames():Array<String>
		return (flags & FLAG_HAS_BINDINGS) == 0 ? IrBody.EMPTY_STRINGS : copyBindingNames();

	static function utf8Equals(raw:Bytes, pos:Int, len:Int, expected:String):Bool {
		var slen = expected.length;
		if (len < slen)
			return false;
		if (len == slen) {
			for (i in 0...len) {
				var b = raw.get(pos + i);
				if (b >= 0x80)
					return raw.getString(pos, len) == expected;
				if (b != StringTools.fastCodeAt(expected, i))
					return false;
			}
			return true;
		}
		for (i in 0...len)
			if (raw.get(pos + i) >= 0x80)
				return raw.getString(pos, len) == expected;
		return false;
	}

	static function bytesEqual(a:Bytes, aPos:Int, aLen:Int, b:Bytes, bPos:Int, bLen:Int):Bool {
		if (aLen != bLen)
			return false;
		for (i in 0...aLen)
			if (a.get(aPos + i) != b.get(bPos + i))
				return false;
		return true;
	}

	static function threadCache():IrPackedStringCache {
		var cache = decodeCache.value;
		if (cache == null) {
			cache = new IrPackedStringCache();
			decodeCache.value = cache;
		}
		return cache;
	}

	function slotForRead():IrPackedStringSlot {
		var slot = threadCache().slotFor(this);
		if (slot.raw == null)
			slot.loadRaw(strings, stringsAt);
		return slot;
	}

	function indexedStrings():IrPackedStringSlot {
		var slot = slotForRead();
		if (!slot.stringsIndexed)
			slot.indexStrings();
		return slot;
	}

	function indexedValueNames():IrPackedStringSlot {
		var slot = slotForRead();
		if (!slot.valueNamesIndexed)
			slot.indexValueNames();
		return slot;
	}

	function indexedBindings():IrPackedStringSlot {
		var slot = slotForRead();
		if (!slot.bindingsIndexed)
			slot.indexBindings();
		return slot;
	}

	static inline function varintSize(value:Int):Int
		return value < 0x80 ? 1 : value < 0x4000 ? 2 : value < 0x200000 ? 3 : value < 0x10000000 ? 4 : 5;

	static inline function writeVarint(target:Bytes, pos:Int, value:Int):Int {
		var v = value;
		while (v >= 0x80) {
			target.set(pos++, (v & 0x7F) | 0x80);
			v >>>= 7;
		}
		target.set(pos++, v);
		return pos;
	}

	static inline function utf8Length(value:String):Int {
		#if haxeon
		return value.byteLength();
		#else
		return Bytes.ofString(value).length;
		#end
	}

	static inline function writeUtf8(target:Bytes, pos:Int, value:String, length:Int):Void {
		if (length == 0)
			return;
		#if haxeon
		Bytes.setString(target, pos, value);
		#else
		target.blit(pos, Bytes.ofString(value), 0, length);
		#end
	}

	/**
	 * Writes `strings`, sparse `valueNames`, `bindingIdentities`, and `bindingNames` at the end of `text`; gives the flags that say
	 * which there are, 0 and nothing written when all four pools are empty.
	 */
	static function writeStrings(strings:Array<String>, valueNames:Array<String>, bindingIdentities:Array<String>,
			bindingNames:Array<String>, text:IrPackedText):Int {
		var stringCount = strings.length,
			bindingCount = bindingIdentities.length;
		var namedCount = 0, lastNamed = -1;
		for (i in 0...valueNames.length)
			if (valueNames[i] != "") {
				namedCount++;
				lastNamed = i;
			}
		var valueNameLen = lastNamed + 1;
		if (stringCount == 0 && namedCount == 0 && bindingCount == 0)
			return 0;

		var stringFlags = 0;
		if (stringCount > 0)
			stringFlags |= FLAG_HAS_STRINGS;
		if (namedCount > 0) {
			stringFlags |= FLAG_HAS_VALUE_NAMES;
			var v0 = valueNames[0];
			if (v0 != "") {
				stringFlags |= FLAG_VALUE0_NAMED;
				if (v0 == "this")
					stringFlags |= FLAG_VALUE0_IS_THIS;
			}
		}
		if (bindingCount > 0)
			stringFlags |= FLAG_HAS_BINDINGS;

		var stringsBytes = varintSize(stringCount);
		for (i in 0...stringCount) {
			var len = utf8Length(strings[i]);
			stringsBytes += varintSize(len) + len;
		}
		var valueNamesBytes = varintSize(valueNameLen) + varintSize(namedCount);
		var prev = 0;
		for (i in 0...valueNameLen) {
			var name = valueNames[i];
			if (name != "") {
				var len = utf8Length(name);
				valueNamesBytes += varintSize(i - prev) + varintSize(len) + len;
				prev = i + 1;
			}
		}
		var bindingsBytes = varintSize(bindingCount);
		for (i in 0...bindingCount) {
			var idLen = utf8Length(bindingIdentities[i]),
				nameLen = utf8Length(bindingNames[i]);
			bindingsBytes += varintSize(idLen) + idLen + varintSize(nameLen) + nameLen;
		}
		var valueNamesOffset = stringsBytes,
			bindingsOffset = stringsBytes + valueNamesBytes;
		var size = varintSize(valueNamesOffset) + varintSize(bindingsOffset) + bindingsOffset + bindingsBytes;

		var pos = text.length, buf = text.room(size);
		pos = writeVarint(buf, pos, valueNamesOffset);
		pos = writeVarint(buf, pos, bindingsOffset);
		pos = writeVarint(buf, pos, stringCount);
		for (i in 0...stringCount) {
			var s = strings[i], len = utf8Length(s);
			pos = writeVarint(buf, pos, len);
			writeUtf8(buf, pos, s, len);
			pos += len;
		}
		pos = writeVarint(buf, pos, valueNameLen);
		pos = writeVarint(buf, pos, namedCount);
		prev = 0;
		for (i in 0...valueNameLen) {
			var name = valueNames[i];
			if (name != "") {
				var len = utf8Length(name);
				pos = writeVarint(buf, pos, i - prev);
				pos = writeVarint(buf, pos, len);
				writeUtf8(buf, pos, name, len);
				pos += len;
				prev = i + 1;
			}
		}
		pos = writeVarint(buf, pos, bindingCount);
		for (i in 0...bindingCount) {
			var id = bindingIdentities[i], idLen = utf8Length(id);
			pos = writeVarint(buf, pos, idLen);
			writeUtf8(buf, pos, id, idLen);
			pos += idLen;
			var name = bindingNames[i], nameLen = utf8Length(name);
			pos = writeVarint(buf, pos, nameLen);
			writeUtf8(buf, pos, name, nameLen);
			pos += nameLen;
		}
		return stringFlags;
	}

	/**
	 * Whether `body`'s rows lie in the order of its blocks, each linked to the row before and after it in its block, and each value's
	 * defining row is the first that outputs it: then a packed form leaves the links and the defining rows out.
	 */
	static function predictable(body:IrBody):Bool {
		var block = body.currentBlock(),
			rows = body.opcodesLength,
			next = 0,
			at = body.blocksAt,
			end = at + body.blocksLength;
		while (at < end) {
			var first = IrBody.load(block, at + IrBody.BLOCK_FIRST), last = IrBody.load(block, at + IrBody.BLOCK_LAST);
			if (first >= 0) {
				if (first != next || last < first || last >= rows)
					return false;
				for (row in first...last + 1) {
					var word = row * IrBody.ROW_STRIDE;
					if (IrBody.load(block, word + IrBody.ROW_PREV) != (row == first ? -1 : row - 1)
						|| IrBody.load(block, word + IrBody.ROW_NEXT) != (row == last ? -1 : row + 1))
						return false;
				}
				next = last + 1;
			}
			at += IrBody.BLOCK_STRIDE;
		}
		if (next != rows)
			return false;
		// A value no row outputs has none, and the first row that outputs one is its own: so as many values have a row as there are
		// first outputs.
		var values = body.valuesLength >> 1, valuesAt = body.valuesAt, defined = 0;
		for (value in 0...values) {
			var row = IrBody.load(block, valuesAt + value * IrBody.VALUE_STRIDE + IrBody.VALUE_ROW);
			if (row < -1 || row >= rows || (row >= 0
				&& IrBody.load(block, row * IrBody.ROW_STRIDE + IrBody.ROW_OUTPUT) != value))
				return false;
			if (row >= 0)
				defined++;
		}
		for (row in 0...rows) {
			var output = IrBody.load(block, row * IrBody.ROW_STRIDE + IrBody.ROW_OUTPUT);
			if (output >= values)
				return false;
			if (output >= 0) {
				var by = IrBody.load(block, valuesAt + output * IrBody.VALUE_STRIDE + IrBody.VALUE_ROW);
				if (by < 0 || by > row)
					return false;
				if (by == row)
					defined--;
			}
		}
		return defined == 0;
	}

	/**
	 * Writes `body`'s columns to `raw`: its opcodes from word `opcodes` on, and every other word from word `words` on, a field at a
	 * time. Gives the word after them. With `whole`, the links and defining rows too (`predictable`).
	 */
	static function writeColumns(body:IrBody, whole:Bool, raw:Bytes, opcodes:Int, words:Int):Int {
		var block = body.currentBlock(),
			out = IrBody.blockOf(raw),
			rows = body.opcodesLength,
			opcodeWords = body.length - body.opcodesAt,
			at = words;
		if (opcodeWords > 0)
			IrBody.copyBytes(out, opcodes << 2, block, body.opcodesAt << 2, opcodeWords << 2);
		inline function put(value:Int):Void
			IrBody.store(out, at++, value);
		inline function differences(from:Int, count:Int, stride:Int):Void {
			var last = 0, word = from;
			for (_ in 0...count) {
				var value = IrBody.load(block, word);
				put(value - last);
				last = value;
				word += stride;
			}
		}
		inline function plain(from:Int, count:Int, stride:Int):Void {
			var word = from;
			for (_ in 0...count) {
				put(IrBody.load(block, word));
				word += stride;
			}
		}
		differences(IrBody.ROW_OUTPUT, rows, IrBody.ROW_STRIDE);
		plain(IrBody.ROW_AUX, rows, IrBody.ROW_STRIDE);
		differences(IrBody.ROW_POS, rows, IrBody.ROW_STRIDE);
		// A row's operands mostly start where those of the row before end; a range in `wideRanges` is told by its lowest bit.
		var free = 0;
		for (row in 0...rows) {
			var range = IrBody.load(block, row * IrBody.ROW_STRIDE + IrBody.ROW_OPERANDS);
			if (range < 0)
				put(range << 1 | 1);
			else {
				var first = range >>> IrBody.COUNT_BITS, count = range & IrBody.COUNT_MASK;
				put(first - free << IrBody.COUNT_BITS + 1 | count << 1);
				free = first + count;
			}
		}
		if (whole) {
			for (row in 0...rows)
				put(IrBody.load(block, row * IrBody.ROW_STRIDE + IrBody.ROW_PREV) - (row - 1));
			for (row in 0...rows)
				put(IrBody.load(block, row * IrBody.ROW_STRIDE + IrBody.ROW_NEXT) - (row + 1));
		}
		plain(body.operandPoolAt, body.operandPoolLength + body.intsLength, 1);
		var blocks = Std.int(body.blocksLength / IrBody.BLOCK_STRIDE), blocksAt = body.blocksAt, last = -1;
		for (index in 0...blocks) {
			var id = IrBody.load(block, blocksAt + index * IrBody.BLOCK_STRIDE + IrBody.BLOCK_ID);
			put(id - last - 1);
			last = id;
		}
		last = -1;
		for (index in 0...blocks) {
			var word = blocksAt + index * IrBody.BLOCK_STRIDE;
			put(IrBody.load(block, word + IrBody.BLOCK_FIRST) - last - 1);
			last = IrBody.load(block, word + IrBody.BLOCK_LAST);
		}
		for (index in 0...blocks) {
			var word = blocksAt + index * IrBody.BLOCK_STRIDE;
			put(IrBody.load(block, word + IrBody.BLOCK_LAST) - IrBody.load(block, word + IrBody.BLOCK_FIRST));
		}
		var values = body.valuesLength >> 1;
		differences(body.valuesAt + IrBody.VALUE_TYPE, values, IrBody.VALUE_STRIDE);
		if (whole)
			differences(body.valuesAt + IrBody.VALUE_ROW, values, IrBody.VALUE_STRIDE);
		plain(body.argumentIdsAt, body.argumentIdsLength, 1);
		var bindings = Std.int(body.bindingsLength / IrBody.BINDING_STRIDE);
		for (field in 0...IrBody.BINDING_STRIDE)
			plain(body.bindingsAt + field, bindings, IrBody.BINDING_STRIDE);
		return at;
	}

	/** Lays out in `body`'s block what `writeColumns` wrote of it. */
	function readColumns(body:IrBody):Void {
		var block = body.currentBlock(),
			source = IrBody.blockOf(expanded()),
			whole = place & 1 != 0,
			rows = body.opcodesLength,
			opcodeWords = body.length - body.opcodesAt,
			values = body.valuesLength >> 1,
			opcodes = place >>> PLACE_BITS + 1,
			at = place >> 1 == 0 ? opcodeWords : place >> 1 & (1 << PLACE_BITS) - 1;
		if (opcodeWords > 0)
			IrBody.copyBytes(block, body.opcodesAt << 2, source, opcodes << 2, opcodeWords << 2);
		inline function plain(to:Int, count:Int):Void {
			if (count > 0)
				IrBody.copyBytes(block, to << 2, source, at << 2, count << 2);
			at += count;
		}
		// Every field of the rows at once, each from its own column.
		var outputs = at,
			auxes = outputs + rows,
			positions = auxes + rows,
			ranges = positions + rows,
			previous = ranges + rows,
			nexts = previous + rows;
		at = whole ? nexts + rows : previous;
		plain(body.operandPoolAt, body.operandPoolLength + body.intsLength);
		var blocks = Std.int(body.blocksLength / IrBody.BLOCK_STRIDE),
			blocksAt = body.blocksAt,
			ids = at,
			firsts = ids + blocks,
			lengths = firsts + blocks;
		at = lengths + blocks;
		var valuesAt = body.valuesAt, types = at, definitions = types + values;
		at = whole ? definitions + values : definitions;
		plain(body.argumentIdsAt, body.argumentIdsLength);
		var bindings = Std.int(body.bindingsLength / IrBody.BINDING_STRIDE);
		for (field in 0...IrBody.BINDING_STRIDE)
			for (index in 0...bindings)
				IrBody.store(block, body.bindingsAt + field + index * IrBody.BINDING_STRIDE, IrBody.load(source, at++));

		var type = 0, definedBy = 0;
		for (value in 0...values) {
			var word = valuesAt + value * IrBody.VALUE_STRIDE;
			type += IrBody.load(source, types + value);
			IrBody.store(block, word + IrBody.VALUE_TYPE, type);
			if (whole)
				definedBy += IrBody.load(source, definitions + value);
			else
				definedBy = -1;
			IrBody.store(block, word + IrBody.VALUE_ROW, definedBy);
		}
		var output = 0, position = 0, free = 0;
		for (row in 0...rows) {
			var word = row * IrBody.ROW_STRIDE;
			output += IrBody.load(source, outputs + row);
			IrBody.store(block, word + IrBody.ROW_OUTPUT, output);
			IrBody.store(block, word + IrBody.ROW_AUX, IrBody.load(source, auxes + row));
			position += IrBody.load(source, positions + row);
			IrBody.store(block, word + IrBody.ROW_POS, position);
			var range = IrBody.load(source, ranges + row);
			if (range & 1 != 0)
				range >>= 1;
			else {
				var first = free + (range >> IrBody.COUNT_BITS + 1), count = range >> 1 & IrBody.COUNT_MASK;
				range = first << IrBody.COUNT_BITS | count;
				free = first + count;
			}
			IrBody.store(block, word + IrBody.ROW_OPERANDS, range);
			if (whole) {
				IrBody.store(block, word + IrBody.ROW_PREV, IrBody.load(source, previous + row) + row - 1);
				IrBody.store(block, word + IrBody.ROW_NEXT, IrBody.load(source, nexts + row) + row + 1);
			} else {
				IrBody.store(block, word + IrBody.ROW_PREV, row - 1);
				IrBody.store(block, word + IrBody.ROW_NEXT, row + 1);
				if (output >= 0) {
					var cell = valuesAt + output * IrBody.VALUE_STRIDE + IrBody.VALUE_ROW;
					if (IrBody.load(block, cell) < 0)
						IrBody.store(block, cell, row);
				}
			}
		}
		var id = -1, last = -1;
		for (index in 0...blocks) {
			var word = blocksAt + index * IrBody.BLOCK_STRIDE,
				first = IrBody.load(source, firsts + index) + last + 1;
			id += IrBody.load(source, ids + index) + 1;
			last = IrBody.load(source, lengths + index) + first;
			IrBody.store(block, word + IrBody.BLOCK_ID, id);
			IrBody.store(block, word + IrBody.BLOCK_FIRST, first);
			IrBody.store(block, word + IrBody.BLOCK_LAST, last);
			if (!whole && first >= 0) {
				IrBody.store(block, first * IrBody.ROW_STRIDE + IrBody.ROW_PREV, -1);
				IrBody.store(block, last * IrBody.ROW_STRIDE + IrBody.ROW_NEXT, -1);
			}
		}
	}
}

/** The pools few bodies have (`IrPackedBody.pools`). */
private class IrPackedPools {
	public final floats:Array<Float>;
	public final wideRanges:Array<Int>;

	public function new(floats:Array<Float>, wideRanges:Array<Int>) {
		this.floats = floats;
		this.wideRanges = wideRanges;
	}
}

/** The names of the forms packed together, one form's after the other's, LZ4-compressed when `size` is not 0: what they expand to. */
private class IrPackedStrings {
	public var bytes:Bytes;
	public var size = 0;

	public function new(bytes:Bytes)
		this.bytes = bytes;
}

/** The text of the forms being packed together, as they add to it. */
private class IrPackedText {
	@:processWide("the text of a group that names nothing")
	static final NO_TEXT = Bytes.alloc(0);

	public final strings = new IrPackedStrings(NO_TEXT);

	public var length(default, null) = 0;

	var bytes = NO_TEXT;

	public function new() {}

	/** The buffer, with room for `size` bytes after what it holds, which count as written. */
	public function room(size:Int):Bytes {
		var needed = length + size;
		if (needed > bytes.length) {
			var grown = Bytes.alloc(needed + (length == 0 ? 0 : needed));
			grown.blit(0, bytes, 0, length);
			bytes = grown;
		}
		length = needed;
		return bytes;
	}

	/** Whether what was written from `from` on is what `before` starts, the run before it: if so it is taken back. */
	public function takeBackRepeated(before:Int, from:Int):Bool {
		var size = length - from;
		if (before == from || from - before != size)
			return false;
		for (index in 0...size)
			if (bytes.get(before + index) != bytes.get(from + index))
				return false;
		length = from;
		return true;
	}

	/** Gives `strings` what was written, compressed where that is smaller. */
	public function pack(scratch:compiler.core.Lz4Scratch):Void {
		if (length == 0)
			return;
		var target = scratch.compressed(std.compression.Lz4Block.maxCompressedSize(length)),
			made = std.compression.Lz4Block.compressInto(bytes, length, target, std.compression.Lz4Block.COMPACT);
		var compressed = made > 0 && made < length;
		strings.bytes = compressed ? target.sub(0, made) : bytes.sub(0, length);
		strings.size = compressed ? length : 0;
	}
}

private class IrPackedStringSlot {
	@:processWide("shared empty bytes sentinel for unpopulated packed string slots")
	static final EMPTY_BYTES = Bytes.alloc(0);

	public var owner:Null<IrPackedBody> = null;
	public var raw:Null<Bytes> = null;
	var scratch:Bytes = EMPTY_BYTES;
	var dataStart = 0;
	var valueNamesOffset = 0;
	var bindingsOffset = 0;

	public var stringsIndexed = false;
	public final stringPos:Array<Int> = [];
	public final stringLen:Array<Int> = [];

	public var valueNamesIndexed = false;
	public var valueNameLength = 0;
	public final valueNameIdx:Array<Int> = [];
	public final valueNamePos:Array<Int> = [];
	public final valueNameLen:Array<Int> = [];

	public var bindingsIndexed = false;
	public final bindingIdPos:Array<Int> = [];
	public final bindingIdLen:Array<Int> = [];
	public final bindingNamePos:Array<Int> = [];
	public final bindingNameLen:Array<Int> = [];

	public function new() {}

	public inline function rawBytes():Bytes
		return raw ?? EMPTY_BYTES;

	/** The text `scratch` holds expanded, which the next form of its group read here needs no expanding of. */
	var expanded:Null<IrPackedStrings> = null;

	public function loadRaw(packed:Null<IrPackedStrings>, at:Int):Void {
		if (packed == null) {
			raw = EMPTY_BYTES;
			dataStart = 0;
			valueNamesOffset = 0;
			bindingsOffset = 0;
			return;
		}
		var bytes = packed.bytes, size = packed.size;
		if (size > 0) {
			if (expanded != packed) {
				// None until this one is expanded whole.
				expanded = null;
				#if hl
				if (scratch.length < size) {
					var cap = scratch.length == 0 ? 1024 : scratch.length;
					while (cap < size)
						cap <<= 1;
					scratch = Bytes.alloc(cap);
				}
				std.compression.Lz4Block.decompressTo(bytes, 0, bytes.length, scratch.getData(), size);
				#else
				scratch = std.compression.Lz4Block.decompress(bytes, 0, bytes.length, size);
				#end
				expanded = packed;
			}
			bytes = scratch;
		}
		raw = bytes;
		var pos = at;
		inline function readVarint():Int {
			var result = 0, shift = 0;
			while (true) {
				var b = bytes.get(pos++);
				result |= (b & 0x7F) << shift;
				if ((b & 0x80) == 0)
					break;
				shift += 7;
			}
			return result;
		}
		valueNamesOffset = readVarint();
		bindingsOffset = readVarint();
		dataStart = pos;
	}

	public function indexStrings():Void {
		stringsIndexed = true;
		stringPos.truncate(0);
		stringLen.truncate(0);
		var bytes = rawBytes(), pos = dataStart;
		inline function readVarint():Int {
			var result = 0, shift = 0;
			while (true) {
				var b = bytes.get(pos++);
				result |= (b & 0x7F) << shift;
				if ((b & 0x80) == 0)
					break;
				shift += 7;
			}
			return result;
		}
		var count = readVarint();
		for (_ in 0...count) {
			var len = readVarint();
			stringPos.push(pos);
			stringLen.push(len);
			pos += len;
		}
	}

	public function indexValueNames():Void {
		valueNamesIndexed = true;
		valueNameIdx.truncate(0);
		valueNamePos.truncate(0);
		valueNameLen.truncate(0);
		var bytes = rawBytes(), pos = dataStart + valueNamesOffset;
		inline function readVarint():Int {
			var result = 0, shift = 0;
			while (true) {
				var b = bytes.get(pos++);
				result |= (b & 0x7F) << shift;
				if ((b & 0x80) == 0)
					break;
				shift += 7;
			}
			return result;
		}
		valueNameLength = readVarint();
		var namedCount = readVarint(), idx = 0;
		for (_ in 0...namedCount) {
			idx += readVarint();
			var len = readVarint();
			valueNameIdx.push(idx);
			valueNamePos.push(pos);
			valueNameLen.push(len);
			pos += len;
			idx++;
		}
	}

	public function findValueName(id:Int):Int {
		var lo = 0, hi = valueNameIdx.length - 1;
		while (lo <= hi) {
			var mid = (lo + hi) >>> 1, v = valueNameIdx[mid];
			if (v == id)
				return mid;
			if (v < id)
				lo = mid + 1;
			else
				hi = mid - 1;
		}
		return -1;
	}

	public function indexBindings():Void {
		bindingsIndexed = true;
		bindingIdPos.truncate(0);
		bindingIdLen.truncate(0);
		bindingNamePos.truncate(0);
		bindingNameLen.truncate(0);
		var bytes = rawBytes(), pos = dataStart + bindingsOffset;
		inline function readVarint():Int {
			var result = 0, shift = 0;
			while (true) {
				var b = bytes.get(pos++);
				result |= (b & 0x7F) << shift;
				if ((b & 0x80) == 0)
					break;
				shift += 7;
			}
			return result;
		}
		var count = readVarint();
		for (_ in 0...count) {
			var idLen = readVarint();
			bindingIdPos.push(pos);
			bindingIdLen.push(idLen);
			pos += idLen;
			var nameLen = readVarint();
			bindingNamePos.push(pos);
			bindingNameLen.push(nameLen);
			pos += nameLen;
		}
	}
}

private class IrPackedStringCache {
	final slot0 = new IrPackedStringSlot();
	final slot1 = new IrPackedStringSlot();
	var nextVictim = 0;

	/** The columns of the group expanded last (`IrPackedBody.expanded`), and the bytes it expands to. */
	public var group:Null<Bytes> = null;

	public var groupBytes:Bytes;

	public function new()
		groupBytes = Bytes.alloc(0);

	public inline function slotFor(packed:IrPackedBody):IrPackedStringSlot {
		if (slot0.owner == packed)
			return slot0;
		if (slot1.owner == packed)
			return slot1;
		var slot = nextVictim == 0 ? slot0 : slot1;
		nextVictim ^= 1;
		slot.owner = packed;
		slot.raw = null;
		slot.stringsIndexed = false;
		slot.valueNamesIndexed = false;
		slot.bindingsIndexed = false;
		return slot;
	}
}
