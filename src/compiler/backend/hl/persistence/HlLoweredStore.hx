package compiler.backend.hl.persistence;

import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.incremental.HlLoweredFunction;
import compiler.backend.hl.incremental.HlRequestKeys;
import compiler.backend.hl.incremental.HlSymbolRequest;
import compiler.core.InternalError;
import compiler.ir.IrTypeIds;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.codec.IrTypeCodec;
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

	/** The names (`IrSymbol` ids) of inlined functions and of their variables. */
	final names = new StoreNumbers();

	/** Reused scratch buffers for per-function payload packing and LZ4 compression during `write`. */
	static inline final COMPRESS_THRESHOLD = 128;

	static inline final PARALLEL_MIN_ENTRIES = 64;

	var rawScratch = std.bytes.Bytes.alloc(0);
	#if hl
	var packedScratch = std.bytes.Bytes.alloc(0);
	#end
	final debugDistinct = new Map<Int, Int>();
	final debugOrder:Array<HlDebugLocation> = [];
	final debugRuns:Array<Int> = [];

	/** Pre-packed payloads produced by `prepareBatch` and consumed sequentially by `write`. */
	var preparedActive = false;

	var preparedCursor = 0;
	final preparedSizes:Array<Int> = [];
	final preparedSlabs:Array<Null<std.bytes.Bytes>> = [];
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
			debugDistinct.clear();
			debugOrder.truncate(0);
			collectLocations(entry.fn, debugDistinct, debugOrder);
			for (location in debugOrder) {
				if (location.located)
					anchors.numberOf(location.anchor);
				if (location.isInlined())
					names.numberOf(location.inlinedFunction());
			}
			var variables = entry.fn.inlineVariables;
			for (index in 0...Math.trunc(variables.length / HlFunction.INLINE_VARIABLE_STRIDE))
				names.numberOf(variables[index * HlFunction.INLINE_VARIABLE_STRIDE + 1]);
			for (index in 0...entry.requests.length)
				requests.numberOf(entry.requests.key(index));
		}
		if (preparedSizes.length < count)
			preparedSizes.resize(count);
		if (preparedSlabs.length < count)
			preparedSlabs.resize(count);
		if (preparedOffsets.length < count)
			preparedOffsets.resize(count);
		if (preparedLengths.length < count)
			preparedLengths.resize(count);
		var anchorNumbers = anchors, requestNumbers = requests, nameNumbers = names;
		var sizesOut = preparedSizes,
			slabsOut = preparedSlabs,
			offsetsOut = preparedOffsets,
			lengthsOut = preparedLengths;
		compiler.core.Parallel.forEachWith(count, threads, () -> new HlLoweredPackWorker(), (index, worker) -> {
			packEntry(entries[index], anchorNumbers, nameNumbers, requestNumbers, worker);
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
	static function packEntry(entry:HlLoweredFunction, anchorNumbers:StoreNumbers, nameNumbers:StoreNumbers,
			requestNumbers:StoreNumbers, worker:HlLoweredPackWorker):Void {
		var fn = entry.fn, body = fn.body, locations = fn.debugLocations;
		var debugDistinct = worker.debugDistinct, debugOrder = worker.debugOrder, debugRuns = worker.debugRuns;
		debugDistinct.clear();
		debugOrder.truncate(0);
		debugRuns.truncate(0);
		collectLocations(fn, debugDistinct, debugOrder);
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
		var packedAssignments = fn.packedDebugAssignments, registers = fn.registers, made = entry.requests;
		var payloadSize = 8
			+ 4 + registers.length * 4
			+ body.storedSize()
			+ 4 + debugOrder.length * (LOCATION_INTS * 4)
			+ 4 + fn.inlineVariables.length * 4
			+ 4 + debugRuns.length * 4
			+ 4 + packedAssignments.length * 4
			+ 4 + made.length * 4
			+ 4 + made.length * 4;
		if (worker.rawScratch.length < payloadSize)
			worker.rawScratch = std.bytes.Bytes.alloc(payloadSize + (payloadSize >> 2));
		var buf = worker.rawScratch, pos = 0;
		inline function putInt(value:Int):Void {
			buf.setInt32(pos, value);
			pos += 4;
		}
		inline function putInts(values:std.collections.ReadonlyArray<Int>):Void {
			putInt(values.length);
			for (value in values)
				putInt(value);
		}
		putInt(fn.type);
		putInt(fn.functionIndex);
		putInts(registers);
		pos = body.writeTo(buf, pos);
		putInt(debugOrder.length);
		for (location in debugOrder) {
			if (location.located) {
				putInt(anchorNumbers.knownNumberOf(location.anchor));
				putInt(location.line);
				putInt(location.column);
				putInt(location.endLine);
				putInt(location.endColumn);
				putInt(location.start);
				putInt(location.end);
				putInt(location.flags);
				putInt(location.generatedText ? 1 : 0);
			} else
				for (field in 0...LOCATION_INTS - 2)
					putInt(field == 0 ? -1 : 0);
			if (location.isInlined()) {
				putInt(nameNumbers.knownNumberOf(location.inlinedFunction()));
				putInt(debugDistinct.get(location.inlinedAt().toInt()) ?? 0);
			} else {
				putInt(-1);
				putInt(-1);
			}
		}
		var variables = fn.inlineVariables;
		putInt(variables.length);
		for (index in 0...variables.length)
			putInt(switch index % HlFunction.INLINE_VARIABLE_STRIDE {
				case 0: debugDistinct.get(variables[index]) ?? 0;
				case 1: nameNumbers.knownNumberOf(variables[index]);
				default: variables[index];
			});
		putInts(debugRuns);
		putInt(Math.trunc(packedAssignments.length / 3));
		for (value in packedAssignments)
			putInt(value);
		var requestCount = made.length;
		putInt(requestCount);
		for (index in 0...requestCount)
			putInt(requestNumbers.knownNumberOf(made.key(index)));
		putInt(requestCount);
		for (index in 0...requestCount)
			putInt(made.answer(index, requestCount));
		if (payloadSize >= COMPRESS_THRESHOLD) {
			var maxPacked = std.compression.Lz4Block.maxCompressedSize(payloadSize);
			if (worker.packedScratch.length < maxPacked)
				worker.packedScratch = std.bytes.Bytes.alloc(maxPacked + (maxPacked >> 2));
			var packedSize = std.compression.Lz4Block.compressInto(buf, payloadSize, worker.packedScratch,
				std.compression.Lz4Block.FAST);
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

	/** The integers per debug location: the anchor's number or -1, its place, its flags, and its inline site. */
	static inline final LOCATION_INTS = 11;

	/**
	 * Adds to `order`, each once and after the call it was inlined at, the locations of `fn`'s opcodes and inline variables:
	 * `distinct` gives each one's place.
	 */
	static function collectLocations(fn:HlFunction, distinct:Map<Int, Int>, order:Array<HlDebugLocation>):Void {
		function add(location:HlDebugLocation):Void {
			var key = location.toInt();
			if (distinct.exists(key))
				return;
			if (location.isInlined())
				add(location.inlinedAt());
			distinct.set(key, order.length);
			order.push(location);
		}
		var previous = -1;
		for (location in fn.debugLocations)
			if (location.toInt() != previous) {
				previous = location.toInt();
				add(location);
			}
		var variables = fn.inlineVariables;
		for (index in 0...Math.trunc(variables.length / HlFunction.INLINE_VARIABLE_STRIDE))
			add(HlDebugLocation.fromInt(variables[index * HlFunction.INLINE_VARIABLE_STRIDE]));
	}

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
		collectLocations(fn, debugDistinct, debugOrder);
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
		var packedAssignments = fn.packedDebugAssignments, registers = fn.registers, made = entry.requests;
		var payloadSize = 8
			+ 4 + registers.length * 4
			+ body.storedSize()
			+ 4 + debugOrder.length * (LOCATION_INTS * 4)
			+ 4 + fn.inlineVariables.length * 4
			+ 4 + debugRuns.length * 4
			+ 4 + packedAssignments.length * 4
			+ 4 + made.length * 4
			+ 4 + made.length * 4;
		if (rawScratch.length < payloadSize)
			rawScratch = std.bytes.Bytes.alloc(payloadSize + (payloadSize >> 2));
		var buf = rawScratch, pos = 0;
		inline function putInt(value:Int):Void {
			buf.setInt32(pos, value);
			pos += 4;
		}
		inline function putInts(values:std.collections.ReadonlyArray<Int>):Void {
			putInt(values.length);
			for (value in values)
				putInt(value);
		}
		putInt(fn.type);
		putInt(fn.functionIndex);
		putInts(registers);
		pos = body.writeTo(buf, pos);
		putInt(debugOrder.length);
		for (location in debugOrder) {
			if (location.located) {
				putInt(anchors.numberOf(location.anchor));
				putInt(location.line);
				putInt(location.column);
				putInt(location.endLine);
				putInt(location.endColumn);
				putInt(location.start);
				putInt(location.end);
				putInt(location.flags);
				putInt(location.generatedText ? 1 : 0);
			} else
				for (field in 0...LOCATION_INTS - 2)
					putInt(field == 0 ? -1 : 0);
			if (location.isInlined()) {
				putInt(names.numberOf(location.inlinedFunction()));
				putInt(debugDistinct.get(location.inlinedAt().toInt()) ?? 0);
			} else {
				putInt(-1);
				putInt(-1);
			}
		}
		var variables = fn.inlineVariables;
		putInt(variables.length);
		for (index in 0...variables.length)
			putInt(switch index % HlFunction.INLINE_VARIABLE_STRIDE {
				case 0: debugDistinct.get(variables[index]) ?? 0;
				case 1: names.numberOf(variables[index]);
				default: variables[index];
			});
		putInts(debugRuns);
		putInt(Math.trunc(packedAssignments.length / 3));
		for (value in packedAssignments)
			putInt(value);
		var requestCount = made.length;
		putInt(requestCount);
		for (index in 0...requestCount)
			putInt(requests.numberOf(made.key(index)));
		putInt(requestCount);
		for (index in 0...requestCount)
			putInt(made.answer(index, requestCount));
		#if hl
		if (payloadSize >= COMPRESS_THRESHOLD) {
			var maxPacked = std.compression.Lz4Block.maxCompressedSize(payloadSize);
			if (packedScratch.length < maxPacked)
				packedScratch = std.bytes.Bytes.alloc(maxPacked + (maxPacked >> 2));
			var packedSize = std.compression.Lz4Block.compressInto(buf, payloadSize, packedScratch,
				std.compression.Lz4Block.FAST);
			if (packedSize > 0 && packedSize < payloadSize) {
				output.int(payloadSize);
				var view = std.bytes.Bytes.view(packedScratch, 0, packedSize);
				output.bytes(view);
				return;
			}
		}
		#end
		output.int(0);
		var rawView = std.bytes.Bytes.view(buf, 0, payloadSize);
		output.bytes(rawView);
	}

	/** Reads an entry `write` wrote. */
	public function read(input:QueryStoreReader):HlLoweredFunction
		return readWith(input, requests.loadedIds(), anchors.loadedIds(), names.loadedIds());

	/**
	 * Captures the loaded request, anchor, and function tables of the segment being loaded, returning a decoder that works
	 * lazily after `finishLoad`.
	 */
	public function segmentReader():(QueryStoreReader, Int) -> HlLoweredFunction {
		var requestIds = requests.loadedIds(),
			anchorIds = anchors.loadedIds(),
			nameIds = names.loadedIds(),
			functionSegment = functions.currentSegment();
		return (input, _) -> functions.withSegment(functionSegment,
			() -> readWith(input, requestIds, anchorIds, nameIds));
	}

	function readWith(input:QueryStoreReader, requestIds:Array<Int>, anchorIds:Array<Int>,
			nameIds:Array<Int>):HlLoweredFunction {
		var name = input.text(), source = functions.loadedAt(input.int());
		var uncompressedSize = input.int();
		if (uncompressedSize < 0)
			throw new InternalError("invalid uncompressed HL lowered size in query store");
		var raw = input.bytesInPlace();
		var payload = if (uncompressedSize > 0) {
			#if hl
			std.compression.Lz4Block.decompress(raw, 0, raw.length, uncompressedSize);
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
		var type = nextInt(), functionIndex = nextInt(), registers = nextInts();
		var body = HlBody.readFrom(payload, pos, limit, uncompressedSize == 0);
		pos += body.storedSize();
		var orderCount = nextInt();
		if (orderCount < 0)
			throw new InternalError("invalid debug location count in query store");
		var order:Array<HlDebugLocation> = [];
		for (entry in 0...orderCount) {
			var anchorNumber = nextInt(),
				line = nextInt(),
				column = nextInt(),
				endLine = nextInt(),
				endColumn = nextInt(),
				start = nextInt(),
				end = nextInt(),
				flags = nextInt(),
				generatedText = nextInt() != 0,
				from = nextInt(),
				call = nextInt();
			var position = anchorNumber < 0
				? compiler.ir.IrPosition.make(false, 0, 0, 0, 0, 0, 0, 0, false, null)
				: compiler.ir.IrPosition.make(true, StoreNumbers.idAt(anchorIds, anchorNumber), start, end, line,
				column,
				endLine, endColumn, generatedText, flags == 1 ? HlDebugLocation.GENERATED : null);
			if (from >= 0) {
				if (call < 0 || call >= entry)
					throw new InternalError("invalid inline site in query store");
				position = position.inlinedFrom(StoreNumbers.idAt(nameIds, from),
					compiler.ir.IrPosition.ofInt(order[call].toInt()));
			}
			order.push(HlDebugLocation.fromInt(position.toInt()));
		}
		var variables = nextInts();
		for (index in 0...variables.length)
			switch index % HlFunction.INLINE_VARIABLE_STRIDE {
				case 0:
					if (variables[index] < 0 || variables[index] >= order.length)
						throw new InternalError("invalid inline variable in query store");
					variables[index] = order[variables[index]].toInt();
				case 1: variables[index] = StoreNumbers.idAt(nameIds, variables[index]);
				default:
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
		if (assignCount < 0 || pos + assignCount * 12 > limit)
			throw new InternalError("invalid debug assignment count in query store");
		var assignments:Null<Array<Int>> = null;
		if (assignCount > 0) {
			var total = assignCount * 3;
			assignments = [];
			assignments.resize(total);
			for (i in 0...total)
				assignments[i] = nextInt();
		}
		var fn = HlFunction.ofBody(type, functionIndex, registers, body, locations, null, assignments, variables);
		var keyCount = nextInt();
		if (keyCount < 0)
			throw new InternalError("invalid request key count in query store");
		var keys = [for (_ in 0...keyCount) StoreNumbers.idAt(requestIds, nextInt())];
		var answers = nextInts();
		return HlLoweredFunction.recorded(name, source, fn, keys, answers);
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
		pending = names.take(output);
		for (id in pending)
			output.text(compiler.ir.IrSymbol.at(id).name);
		rawScratch = std.bytes.Bytes.alloc(0);
		#if hl
		packedScratch = std.bytes.Bytes.alloc(0);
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
		for (_ in 0...names.loading(input, independentLoad))
			names.loaded(compiler.ir.IrSymbol.of(input.text()).id);
	}

	function restart():Void {
		requests.restart();
		anchors.restart();
		names.restart();
	}

	function finishLoad():Void {
		requests.finishLoad();
		anchors.finishLoad();
		names.finishLoad();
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

	public var rawScratch = std.bytes.Bytes.alloc(16384);
	public var packedScratch = std.bytes.Bytes.alloc(16384);
	public final debugDistinct = new Map<Int, Int>();
	public final debugOrder:Array<HlDebugLocation> = [];
	public final debugRuns:Array<Int> = [];
	var slab = std.bytes.Bytes.alloc(SLAB_SIZE);
	var slabPos = 0;
	public var lastUncompressedSize = 0;
	public var lastSlab:Null<std.bytes.Bytes> = null;
	public var lastOffset = 0;
	public var lastLength = 0;

	public function new() {}

	public inline function emitIntoSlab(src:std.bytes.Bytes, len:Int):Void {
		if (slabPos + len > slab.length) {
			slab = std.bytes.Bytes.alloc(len > SLAB_SIZE ? len : SLAB_SIZE);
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
