package compiler.backend.hl.persistence;

import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.incremental.HlLoweredFunction;
import compiler.backend.hl.incremental.HlRequestKeys;
import compiler.backend.hl.incremental.HlSymbolRequest;
import compiler.core.InternalError;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.IrColumn;
import compiler.ir.IrTypeIds;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * What a query store holds of HashLink lowering (ADR 0025, the step 3 plan's slice 3.4): the lowered functions (`hl-lowered`), each
 * written with its code as lowering made it, the IR function it was made from (`IrFunctionTable`), and its requests with the
 * answers they got. A request is a number of this process (`HlRequestKeys`), so the store holds the requests themselves, each
 * written once however many functions asked it, and a load numbers them again: a loaded function is relocated into the tables of
 * the build that takes it as a function lowered by an earlier build of the session is (`HlLink.relocate`).
 *
 * Debug locations name their anchors, which are numbers of this process too: the store holds each anchor's path and key once,
 * as it holds each request once.
 */
class HlLoweredStore extends QueryObjectTable {
	public static inline final NAME = "hl-lowering";

	final keys:HlRequestKeys;
	final functions:IrFunctionTable;

	/** The requests the store holds (`HlRequestKeys`), and the anchors its debug locations name (`SourceAnchor.id`). */
	final requests = new StoreNumbers();

	final anchors = new StoreNumbers();

	/** Reused scratch buffers for per-function payload packing and LZ4 compression during `write`. */
	static inline final COMPRESS_THRESHOLD = 128;

	static inline final PARALLEL_MIN_ENTRIES = 64;

	var rawScratch = haxe.io.Bytes.alloc(0);
	#if hl
	var packedScratch = haxe.io.Bytes.alloc(0);
	#end
	final debugDistinct = new Map<Int, Int>();
	final debugOrder:Array<HlDebugLocation> = [];
	final debugRuns:Array<Int> = [];

	/** Pre-packed payloads produced by `prepareBatch` and consumed sequentially by `write`. */
	var preparedActive = false;

	var preparedCursor = 0;
	final preparedSizes:Array<Int> = [];
	final preparedSlabs:Array<Null<haxe.io.Bytes>> = [];
	final preparedOffsets:Array<Int> = [];
	final preparedLengths:Array<Int> = [];

	public function new(keys:HlRequestKeys, functions:IrFunctionTable) {
		super(NAME);
		this.keys = keys;
		this.functions = functions;
	}

	/**
	 * Pre-packs and LZ4-compresses a batch of `hl-lowered` entries in parallel on HashLink after pre-interning all anchor
	 * and request numbers on the main thread in exact deterministic order.
	 */
	public function prepareBatch(entries:Array<HlLoweredFunction>):Void {
		preparedActive = false;
		preparedCursor = 0;
		#if hl
		var count = entries.length;
		var threads = count >= PARALLEL_MIN_ENTRIES ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1)
			return;
		for (i in 0...count) {
			var entry = entries[i];
			for (location in entry.fn.debugLocations)
				anchors.numberOf(location.anchor);
			for (key in entry.keys)
				requests.numberOf(key);
		}
		if (preparedSizes.length < count)
			preparedSizes.resize(count);
		if (preparedSlabs.length < count)
			preparedSlabs.resize(count);
		if (preparedOffsets.length < count)
			preparedOffsets.resize(count);
		if (preparedLengths.length < count)
			preparedLengths.resize(count);
		var anchorNumbers = anchors, requestNumbers = requests;
		var sizesOut = preparedSizes,
			slabsOut = preparedSlabs,
			offsetsOut = preparedOffsets,
			lengthsOut = preparedLengths;
		compiler.core.Parallel.forEachWith(count, threads, () -> new HlLoweredPackWorker(), (index, worker) -> {
			packEntry(entries[index], anchorNumbers, requestNumbers, worker);
			sizesOut[index] = worker.lastUncompressedSize;
			slabsOut[index] = worker.lastSlab;
			offsetsOut[index] = worker.lastOffset;
			lengthsOut[index] = worker.lastLength;
		}, 64);
		preparedActive = true;
		#end
	}

	/** Releases the batch buffers allocated by `prepareBatch`. */
	public function finishBatch():Void {
		if (preparedActive) {
			for (i in 0...preparedSlabs.length)
				preparedSlabs[i] = null;
			preparedActive = false;
			preparedCursor = 0;
		}
	}

	#if hl
	static function packEntry(entry:HlLoweredFunction, anchorNumbers:StoreNumbers, requestNumbers:StoreNumbers,
			worker:HlLoweredPackWorker):Void {
		var fn = entry.fn, body = fn.body, locations = fn.debugLocations;
		var debugDistinct = worker.debugDistinct, debugOrder = worker.debugOrder, debugRuns = worker.debugRuns;
		debugDistinct.clear();
		debugOrder.truncate(0);
		debugRuns.truncate(0);
		for (location in locations) {
			var key:Int = cast location;
			if (!debugDistinct.exists(key)) {
				debugDistinct.set(key, debugOrder.length);
				debugOrder.push(location);
			}
		}
		var at = 0;
		while (at < locations.length) {
			var location = locations[at], end = at + 1;
			while (end < locations.length && locations[end] == location)
				end++;
			var key:Int = cast location;
			debugRuns.push(debugDistinct.get(key) ?? 0);
			debugRuns.push(end - at);
			at = end;
		}
		var opcodesLen = body.opcodes.length, opcodesPadded = (opcodesLen + 3) & ~3;
		var payloadSize = 8
			+ 4 + fn.registers.length * 4
			+ 4 + opcodesPadded
			+ 20 + (body.a.length + body.b.length + body.c.length + body.d.length + body.pool.length) * 4
			+ 4 + debugOrder.length * 36
			+ 4 + debugRuns.length * 4
			+ 4 + fn.debugAssignments.length * 12
			+ 4 + entry.keys.length * 4
			+ 4 + entry.answers.length * 4;
		if (worker.rawScratch.length < payloadSize)
			worker.rawScratch = haxe.io.Bytes.alloc(payloadSize + (payloadSize >> 2));
		var buf = worker.rawScratch, pos = 0;
		inline function putInt(value:Int):Void {
			buf.setInt32(pos, value);
			pos += 4;
		}
		inline function putInts(values:haxe.ds.ReadOnlyArray<Int>):Void {
			putInt(values.length);
			for (value in values)
				putInt(value);
		}
		inline function putColumn(column:IrColumn):Void {
			putInt(column.length);
			if (column.length > 0) {
				column.writeTo(buf, pos);
				pos += column.length * 4;
			}
		}
		putInt(fn.type);
		putInt(fn.functionIndex);
		putInts(fn.registers);
		putInt(opcodesLen);
		if (opcodesLen > 0)
			buf.blit(pos, body.opcodes, 0, opcodesLen);
		if (opcodesPadded > opcodesLen)
			buf.fill(pos + opcodesLen, opcodesPadded - opcodesLen, 0);
		pos += opcodesPadded;
		putColumn(body.a);
		putColumn(body.b);
		putColumn(body.c);
		putColumn(body.d);
		putColumn(body.pool);
		putInt(debugOrder.length);
		for (location in debugOrder) {
			putInt(anchorNumbers.knownNumberOf(location.anchor));
			putInt(location.line);
			putInt(location.column);
			putInt(location.endLine);
			putInt(location.endColumn);
			putInt(location.start);
			putInt(location.end);
			putInt(location.flags);
			putInt(location.generatedText ? 1 : 0);
		}
		putInts(debugRuns);
		putInt(fn.debugAssignments.length);
		for (assignment in fn.debugAssignments) {
			putInt(assignment.name);
			putInt(assignment.position);
			putInt(assignment.scopeEnd);
		}
		putInt(entry.keys.length);
		for (key in entry.keys)
			putInt(requestNumbers.knownNumberOf(key));
		putInts(entry.answers);
		if (payloadSize >= COMPRESS_THRESHOLD) {
			var maxPacked = portable.Lz4.maxCompressedSize(payloadSize);
			if (worker.packedScratch.length < maxPacked)
				worker.packedScratch = haxe.io.Bytes.alloc(maxPacked + (maxPacked >> 2));
			var packedSize = portable.Lz4.compressInto(buf, payloadSize, worker.packedScratch, portable.Lz4.FAST);
			if (packedSize > 0 && packedSize < payloadSize) {
				worker.lastUncompressedSize = payloadSize;
				worker.emitIntoSlab(worker.packedScratch, packedSize);
				return;
			}
		}
		worker.lastUncompressedSize = 0;
		worker.emitIntoSlab(buf, payloadSize);
	}
	#end

	/** Writes `entry` of `hl-lowered`, packing and LZ4-compressing its integer/bytecode payload per function. */
	public function write(entry:HlLoweredFunction, output:QueryStoreWriter):Void {
		output.text(entry.name);
		var source = entry.source;
		if (source == null)
			throw new InternalError('Missing source function for lowered entry "${entry.name}"');
		output.int(functions.numberOf(source));
		if (preparedActive) {
			var idx = preparedCursor++;
			var slab = preparedSlabs[idx];
			if (slab == null)
				throw new InternalError("missing prepared HL lowered payload");
			output.int(preparedSizes[idx]);
			output.bytesSlice(slab, preparedOffsets[idx], preparedLengths[idx]);
			preparedSlabs[idx] = null;
			return;
		}
		var fn = entry.fn, body = fn.body, locations = fn.debugLocations;
		debugDistinct.clear();
		debugOrder.truncate(0);
		debugRuns.truncate(0);
		for (location in locations) {
			var key:Int = cast location;
			if (!debugDistinct.exists(key)) {
				debugDistinct.set(key, debugOrder.length);
				debugOrder.push(location);
			}
		}
		var at = 0;
		while (at < locations.length) {
			var location = locations[at], end = at + 1;
			while (end < locations.length && locations[end] == location)
				end++;
			var key:Int = cast location;
			debugRuns.push(debugDistinct.get(key) ?? 0);
			debugRuns.push(end - at);
			at = end;
		}
		var opcodesLen = body.opcodes.length, opcodesPadded = (opcodesLen + 3) & ~3;
		var payloadSize = 8
			+ 4 + fn.registers.length * 4
			+ 4 + opcodesPadded
			+ 20 + (body.a.length + body.b.length + body.c.length + body.d.length + body.pool.length) * 4
			+ 4 + debugOrder.length * 36
			+ 4 + debugRuns.length * 4
			+ 4 + fn.debugAssignments.length * 12
			+ 4 + entry.keys.length * 4
			+ 4 + entry.answers.length * 4;
		if (rawScratch.length < payloadSize)
			rawScratch = haxe.io.Bytes.alloc(payloadSize + (payloadSize >> 2));
		var buf = rawScratch, pos = 0;
		inline function putInt(value:Int):Void {
			buf.setInt32(pos, value);
			pos += 4;
		}
		inline function putInts(values:haxe.ds.ReadOnlyArray<Int>):Void {
			putInt(values.length);
			for (value in values)
				putInt(value);
		}
		inline function putColumn(column:IrColumn):Void {
			putInt(column.length);
			if (column.length > 0) {
				column.writeTo(buf, pos);
				pos += column.length * 4;
			}
		}
		putInt(fn.type);
		putInt(fn.functionIndex);
		putInts(fn.registers);
		putInt(opcodesLen);
		if (opcodesLen > 0)
			buf.blit(pos, body.opcodes, 0, opcodesLen);
		if (opcodesPadded > opcodesLen)
			buf.fill(pos + opcodesLen, opcodesPadded - opcodesLen, 0);
		pos += opcodesPadded;
		putColumn(body.a);
		putColumn(body.b);
		putColumn(body.c);
		putColumn(body.d);
		putColumn(body.pool);
		putInt(debugOrder.length);
		for (location in debugOrder) {
			putInt(anchors.numberOf(location.anchor));
			putInt(location.line);
			putInt(location.column);
			putInt(location.endLine);
			putInt(location.endColumn);
			putInt(location.start);
			putInt(location.end);
			putInt(location.flags);
			putInt(location.generatedText ? 1 : 0);
		}
		putInts(debugRuns);
		putInt(fn.debugAssignments.length);
		for (assignment in fn.debugAssignments) {
			putInt(assignment.name);
			putInt(assignment.position);
			putInt(assignment.scopeEnd);
		}
		putInt(entry.keys.length);
		for (key in entry.keys)
			putInt(requests.numberOf(key));
		putInts(entry.answers);
		#if hl
		if (payloadSize >= COMPRESS_THRESHOLD) {
			var maxPacked = portable.Lz4.maxCompressedSize(payloadSize);
			if (packedScratch.length < maxPacked)
				packedScratch = haxe.io.Bytes.alloc(maxPacked + (maxPacked >> 2));
			var packedSize = portable.Lz4.compressInto(buf, payloadSize, packedScratch, portable.Lz4.FAST);
			if (packedSize > 0 && packedSize < payloadSize) {
				output.int(payloadSize);
				var view = #if haxeon haxe.io.Bytes.view(packedScratch, 0, packedSize) #else packedScratch.sub(0,
					packedSize) #end;
				output.bytes(view);
				return;
			}
		}
		#end
		output.int(0);
		var rawView = #if haxeon haxe.io.Bytes.view(buf, 0, payloadSize) #else buf.sub(0, payloadSize) #end;
		output.bytes(rawView);
	}

	/** Reads an entry `write` wrote. */
	public function read(input:QueryStoreReader):HlLoweredFunction
		return readWith(input, requests.loadedIds(), anchors.loadedIds());

	/**
	 * Captures the loaded request, anchor, and function tables of the segment being loaded, returning a decoder that works
	 * lazily after `finishLoad`.
	 */
	public function segmentReader():(QueryStoreReader, Int) -> HlLoweredFunction {
		var requestIds = requests.loadedIds(),
			anchorIds = anchors.loadedIds(),
			functionSegment = functions.currentSegment();
		return (input, _) -> functions.withSegment(functionSegment, () -> readWith(input, requestIds, anchorIds));
	}

	function readWith(input:QueryStoreReader, requestIds:Array<Int>, anchorIds:Array<Int>):HlLoweredFunction {
		var name = input.text(), source = functions.loadedAt(input.int());
		var uncompressedSize = input.int();
		if (uncompressedSize < 0)
			throw new InternalError("invalid uncompressed HL lowered size in query store");
		var raw = input.bytesInPlace();
		var payload = if (uncompressedSize > 0) {
			#if hl
			portable.Lz4.decompress(raw, 0, raw.length, uncompressedSize);
			#else
			throw new InternalError("cannot decompress LZ4 HL lowered payload on this target");
			#end
		} else {
			raw;
		};
		var pos = 0, limit = payload.length;
		inline function nextInt():Int {
			if (pos + 4 > limit)
				throw new InternalError("truncated HL lowered payload in query store");
			var value = payload.getInt32(pos);
			pos += 4;
			return value;
		}
		inline function nextInts():Array<Int> {
			var count = nextInt();
			if (count < 0 || pos + count * 4 > limit)
				throw new InternalError("truncated HL lowered ints in query store");
			var out = [for (_ in 0...count) nextInt()];
			return out;
		}
		inline function nextColumn():IrColumn {
			var count = nextInt();
			if (count < 0 || pos + count * 4 > limit)
				throw new InternalError("truncated HL lowered column in query store");
			if (count == 0)
				return HlBody.EMPTY_COLUMN;
			var col = IrColumn.ofBytes(payload, pos, count);
			pos += count * 4;
			return col;
		}
		var type = nextInt(), functionIndex = nextInt(), registers = nextInts();
		var opcodesLen = nextInt(), opcodesPadded = (opcodesLen + 3) & ~3;
		if (opcodesLen < 0 || pos + opcodesPadded > limit)
			throw new InternalError("truncated HL lowered opcodes in query store");
		var opcodes = #if haxeon uncompressedSize == 0 ? haxe.io.Bytes.view(payload, pos,
			opcodesLen) : payload.sub(pos, opcodesLen) #else payload.sub(pos, opcodesLen) #end;
		pos += opcodesPadded;
		var a = nextColumn(), b = nextColumn(), c = nextColumn(), d = nextColumn(), pool = nextColumn();
		var body = new HlBody(opcodes, a, b, c, d, pool);
		var orderCount = nextInt();
		if (orderCount < 0)
			throw new InternalError("invalid debug location count in query store");
		var order:Array<HlDebugLocation> = [];
		for (_ in 0...orderCount) {
			var anchor = StoreNumbers.idAt(anchorIds, nextInt()),
				line = nextInt(),
				column = nextInt(),
				endLine = nextInt(),
				endColumn = nextInt(),
				start = nextInt(),
				end = nextInt(),
				flags = nextInt(),
				generatedText = nextInt() != 0;
			order.push(HlDebugLocation.of(compiler.ir.IrPosition.make(true, anchor, start, end, line, column,
				endLine, endColumn, generatedText, flags == 1 ? HlDebugLocation.GENERATED : null)));
		}
		var runs = nextInts(), locations:Array<HlDebugLocation> = [], at = 0;
		while (at + 1 < runs.length) {
			var index = runs[at], count = runs[at + 1];
			if (index < 0 || index >= order.length || count <= 0)
				throw new InternalError("invalid debug locations in query store");
			for (_ in 0...count)
				locations.push(order[index]);
			at += 2;
		}
		var assignCount = nextInt();
		if (assignCount < 0)
			throw new InternalError("invalid debug assignment count in query store");
		var assignments:Array<HlDebugAssignment> = [];
		for (_ in 0...assignCount) {
			var assignName = nextInt(), assignPos = nextInt(), scopeEnd = nextInt();
			assignments.push({name: assignName, position: assignPos, scopeEnd: scopeEnd});
		}
		var fn = HlFunction.ofBody(type, functionIndex, registers, body, locations, assignments);
		var keyCount = nextInt();
		if (keyCount < 0)
			throw new InternalError("invalid request key count in query store");
		var keys = [for (_ in 0...keyCount) StoreNumbers.idAt(requestIds, nextInt())];
		var answers = nextInts();
		return new HlLoweredFunction(name, source, fn, keys, answers);
	}

	function save(output:QueryStoreWriter):Void {
		var pending = requests.take(output);
		for (key in pending)
			writeRequest(keys.request(key), output);
		pending = anchors.take(output);
		for (id in pending) {
			var anchor = compiler.core.SourceAnchor.at(id);
			output.text(anchor.path);
			output.text(anchor.key);
		}
		rawScratch = haxe.io.Bytes.alloc(0);
		#if hl
		packedScratch = haxe.io.Bytes.alloc(0);
		#end
		debugDistinct.clear();
		debugOrder.truncate(0);
		debugRuns.truncate(0);
	}

	function load(input:QueryStoreReader):Void {
		for (_ in 0...requests.loading(input, independentLoad))
			requests.loaded(keys.keyOf(readRequest(input)));
		for (_ in 0...anchors.loading(input, independentLoad)) {
			var path = input.text(), key = input.text();
			anchors.loaded(compiler.core.SourceAnchor.of(path, key).id);
		}
	}

	function restart():Void {
		requests.restart();
		anchors.restart();
	}

	function finishLoad():Void {
		requests.finishLoad();
		anchors.finishLoad();
	}

	static function writeRequest(request:HlSymbolRequest, output:QueryStoreWriter):Void
		switch request {
			case ConstInt(value, index):
				output.int(0);
				output.int(value);
				output.int(index);
			case ConstFloat(value, index):
				output.int(1);
				output.float(value);
				output.int(index);
			case ConstString(value, index):
				output.int(2);
				output.text(value);
				output.int(index);
			case TypeOf(type, index):
				output.int(3);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RefTo(type, index):
				output.int(4);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RuntimeHeader(kind, index):
				output.int(5);
				output.int(switch kind {
					case BytesHeader: 0;
					case ArrayHeader: 1;
					case StringHeader: 2;
				});
				output.int(index);
			case NativeStorage(type, layout, index):
				output.int(6);
				output.bytes(IrTypeCodec.encode(type));
				output.int(layout.size);
				output.int(layout.signed ? 1 : 0);
				writeOptional(output, index);
			case GlobalSlot(name, type, index):
				output.int(7);
				output.text(name);
				output.bytes(IrTypeCodec.encode(type));
				output.int(index);
			case GlobalByName(name, index):
				output.int(8);
				output.text(name);
				output.int(index);
			case StringLiteral(value, index):
				output.int(9);
				output.text(value);
				output.int(index);
			case EnumValue(enumName, constructor, index):
				output.int(10);
				output.text(enumName);
				output.int(constructor);
				output.int(index);
			case FunctionRef(name, index):
				output.int(11);
				output.text(name);
				output.int(index);
			case FieldSlot(owner, name, index):
				output.int(12);
				output.text(owner);
				output.text(name);
				writeOptional(output, index);
			case MethodSlot(typeName, name, index):
				output.int(13);
				output.text(typeName);
				output.text(name);
				output.int(index);
			case InterfaceType(interfaceName, index):
				output.int(14);
				output.text(interfaceName);
				output.int(index);
			case MethodSlotKnown(typeName, name, answer):
				output.int(15);
				output.text(typeName);
				output.text(name);
				output.int(answer);
		}

	static function readRequest(input:QueryStoreReader):HlSymbolRequest
		return switch input.int() {
			case 0:
				var value = input.int(), index = input.int();
				ConstInt(value, index);
			case 1:
				var value = input.float(), index = input.int();
				ConstFloat(value, index);
			case 2:
				var value = input.text(), index = input.int();
				ConstString(value, index);
			case 3:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				TypeOf(type, index);
			case 4:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				RefTo(type, index);
			case 5:
				var kind:HlRuntimeHeader = switch input.int() {
					case 0: BytesHeader;
					case 1: ArrayHeader;
					default: StringHeader;
				}, index = input.int();
				RuntimeHeader(kind, index);
			case 6:
				var type = IrTypeCodec.decode(input.bytes()),
					size = input.int(),
					signed = input.int() != 0,
					index = readOptional(input);
				NativeStorage(type, {size: size, signed: signed}, index);
			case 7:
				var name = input.text(), type = IrTypeCodec.decode(input.bytes()), index = input.int();
				GlobalSlot(name, type, index);
			case 8:
				var name = input.text(), index = input.int();
				GlobalByName(name, index);
			case 9:
				var value = input.text(), index = input.int();
				StringLiteral(value, index);
			case 10:
				var enumName = input.text(), constructor = input.int(), index = input.int();
				EnumValue(enumName, constructor, index);
			case 11:
				var name = input.text(), index = input.int();
				FunctionRef(name, index);
			case 12:
				var owner = input.text(), name = input.text(), index = readOptional(input);
				FieldSlot(owner, name, index);
			case 13:
				var typeName = input.text(), name = input.text(), index = input.int();
				MethodSlot(typeName, name, index);
			case 14:
				var interfaceName = input.text(), index = input.int();
				InterfaceType(interfaceName, index);
			case 15:
				var typeName = input.text(), name = input.text(), answer = input.int();
				MethodSlotKnown(typeName, name, answer);
			case other: throw new InternalError('invalid request kind $other in query store');
		};

	static function writeOptional(output:QueryStoreWriter, value:Null<Int>):Void {
		output.int(value == null ? 0 : 1);
		output.int(value ?? 0);
	}

	static function readOptional(input:QueryStoreReader):Null<Int> {
		var present = input.int() != 0, value = input.int();
		return present ? value : null;
	}
}

/**
 * Numbers of the store for ids of this process (requests, anchors), each written once per store: a segment writes those numbered
 * since the one before (`take`), and a load gives each number the id this process has for what it names (`loaded`).
 */
private class StoreNumbers {
	/** By id, its number in the store, or -1. Kept until the store is written whole: an id met again is not written again. */
	final numbers:Array<Int> = [];

	var next = 0;

	/** The ids numbered since the last segment. */
	var pending:Array<Int> = [];

	/** While loading, the id of each number. */
	var ids:Array<Int> = [];

	public function new() {}

	public function numberOf(id:Int):Int {
		while (numbers.length <= id)
			numbers.push(-1);
		var known = numbers[id];
		if (known >= 0)
			return known;
		var number = next++;
		numbers[id] = number;
		pending.push(id);
		return number;
	}

	/** Read-only lookup of an id already numbered by `numberOf`; safe from parallel workers after Phase 1. */
	public inline function knownNumberOf(id:Int):Int
		return id >= 0 && id < numbers.length ? numbers[id] : -1;

	public inline function loadedIds():Array<Int>
		return ids;

	public static inline function idAt(ids:Array<Int>, number:Int):Int {
		if (number < 0 || number >= ids.length)
			throw new InternalError('invalid number $number in query store');
		return ids[number];
	}

	public inline function loadedId(number:Int):Int
		return idAt(ids, number);

	/** Writes where the segment's numbers start and how many there are, and returns their ids, which the caller writes. */
	public function take(output:QueryStoreWriter):Array<Int> {
		var taken = pending;
		output.int(next - taken.length);
		output.int(taken.length);
		pending = [];
		return taken;
	}

	/** Reads what `take` wrote: how many ids the segment holds, which the caller reads and gives `loaded` in order. */
	public function loading(input:QueryStoreReader, independent:Bool = false):Int {
		var first = input.int(), count = input.int();
		if (independent && first == 0 && count == 0)
			return 0;
		if (first != ids.length || count < 0)
			throw new InternalError("the numbers of a query store segment do not follow the segment before");
		return count;
	}

	public function loaded(id:Int):Void {
		while (numbers.length <= id)
			numbers.push(-1);
		numbers[id] = ids.length;
		ids.push(id);
		next = ids.length;
	}

	public function restart():Void {
		for (index in 0...numbers.length)
			numbers[index] = -1;
		next = 0;
		pending = [];
	}

	public function finishLoad():Void
		ids = [];
}

#if hl
private class HlLoweredPackWorker {
	static inline final SLAB_SIZE = 262144;

	public var rawScratch = haxe.io.Bytes.alloc(16384);
	public var packedScratch = haxe.io.Bytes.alloc(16384);
	public final debugDistinct = new Map<Int, Int>();
	public final debugOrder:Array<HlDebugLocation> = [];
	public final debugRuns:Array<Int> = [];
	var slab = haxe.io.Bytes.alloc(SLAB_SIZE);
	var slabPos = 0;
	public var lastUncompressedSize = 0;
	public var lastSlab:Null<haxe.io.Bytes> = null;
	public var lastOffset = 0;
	public var lastLength = 0;

	public function new() {}

	public inline function emitIntoSlab(src:haxe.io.Bytes, len:Int):Void {
		if (slabPos + len > slab.length) {
			slab = haxe.io.Bytes.alloc(len > SLAB_SIZE ? len : SLAB_SIZE);
			slabPos = 0;
		}
		if (len > 0)
			slab.blit(slabPos, src, 0, len);
		lastSlab = slab;
		lastOffset = slabPos;
		lastLength = len;
		slabPos += len;
	}
}
#end
