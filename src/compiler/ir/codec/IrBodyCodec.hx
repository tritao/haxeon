package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.ir.codec.IrIdentities.IrIdentityReader;
import compiler.ir.codec.IrIdentities.IrIdentityWriter;
import compiler.ir.IrBody;
import compiler.ir.IrBody.IrBodyColumns;
import compiler.ir.IrByteColumn;
import compiler.ir.IrColumn;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrFunction.IrRetention;
import compiler.ir.IrFunction.IrValueArraySlotOperation;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import std.bytes.Bytes;

/**
 * A function's body as bytes (ADR 0025, 6 and 7; `docs/design/IR_CORE_COLUMNS.md`, step 5): a header, a table of sections, and
 * the sections, each a column of little-endian 32-bit integers (or 64-bit floats, or bytes) starting on an 8-byte boundary, so
 * a reader can take a column where it lies. The rows are written in block order, so rows that edits unlinked are not written
 * and two bodies with the same rows in the same blocks write the same bytes.
 *
 * No id of this process is written. What a row holds by id (a type, a symbol, a source anchor, a position) is an index into
 * identity tables (`IrIdentityWriter`), which hold the types, texts and fields themselves; reading gives each index this
 * process's id. A body that stands alone holds its tables in its identity sections; the bodies of one file share one table
 * written beside them (`writeShared`), so each identity is written and resolved once per file (ADR 0025, 3).
 *
 * `fingerprint` writes what the function does and nothing of where it came from: no name, value names, positions or debug
 * bindings, and lambda ordinals left out of every name (`IrTypeCodec.withoutOrdinals`). Its bytes are hashed, never read back.
 */
@:allow(compiler.ir.codec)
class IrBodyCodec {
	public static inline final MAGIC = 0x43425249; // "IRBC", little-endian
	public static inline final VERSION = 17;
	public static inline final HEADER_WORDS = 4;

	// What a file holds: a body with its tables, a fingerprint, a body naming a shared table, or a shared table alone.
	public static inline final IDENTIFIED = 0;
	public static inline final FINGERPRINT = 1;
	public static inline final SHARED = 2;
	public static inline final IDENTITIES = 3;

	// Sections, in the order of the section table.
	public static inline final META = 0;
	public static inline final KIND = 1;
	public static inline final STRING_ENDS = 2;
	public static inline final STRING_BYTES = 3;
	public static inline final TYPE_ENDS = 4;
	public static inline final TYPE_BYTES = 5;
	public static inline final SYMBOLS = 6;
	public static inline final ANCHORS = 7;
	public static inline final POSITION_TABLE = 8;
	public static inline final VALUE_TYPES = 9;
	public static inline final VALUE_NAMES = 10;
	public static inline final ARGUMENTS = 11;
	public static inline final BLOCK_IDS = 12;
	public static inline final BLOCK_ROWS = 13;
	public static inline final OPCODES = 14;
	public static inline final OUTPUTS = 15;
	public static inline final OPERAND_ENDS = 16;
	public static inline final OPERANDS = 17;
	public static inline final AUXES = 18;
	public static inline final INTS = 19;
	public static inline final FLOATS = 20;
	public static inline final STRINGS = 21;
	public static inline final POSITIONS = 22;
	public static inline final BINDINGS = 23;
	public static inline final SECTIONS = 24;

	/**
	 * The integers per entry of `POSITION_TABLE`: flags, reason, anchor, start, end, line, column, end line, end column, and of
	 * an inlined position the name of the function it was inlined from and the entry of the call (`IrPosition.inlinedInto`),
	 * which is an earlier one.
	 */
	public static inline final POSITION_STRIDE = 11;

	/**
	 * The integers per binding of `BINDINGS`: identity, name, value, anchor, scope start, scope end. A binding of an inlined
	 * function's variable has the anchor -1 and for its scope start the entry of its marker in `POSITION_TABLE`.
	 */
	public static inline final BINDING_STRIDE = 6;

	public static inline final LOCATED = 1;
	public static inline final GENERATED_TEXT = 2;
	public static inline final GENERATED = 4;
	public static inline final INLINED = 8;

	/** The bytes of `fn`'s body, everything it holds. */
	public static function encode(fn:IrFunction):Bytes
		return new IrBodyCodec(new IrIdentityWriter(false, false), false).alone(fn.encodedBody());

	/**
	 * Writes `body` to `output` as bytes (`QueryStoreWriter.bytes`), naming identities by their indices in `identities`, which is
	 * written once for every such body. The body is laid out where `output` keeps it.
	 */
	public static function writeShared(body:IrBody, identities:IrIdentityWriter,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var codec = new IrBodyCodec(identities, true);
		output.laidOut(codec.measure(body), codec.fill);
	}

	/** Writes every body of `bodies` to `output` with `identities`, reusing one codec across the batch. */
	public static function writeSharedAll(bodies:Array<IrBody>, identities:IrIdentityWriter,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var codec = new IrBodyCodec(identities, true), fill = codec.fill;
		for (body in bodies)
			output.laidOut(codec.measure(body), fill);
	}

	/** Minimum body size in bytes to attempt per-body LZ4 compression in `writeSharedCompressed`. */
	static inline final COMPRESS_THRESHOLD = 128;

	/** Three opcode words follow each compact header, after its arguments. */
	public static inline final OPCODE_SET_BYTES = 12;

	/** Five metadata words, a kind length and at least one tag, an argument count,
	 * three words per argument and three opcode words. Variable kind payloads may add more. */
	static function headerBuffer(bodies:Array<IrBody>):Array<Int> {
		var words = 11 * bodies.length;
		for (body in bodies)
			words += 3 * body.argumentCount();
		var headers:Array<Int> = [];
		headers.reserve(words);
		return headers;
	}

	static function appendOpcodeSet(headers:Array<Int>, body:IrBody):Void {
		headers.push(body.opcodeSet0);
		headers.push(body.opcodeSet1);
		headers.push(body.opcodeSet2);
	}

	static inline final PARALLEL_MIN_BODIES = 64;
	static inline final PARALLEL_BATCH_SIZE = 4096;

	/**
	 * Writes every body of `bodies` to `output` with `identities`, compressing bodies of at least `COMPRESS_THRESHOLD` bytes
	 * individually with LZ4 fast mode (reusing scratch buffers across the batch), followed by a compact uncompressed header
	 * table so `decodeSharedHeader` can construct `IrFunction` metadata at load time without decompressing any body.
	 *
	 * When multiple worker threads are available on HashLink, encodes and compresses in bounded batches using a 3-phase
	 * pipeline: Phase 1 interns all identities on the main thread in exact deterministic order; Phase 2 encodes and
	 * LZ4-compresses each body in parallel using read-only identity lookups; Phase 3 writes the compressed payloads in order.
	 */
	public static function writeSharedCompressed(bodies:Array<IrBody>, identities:IrIdentityWriter,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		#if hl
		var threads = bodies.length >= PARALLEL_MIN_BODIES ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads > 1) {
			writeSharedCompressedParallel(bodies, identities, output, threads);
			return;
		}
		#end
		var codec = new IrBodyCodec(identities, true), fill = codec.fill;
		var rawScratch = std.bytes.Bytes.alloc(0), packedScratch = std.bytes.Bytes.alloc(0);
		var headers = headerBuffer(bodies);
		for (body in bodies) {
			var size = codec.measure(body);
			if (compiler.core.HostCompression.available && size >= COMPRESS_THRESHOLD) {
				if (rawScratch.length < size)
					rawScratch = std.bytes.Bytes.alloc(size + (size >> 2));
				codec.fill(rawScratch, 0);
				var maxPacked = compiler.core.HostCompression.maxCompressedSize(size);
				if (packedScratch.length < maxPacked)
					packedScratch = std.bytes.Bytes.alloc(maxPacked + (maxPacked >> 2));
				var packedSize = compiler.core.HostCompression.compressInto(rawScratch, size, packedScratch,
					compiler.core.HostCompression.FAST);
				if (packedSize > 0 && packedSize < size) {
					output.int(size);
					var view = std.bytes.Bytes.view(packedScratch, 0, packedSize);
					output.bytes(view);
				} else {
					output.int(0);
					output.laidOut(size, (target, base) -> target.blit(base, rawScratch, 0, size));
				}
			} else {
				output.int(0);
				output.laidOut(size, fill);
			}
			headers.push(codec.meta[0]);
			headers.push(codec.meta[1]);
			headers.push(codec.meta[2]);
			headers.push(codec.meta[3]);
			headers.push(codec.meta[4]);
			headers.push(codec.kind.length);
			for (value in codec.kind)
				headers.push(value);
			var argCount = body.argumentCount();
			headers.push(argCount);
			for (index in 0...argCount) {
				var id = body.argument(index);
				headers.push(id);
				headers.push(codec.string(body.valueName(id)));
				headers.push(codec.type(body.valueTypeId(id)));
			}
			appendOpcodeSet(headers, body);
		}
		output.laidOut(headers.length * 4, (target, base) -> {
			for (index in 0...headers.length)
				target.setInt32(base + index * 4, headers[index]);
		});
	}

	#if hl
	static function writeSharedCompressedParallel(bodies:Array<IrBody>, identities:IrIdentityWriter,
			output:compiler.query.QueryStore.QueryStoreWriter, threads:Int):Void {
		var preCodec = new IrBodyCodec(identities, true);
		var capacity = bodies.length < PARALLEL_BATCH_SIZE ? bodies.length : PARALLEL_BATCH_SIZE;
		var batchMeta:Array<Int> = [];
		batchMeta.resize(capacity * 5);
		var batchKindStarts:Array<Int> = [];
		batchKindStarts.resize(capacity);
		var batchKindLens:Array<Int> = [];
		batchKindLens.resize(capacity);
		var batchKindData:Array<Int> = [];
		var batchUncompressed:Array<Int> = [];
		batchUncompressed.resize(capacity);
		var batchSlabs:Array<Null<Bytes>> = [];
		batchSlabs.resize(capacity);
		var batchOffsets:Array<Int> = [];
		batchOffsets.resize(capacity);
		var batchLengths:Array<Int> = [];
		batchLengths.resize(capacity);
		var batchMissing:Array<Null<MissingIdentities>> = [];
		batchMissing.resize(capacity);
		var headers = headerBuffer(bodies);
		var total = bodies.length;
		var batchStart = 0;
		while (batchStart < total) {
			var batchEnd = batchStart + PARALLEL_BATCH_SIZE;
			if (batchEnd > total)
				batchEnd = total;
			var batchCount = batchEnd - batchStart;
			batchKindData.truncate(0);
			// Step 1 (main thread): intern only each body's meta (name, result) and kind.
			for (localIdx in 0...batchCount)
				preCodec.internMetaAndKind(bodies[batchStart + localIdx], batchMeta, localIdx * 5, batchKindData,
					batchKindStarts, batchKindLens, localIdx);
			// Step 2 (parallel workers): optimistically encode + LZ4-compress using read-only identity lookups.
			// Bodies that hit any unseen identity record their missing IDs for deterministic main-thread interning.
			var start = batchStart;
			var metaData = batchMeta;
			var kindData = batchKindData;
			var kindStarts = batchKindStarts;
			var kindLens = batchKindLens;
			var uncompressedOut = batchUncompressed;
			var slabsOut = batchSlabs;
			var offsetsOut = batchOffsets;
			var lengthsOut = batchLengths;
			var missingOut = batchMissing;
			compiler.core.Parallel.forEachWith(batchCount, threads, () -> new SharedCompressWorker(identities),
				(localIdx, worker) -> {
					worker.tryEncodeAndCompress(bodies[start + localIdx], metaData, localIdx * 5, kindData,
						kindStarts[localIdx], kindLens[localIdx]);
					uncompressedOut[localIdx] = worker.lastUncompressedSize;
					slabsOut[localIdx] = worker.lastSlab;
					offsetsOut[localIdx] = worker.lastOffset;
					lengthsOut[localIdx] = worker.lastLength;
					missingOut[localIdx] = worker.lastMissing;
				}, 64);
			// Step 3 (main thread): deterministically intern missing IDs in body order, collect retry indices, and append headers.
			var retryIndices:Array<Int> = [];
			for (localIdx in 0...batchCount) {
				var missing = batchMissing[localIdx];
				if (missing != null) {
					var mTypes = missing.types;
					if (mTypes != null)
						for (t in mTypes)
							identities.type(t);
					var mStrings = missing.strings;
					if (mStrings != null)
						for (s in mStrings)
							identities.string(s);
					var mSymbols = missing.symbols;
					if (mSymbols != null)
						for (sym in mSymbols)
							identities.symbol(sym);
					var mAnchors = missing.anchors;
					if (mAnchors != null)
						for (a in mAnchors)
							identities.anchor(a);
					var mPositions = missing.positions;
					if (mPositions != null)
						for (p in mPositions)
							identities.internPositionId(p);
					batchMissing[localIdx] = null;
					retryIndices.push(localIdx);
				}
			}
			for (localIdx in 0...batchCount) {
				var body = bodies[batchStart + localIdx];
				var metaBase = localIdx * 5;
				headers.push(batchMeta[metaBase]);
				headers.push(batchMeta[metaBase + 1]);
				headers.push(batchMeta[metaBase + 2]);
				headers.push(batchMeta[metaBase + 3]);
				headers.push(batchMeta[metaBase + 4]);
				var kindStart = batchKindStarts[localIdx], kindLen = batchKindLens[localIdx];
				headers.push(kindLen);
				for (k in 0...kindLen)
					headers.push(batchKindData[kindStart + k]);
				var argCount = body.argumentCount();
				headers.push(argCount);
				for (index in 0...argCount) {
					var id = body.argument(index);
					headers.push(id);
					headers.push(identities.knownString(body.valueName(id)));
					headers.push(identities.knownType(body.valueTypeId(id)));
				}
				appendOpcodeSet(headers, body);
			}
			// Step 4 (parallel workers): encode + LZ4-compress only the bodies that had unseen identities in Step 2.
			var retryCount = retryIndices.length;
			if (retryCount > 0) {
				// Retry indices are unique and the first pass has joined. Fill its missing slots directly.
				var retryThreads = retryCount >= PARALLEL_MIN_BODIES ? threads : 1;
				compiler.core.Parallel.forEachWith(retryCount, retryThreads,
					() -> new SharedCompressWorker(identities), (rIdx, worker) -> {
						var localIdx = retryIndices[rIdx];
						worker.encodeAndCompressExact(bodies[start + localIdx], metaData, localIdx * 5, kindData,
							kindStarts[localIdx], kindLens[localIdx]);
						uncompressedOut[localIdx] = worker.lastUncompressedSize;
						slabsOut[localIdx] = worker.lastSlab;
						offsetsOut[localIdx] = worker.lastOffset;
						lengthsOut[localIdx] = worker.lastLength;
					}, 64);
			}
			// Step 5 (main thread): emit compressed payloads sequentially in exact deterministic order.
			for (localIdx in 0...batchCount) {
				var slab = batchSlabs[localIdx];
				if (slab == null)
					throw new InternalError("missing encoded IR body payload");
				output.int(batchUncompressed[localIdx]);
				output.bytesSlice(slab, batchOffsets[localIdx], batchLengths[localIdx]);
				batchSlabs[localIdx] = null;
			}
			batchStart = batchEnd;
		}
		output.laidOut(headers.length * 4, (target, base) -> {
			for (index in 0...headers.length)
				target.setInt32(base + index * 4, headers[index]);
		});
	}
	#end

	/**
	 * The function described by the compact header at byte offset `headerOffset` in `headers` (written by
	 * `writeSharedCompressed`), without decoding or decompressing the body: `source` supplies the opcode set and the body.
	 */
	public static function decodeSharedHeader(headers:Bytes, headerOffset:Int, identities:IrIdentityReader,
			source:compiler.ir.IrFunction.IrBodySource):IrFunction {
		var name = identities.text(headers.getInt32(headerOffset));
		var result = IrTypeIds.type(identities.type(headers.getInt32(headerOffset + 4)));
		var inlineHint = IrBodyReader.flag(headers.getInt32(headerOffset + 8));
		var retention:IrRetention = headers.getInt32(headerOffset + 12);
		var nonNullMask = headers.getInt32(headerOffset + 16);
		var kindLen = headers.getInt32(headerOffset + 20);
		var kind:IrFunctionKind = if (kindLen == 1) {
			switch (headers.getInt32(headerOffset + 24)) {
				case 0: Ordinary;
				case 5: SourceLambda;
				case 6: IterationAdapter;
				case 7: GeneratedHelper;
				case 10: WasmClosureRestore;
				case 17: DefaultArgumentsEntry;
				default:
					new IrKindReader(identities, [headers.getInt32(headerOffset + 24)]).read();
			}
		} else {
			var kindInts:Array<Int> = [];
			kindInts.resize(kindLen);
			for (i in 0...kindLen)
				kindInts[i] = headers.getInt32(headerOffset + 24 + i * 4);
			new IrKindReader(identities, kindInts).read();
		};
		var argAt = headerOffset + 24 + kindLen * 4;
		var argCount = headers.getInt32(argAt);
		argAt += 4;
		var arguments:Array<compiler.ir.Ir.IrValue> = [];
		if (argCount > 0) {
			var argSlots:Array<Null<compiler.ir.Ir.IrValue>> = [];
			argSlots.resize(argCount);
			for (i in 0...argCount) {
				var id = headers.getInt32(argAt);
				var argName = identities.text(headers.getInt32(argAt + 4));
				var argType = IrTypeIds.type(identities.type(headers.getInt32(argAt + 8)));
				argAt += 12;
				argSlots[i] = new compiler.ir.Ir.IrValue(id, argName, argType);
			}
			arguments = cast argSlots;
		}
		return IrFunction.ofStored(name, arguments, result, inlineHint, retention, kind, source, nonNullMask);
	}

	/** The function these bytes (from `encode`) are, its body frozen. */
	public static function decode(bytes:Bytes):IrFunction
		return IrFunction.ofBody(decodeBody(bytes));

	/** The frozen body these bytes (from `encode`) are. */
	public static function decodeBody(bytes:Bytes):IrBody
		return new IrBodyReader(bytes, null).read();

	/** The frozen body these bytes (from `writeShared`) are, naming identities in `identities` (`IrIdentityReader.of`). */
	public static function decodeShared(bytes:Bytes, identities:IrIdentityReader):IrBody
		return new IrBodyReader(bytes, identities).read();

	/**
	 * The function these bytes (from `writeShared`) are, made from what the body's header holds (its name, signature and kind)
	 * without decoding the body: `decode` gives the body at the first read of it (`IrFunction.ofStored`).
	 */
	public static function decodeSharedFunction(bytes:Bytes, identities:IrIdentityReader,
			@:escaping decode:() -> IrBody):IrFunction
		return new IrBodyReader(bytes, identities).readFunction(decode);

	/**
	 * Identifies what a function does, leaving out its name and where its code came from: two functions with the same fingerprint
	 * run the same code, wherever their source sits and whatever they are called. Lambda ordinals are left out of the names it
	 * mentions, so a lambda that only moved among its siblings keeps its fingerprint even though its environment and nested
	 * lambdas are renamed with it (see `LambdaAlignment`).
	 */
	public static function codeFingerprint(fn:IrFunction):String
		return std.encoding.Base64
			.encode(std.crypto.Sha256.digest(new IrBodyCodec(new IrIdentityWriter(true, false), false)
			.alone(fn.encodedBody())));

	final fingerprint:Bool;
	final identities:IrIdentityWriter;

	/** Whether `identities` is a file's table, written apart, rather than this body's own. */
	final shared:Bool;

	/** The body `measure` measured, which `fill` writes. */
	var body:Null<IrBody> = null;

	/** Each section's entries, and where it starts (`place`). */
	final lengths:Array<Int> = [for (_ in 0...SECTIONS) 0];

	final offsets:Array<Int> = [for (_ in 0...SECTIONS) 0];

	/** Whether each value is written: those the linked rows, the arguments and the bindings name. */
	var named:Array<Bool> = [];

	var namedLength = 0;

	/** The `META` and `KIND` sections, made by `measure`: they name identities first, as the order of the tables requires. */
	final meta:Array<Int> = [];

	final kind:Array<Int> = [];

	/** While `fill` writes: its bytes, where the pools start in them, and how many entries each pool has. */
	var target:Bytes = std.bytes.Bytes.alloc(0);

	var intsAt = 0;
	var floatsAt = 0;
	var stringsAt = 0;
	var ints = 0;
	var floats = 0;
	var strings = 0;
	#if hl
	var tryMissing:Null<MissingIdentities> = null;
	#end

	function new(identities:IrIdentityWriter, shared:Bool) {
		this.identities = identities;
		this.shared = shared;
		fingerprint = identities.fingerprint;
	}

	/**
	 * Counts what `body` writes and lays its sections out, the identity sections empty; gives the size. Only the rows in block order
	 * are written, and only the values they, the arguments and the bindings name.
	 */
	function measure(body:IrBody):Int {
		this.body = body;
		var limit = body.valueLimit();
		var named = this.named;
		if (named.length < limit)
			named.resize(limit);
		for (index in 0...limit)
			named[index] = false;
		this.namedLength = limit;
		meta.truncate(0);
		kind.truncate(0);
		for (index in 0...body.argumentCount())
			named[body.argument(index)] = true;
		var rows = 0, operands = 0, ints = 0, floats = 0, strings = 0;
		if (!body.edited) {
			rows = body.rowLimit();
			operands = body.operandPoolLength;
			for (row in 0...rows) {
				var output = body.output(row);
				if (output.exists())
					named[output] = true;
			}
			for (index in 0...operands)
				named[body.operandPoolCell(index)] = true;
			if (body.floats.length > 0 || body.hasStrings() || body.intsLength > 0) {
				for (row in 0...rows) {
					var op:IrOpcode = body.opcodeAt(row);
					switch op.aux() {
						case FloatIndex: floats++;
						case StringIndex: strings++;
						case IntRun, SymbolRun, SymbolPair: ints += body.runLength(row);
						case Plain, TypeId, SymbolId, SymbolFlag:
					}
				}
			}
		} else {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					rows++;
					var output = body.output(row);
					if (output.exists())
						named[output] = true;
					var count = body.operandCount(row);
					operands += count;
					for (operand in 0...count)
						named[body.operand(row, operand)] = true;
					switch body.opcode(row).aux() {
						case FloatIndex: floats++;
						case StringIndex: strings++;
						case IntRun, SymbolRun, SymbolPair: ints += body.runLength(row);
						case Plain, TypeId, SymbolId, SymbolFlag:
					}
					row = body.nextRow(row);
				}
			}
		}
		if (!fingerprint)
			for (index in 0...body.bindingCount())
				named[body.bindingValue(index)] = true;

		meta.push(fingerprint ? -1 : string(body.name));
		meta.push(type(body.result));
		meta.push(body.inlineHint ? 1 : 0);
		meta.push(body.retention);
		meta.push(body.nonNullMask);
		writeKind(kind, body.kind);

		lengths[META] = meta.length;
		lengths[KIND] = kind.length;
		lengths[VALUE_TYPES] = limit;
		lengths[VALUE_NAMES] = fingerprint ? 0 : limit;
		lengths[ARGUMENTS] = body.argumentCount();
		lengths[BLOCK_IDS] = lengths[BLOCK_ROWS] = body.blockCount();
		lengths[OPCODES] = lengths[OUTPUTS] = lengths[OPERAND_ENDS] = lengths[AUXES] = rows;
		lengths[OPERANDS] = operands;
		lengths[INTS] = ints;
		lengths[FLOATS] = floats;
		lengths[STRINGS] = strings;
		lengths[POSITIONS] = fingerprint ? 0 : rows;
		lengths[BINDINGS] = fingerprint ? 0 : body.bindingCount() * BINDING_STRIDE;
		return place(lengths, offsets);
	}

	/** Writes the body `measure` measured into `bytes` from `base`, as `measure` laid it out (`QueryStoreWriter.laidOut`). */
	function fill(bytes:Bytes, base:Int):Void {
		var body = this.body;
		if (body == null)
			throw new InternalError("an IR body written before it was measured");
		var named = this.named;
		writeHead(bytes, base, shared ? SHARED : fingerprint ? FINGERPRINT : IDENTIFIED, lengths, offsets);
		var at = base + offsets[META];
		for (value in meta) {
			bytes.setInt32(at, value);
			at += 4;
		}
		at = base + offsets[KIND];
		for (value in kind) {
			bytes.setInt32(at, value);
			at += 4;
		}

		var types = base + offsets[VALUE_TYPES], names = base + offsets[VALUE_NAMES];
		for (id in 0...namedLength) {
			if (!named[id]) {
				bytes.setInt32(types + id * 4, -1);
				if (!fingerprint)
					bytes.setInt32(names + id * 4, -1);
				continue;
			}
			var typeId = body.valuesCell(id << 1);
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			bytes.setInt32(types + id * 4, type(typeId));
			if (!fingerprint)
				bytes.setInt32(names + id * 4, string(body.valueName(IrValueId.of(id))));
		}
		var blockIds = base + offsets[BLOCK_IDS],
			blockRows = base + offsets[BLOCK_ROWS],
			opcodes = base + offsets[OPCODES],
			outputs = base + offsets[OUTPUTS],
			operandEnds = base + offsets[OPERAND_ENDS],
			operands = base + offsets[OPERANDS],
			auxes = base + offsets[AUXES],
			positions = fingerprint ? 0 : base + offsets[POSITIONS];
		target = bytes;
		intsAt = base + offsets[INTS];
		floatsAt = base + offsets[FLOATS];
		stringsAt = base + offsets[STRINGS];
		ints = 0;
		floats = 0;
		strings = 0;
		if (!body.edited) {
			body.writeColumnTo(IrBody.ARGUMENT_IDS, bytes, base + offsets[ARGUMENTS]);
			var blockCount = body.numBlocks;
			for (block in 0...blockCount) {
				var bBase = block * 3, first = body.blocksCell(bBase + 1);
				bytes.setInt32(blockIds + block * 4, body.blocksCell(bBase));
				bytes.setInt32(blockRows + block * 4, first < 0 ? 0 : body.blocksCell(bBase + 2) - first + 1);
			}
			body.writeOpcodesTo(bytes, opcodes);
			body.writeColumnTo(IrBody.OPERAND_POOL, bytes, operands);
			var rowCount = body.rowLimit();
			if (!fingerprint) {
				for (row in 0...rowCount) {
					var rowAt = row * 4;
					bytes.setInt32(outputs + rowAt, body.output(row));
					bytes.setInt32(operandEnds + rowAt, body.operandEnd(row));
					bytes.setInt32(auxes + rowAt, aux(body, row));
					bytes.setInt32(positions + rowAt,
						identities.position(body.position(row)));
				}
			} else {
				for (row in 0...rowCount) {
					var rowAt = row * 4;
					bytes.setInt32(outputs + rowAt, body.output(row));
					bytes.setInt32(operandEnds + rowAt, body.operandEnd(row));
					bytes.setInt32(auxes + rowAt, aux(body, row));
				}
			}
		} else {
			at = base + offsets[ARGUMENTS];
			for (index in 0...body.argumentCount())
				bytes.setInt32(at + index * 4, body.argument(index));
			var written = 0, operandCount = 0;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), first = written;
				while (row >= 0) {
					var rowAt = written * 4;
					bytes.set(opcodes + written, body.opcode(row));
					bytes.setInt32(outputs + rowAt, body.output(row));
					for (operand in 0...body.operandCount(row))
						bytes.setInt32(operands + 4 * operandCount++, body.operand(row, operand));
					bytes.setInt32(operandEnds + rowAt, operandCount);
					bytes.setInt32(auxes + rowAt, aux(body, row));
					if (!fingerprint)
						bytes.setInt32(positions + rowAt, identities.position(body.position(row)));
					written++;
					row = body.nextRow(row);
				}
				bytes.setInt32(blockIds + block * 4, body.blockId(block));
				bytes.setInt32(blockRows + block * 4, written - first);
			}
		}
		if (!fingerprint) {
			at = base + offsets[BINDINGS];
			for (index in 0...body.bindingCount()) {
				bytes.setInt32(at, string(body.bindingIdentity(index)));
				bytes.setInt32(at + 4, string(body.bindingName(index)));
				bytes.setInt32(at + 8, body.bindingValue(index));
				if (body.isInlineBinding(index)) {
					bytes.setInt32(at + 12, IrBody.INLINE_ANCHOR);
					bytes.setInt32(at + 16, identities.position(body.inlineBindingMarker(index)));
				} else {
					bytes.setInt32(at + 12, anchor(body.bindingAnchor(index)));
					bytes.setInt32(at + 16, body.bindingScopeStart(index));
				}
				bytes.setInt32(at + 20, body.bindingScopeEnd(index));
				at += 24;
			}
		}
	}

	/**
	 * The bytes of `body` with its identity tables: the body is written as if they were empty, then moved after them once its
	 * writing filled them. The sections after the tables start on 8-byte boundaries wherever they begin, so the move is one copy.
	 */
	function alone(body:IrBody):Bytes {
		var size = measure(body), written = std.bytes.Bytes.alloc(size);
		fill(written, 0);
		var from = offsets[VALUE_TYPES];
		identities.measure(lengths);
		var total = place(lengths, offsets), result = std.bytes.Bytes.alloc(total);
		writeHead(result, 0, fingerprint ? FINGERPRINT : IDENTIFIED, lengths, offsets);
		result.blit(offsets[META], written, offsets[META], from - offsets[META]);
		identities.fill(result, 0, offsets);
		result.blit(offsets[VALUE_TYPES], written, from, size - from);
		return result;
	}

	/** Row `row`'s auxiliary field, its ids made indices into the identity sections and its pool entries written to the pools. */
	function aux(body:IrBody, row:Int):Int {
		var value = body.aux(row);
		return switch body.opcode(row).aux() {
			case Plain: value;
			case FloatIndex:
				target.setDouble(floatsAt + floats * 8, body.float(row));
				floats++;
			case StringIndex:
				target.setInt32(stringsAt + strings * 4, string(body.string(row)));
				strings++;
			case TypeId: type(value);
			case SymbolId: symbol(value);
			case SymbolFlag: symbol(value >> 1) << 1 | (value & 1);
			case IntRun:
				var start = ints;
				for (index in 0...body.runLength(row))
					poolInt(body.auxInt(row, index));
				start;
			case SymbolRun:
				var start = ints;
				poolInt(symbol(body.auxInt(row, 0)));
				for (index in 1...body.runLength(row))
					poolInt(body.auxInt(row, index));
				start;
			case SymbolPair:
				var start = ints;
				poolInt(symbol(body.auxInt(row, 0)));
				poolInt(symbol(body.auxInt(row, 1)));
				start;
		};
	}

	inline function poolInt(value:Int):Void {
		target.setInt32(intsAt + ints * 4, value);
		ints++;
	}

	/** A copy's original and its kind (`IrFunction.declarationOf`), the original's name left out of a fingerprint. */
	function writeCopy(out:Array<Int>, original:String, declaration:IrFunctionKind):Void {
		out.push(fingerprint ? -1 : string(original));
		writeKind(out, declaration);
	}

	function writeKind(out:Array<Int>, kind:IrFunctionKind):Void
		switch kind {
			case Ordinary:
				out.push(0);
			case ClosureAdapter(source, target):
				out.push(1);
				out.push(typeOf(source));
				out.push(typeOf(target));
			case ClosureCast(target):
				out.push(2);
				out.push(typeOf(target));
			case ClosureVarargs(target):
				out.push(3);
				out.push(typeOf(target));
			case GenericSpecialization(generic):
				out.push(4);
				// Which source function it copies is where its code came from, which a fingerprint leaves out.
				out.push(fingerprint ? -1 : string(generic));
			case SourceLambda:
				out.push(5);
			case IterationAdapter:
				out.push(6);
			case GeneratedHelper:
				out.push(7);
			case OptionalScalar(original, declaration):
				out.push(8);
				writeCopy(out, original, declaration);
			case NullableScalarArguments(scalarAbi):
				out.push(9);
				out.push(scalarAbi ? 1 : 0);
			case WasmClosureRestore:
				out.push(10);
			case ScalarArguments(original, declaration):
				out.push(11);
				writeCopy(out, original, declaration);
			case FreshArguments(original):
				out.push(26);
				out.push(fingerprint ? -1 : string(original));
			case ValueArraySlot(namespace, element, operation):
				out.push(12);
				// The namespace is a linkage identifier, not part of the helper's behavior.
				out.push(fingerprint ? 0 : namespace);
				out.push(typeOf(element));
				writeSlotOperation(out, operation);
			case EnumEquality(reflective):
				out.push(13);
				out.push(reflective ? 1 : 0);
			case EnumDynamicUnbox(type):
				out.push(14);
				out.push(typeOf(type));
			case EnumTagAdapter(type, box):
				out.push(15);
				out.push(typeOf(type));
				out.push(box ? 1 : 0);
			case DefaultArgumentsEntry:
				out.push(17);
			case Provider(subject, operation):
				out.push(16);
				out.push(typeOf(subject));
				out.push(string(operation));
			case ScalarClosure(type, role):
				out.push(18);
				out.push(typeOf(type));
				out.push(switch role {
					case SignatureCheck: 0;
					case Erase: 1;
					case Restore: 2;
					case ErasedCall: 3;
					case RestoredCall: 4;
				});
			case ValueLaneRuntime(role):
				out.push(19);
				out.push(switch role {
					case CapacityFor: 0;
					case Reserve: 1;
					case PrepareWrite: 2;
					case ClearElement: 3;
					case ClearRange: 4;
					case Move: 5;
					case Resize: 6;
					case Insert: 7;
					case RemoveAt: 8;
					case Copy: 9;
					case Slice: 10;
					case Concat: 11;
					case Splice: 12;
					case Reverse: 13;
				});
			case EnumDynamicBox(type, view):
				out.push(20);
				out.push(typeOf(type));
				out.push(view ? 1 : 0);
			case EnumDynamicTest(type, exact):
				out.push(21);
				out.push(typeOf(type));
				out.push(exact ? 1 : 0);
			case EnumDynamicEquality(reflective):
				out.push(22);
				out.push(reflective ? 1 : 0);
			case InlineEnumCase(type, role):
				out.push(23);
				out.push(typeOf(type));
				switch role {
					case Construct(constructor):
						out.push(0);
						out.push(constructor);
					case Field(constructor, field):
						out.push(1);
						out.push(constructor);
						out.push(field);
					case NullValue:
						out.push(2);
					case Index:
						out.push(3);
					case IsNull:
						out.push(4);
				}
			case OptionalField(owner, field, path, role):
				out.push(24);
				out.push(typeOf(owner));
				out.push(string(field));
				writePath(out, path);
				switch role {
					case FieldRead:
						out.push(0);
					case FieldWrite:
						out.push(1);
					case PlaceRead(unwrapped):
						out.push(2);
						out.push(unwrapped ? 1 : 0);
					case PlaceWrite:
						out.push(3);
					case PlaceMethod(method):
						out.push(4);
						out.push(string(method));
				}
			case NullableScalar(scalar, role):
				out.push(25);
				out.push(typeOf(scalar));
				switch role {
					case Require:
						out.push(0);
					case Equal:
						out.push(1);
					case Make:
						out.push(2);
					case Payload:
						out.push(3);
					case Normalize(size, signed):
						out.push(4);
						out.push(size);
						out.push(signed ? 1 : 0);
				}
		}

	function writeSlotOperation(out:Array<Int>, operation:IrValueArraySlotOperation):Void
		switch operation {
			case Read(slot, path, carrier):
				out.push(0);
				out.push(slot);
				writePath(out, path);
				out.push(carrier ? 1 : 0);
			case Write(slot, path, carrier):
				out.push(1);
				out.push(slot);
				writePath(out, path);
				out.push(carrier ? 1 : 0);
			case Check(path, includeSelf):
				out.push(2);
				writePath(out, path);
				out.push(includeSelf ? 1 : 0);
			case OptionalWrite(path, type):
				out.push(3);
				writePath(out, path);
				out.push(typeOf(type));
			case RequireScalar(type):
				out.push(4);
				out.push(typeOf(type));
		}

	function writePath(out:Array<Int>, path:Array<String>):Void {
		out.push(path.length);
		for (step in path)
			out.push(string(step));
	}

	inline function string(text:String):Int
		return identities.string(text);

	inline function type(id:Int):Int
		return identities.type(id);

	inline function typeOf(type:IrType):Int
		return identities.type(IrTypeIds.id(type));

	inline function symbol(id:Int):Int
		return identities.symbol(id);

	inline function anchor(id:Int):Int
		return identities.anchor(id);

	#if hl
	inline function firstPositionMissing(body:IrBody):Bool
		return !body.edited && body.rowLimit() > 0 && identities.knownPosition(body.position(0).toInt()) < 0;

	/**
	 * Fast-path missing-identity collector used when a body's first position is already known to be unseen: skips
	 * `measureReadOnly`, header layout, and all byte writes, collecting only the unseen identities in deterministic order.
	 */
	function collectMissingOnly(body:IrBody):MissingIdentities {
		var missing = new MissingIdentities();
		var limit = body.valueLimit();
		var named = this.named;
		if (named.length < limit)
			named.resize(limit);
		for (index in 0...limit)
			named[index] = false;
		for (index in 0...body.argumentCount())
			named[body.argument(index)] = true;
		var rowCount = body.rowLimit();
		for (row in 0...rowCount) {
			var output = body.output(row);
			if (output.exists())
				named[output] = true;
		}
		for (index in 0...body.operandPoolLength)
			named[body.operandPoolCell(index)] = true;
		for (index in 0...body.bindingCount())
			named[body.bindingValue(index)] = true;

		for (id in 0...limit) {
			if (!named[id])
				continue;
			var typeId = body.valuesCell(id << 1);
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			if (identities.knownType(typeId) < 0)
				missing.addType(typeId);
			var vName = body.valueName(IrValueId.of(id));
			if (identities.knownString(vName) < 0)
				missing.addString(vName);
		}
		var lastPosId = -1;
		for (row in 0...rowCount) {
			var op:IrOpcode = body.opcodeAt(row);
			switch op.aux() {
				case Plain, FloatIndex, IntRun:
				case StringIndex:
					var text = body.string(row);
					if (identities.knownString(text) < 0)
						missing.addString(text);
				case TypeId:
					var value = body.aux(row);
					if (identities.knownType(value) < 0)
						missing.addType(value);
				case SymbolId:
					var value = body.aux(row);
					if (identities.knownSymbol(value) < 0)
						missing.addSymbol(value);
				case SymbolFlag:
					var symId = body.aux(row) >> 1;
					if (identities.knownSymbol(symId) < 0)
						missing.addSymbol(symId);
				case SymbolRun:
					var symId = body.auxInt(row, 0);
					if (identities.knownSymbol(symId) < 0)
						missing.addSymbol(symId);
				case SymbolPair:
					var sym0 = body.auxInt(row, 0), sym1 = body.auxInt(row, 1);
					if (identities.knownSymbol(sym0) < 0)
						missing.addSymbol(sym0);
					if (identities.knownSymbol(sym1) < 0)
						missing.addSymbol(sym1);
			}
			var posId = body.position(row).toInt();
			if (posId != lastPosId) {
				lastPosId = posId;
				if (identities.knownPosition(posId) < 0)
					missing.addPosition(posId);
			}
		}
		for (index in 0...body.bindingCount()) {
			var bId = body.bindingIdentity(index);
			if (identities.knownString(bId) < 0)
				missing.addString(bId);
			var bName = body.bindingName(index);
			if (identities.knownString(bName) < 0)
				missing.addString(bName);
			if (body.isInlineBinding(index)) {
				var marker = body.inlineBindingMarker(index).toInt();
				if (identities.knownPosition(marker) < 0)
					missing.addPosition(marker);
				continue;
			}
			var bAnchor = body.bindingAnchor(index);
			if (identities.knownAnchor(bAnchor) < 0)
				missing.addAnchor(bAnchor);
		}
		return missing;
	}

	/** Step 1 (main thread): interns only `body.name`, `body.result`, and `body.kind`, recording `meta` and `kind`. */
	function internMetaAndKind(body:IrBody, metaOut:Array<Int>, metaBase:Int, kindData:Array<Int>,
			kindStarts:Array<Int>, kindLens:Array<Int>, localIdx:Int):Void {
		metaOut[metaBase] = string(body.name);
		metaOut[metaBase + 1] = type(body.result);
		metaOut[metaBase + 2] = body.inlineHint ? 1 : 0;
		metaOut[metaBase + 3] = body.retention;
		metaOut[metaBase + 4] = body.nonNullMask;
		var kindStart = kindData.length;
		writeKind(kindData, body.kind);
		kindStarts[localIdx] = kindStart;
		kindLens[localIdx] = kindData.length - kindStart;
	}

	/**
	 * Step 2 (worker thread): optimistically writes `body` into `bytes` using read-only identity lookups. If any identity
	 * has not yet been interned, returns a `MissingIdentities` collector containing every unseen identity in deterministic
	 * order; otherwise returns `null` (meaning `bytes` is complete and ready for LZ4 compression).
	 */
	function tryFillReadOnly(bytes:Bytes, base:Int):Null<MissingIdentities> {
		var body = this.body;
		if (body == null)
			throw new InternalError("an IR body written before it was measured");
		var named = this.named;
		tryMissing = null;
		writeHead(bytes, base, SHARED, lengths, offsets);
		var at = base + offsets[META];
		for (value in meta) {
			bytes.setInt32(at, value);
			at += 4;
		}
		at = base + offsets[KIND];
		for (value in kind) {
			bytes.setInt32(at, value);
			at += 4;
		}
		var types = base + offsets[VALUE_TYPES], names = base + offsets[VALUE_NAMES];
		for (id in 0...namedLength) {
			if (!named[id]) {
				bytes.setInt32(types + id * 4, -1);
				bytes.setInt32(names + id * 4, -1);
				continue;
			}
			var typeId = body.valuesCell(id << 1);
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			var tIdx = identities.knownType(typeId);
			if (tIdx < 0)
				noteMissing().addType(typeId);
			else if (tryMissing == null)
				bytes.setInt32(types + id * 4, tIdx);
			var vName = body.valueName(IrValueId.of(id));
			var sIdx = identities.knownString(vName);
			if (sIdx < 0)
				noteMissing().addString(vName);
			else if (tryMissing == null)
				bytes.setInt32(names + id * 4, sIdx);
		}
		var blockIds = base + offsets[BLOCK_IDS],
			blockRows = base + offsets[BLOCK_ROWS],
			opcodes = base + offsets[OPCODES],
			outputs = base + offsets[OUTPUTS],
			operandEnds = base + offsets[OPERAND_ENDS],
			operands = base + offsets[OPERANDS],
			auxes = base + offsets[AUXES],
			positions = base + offsets[POSITIONS];
		target = bytes;
		intsAt = base + offsets[INTS];
		floatsAt = base + offsets[FLOATS];
		stringsAt = base + offsets[STRINGS];
		ints = floats = strings = 0;
		var lastPosId = -1, lastPosIdx = -1;
		if (!body.edited) {
			if (tryMissing == null) {
				body.writeColumnTo(IrBody.ARGUMENT_IDS, bytes, base + offsets[ARGUMENTS]);
				var blockCount = body.blockCount();
				for (block in 0...blockCount) {
					var bBase = block * 3, first = body.blocksCell(bBase + 1);
					bytes.setInt32(blockIds + block * 4, body.blocksCell(bBase));
					bytes.setInt32(blockRows + block * 4,
						first < 0 ? 0 : body.blocksCell(bBase + 2) - first + 1);
				}
				body.writeOpcodesTo(bytes, opcodes);
				var rowCount = body.rowLimit();
				for (row in 0...rowCount) {
					var rowAt = row * 4;
					bytes.setInt32(outputs + rowAt, body.output(row));
					bytes.setInt32(operandEnds + rowAt, body.operandEnd(row));
				}
				body.writeColumnTo(IrBody.OPERAND_POOL, bytes, operands);
			}
			var rowCount = body.rowLimit();
			for (row in 0...rowCount) {
				var rowAt = row * 4;
				var auxVal = tryAuxReadOnly(body, row);
				if (tryMissing == null)
					bytes.setInt32(auxes + rowAt, auxVal);
				var posId = body.position(row).toInt();
				var pIdx:Int;
				if (posId == lastPosId) {
					pIdx = lastPosIdx;
				} else {
					lastPosId = posId;
					pIdx = identities.knownPosition(posId);
					lastPosIdx = pIdx;
					if (pIdx < 0)
						noteMissing().addPosition(posId);
				}
				if (pIdx >= 0 && tryMissing == null)
					bytes.setInt32(positions + rowAt, pIdx);
			}
		} else {
			if (tryMissing == null) {
				at = base + offsets[ARGUMENTS];
				for (index in 0...body.argumentCount())
					bytes.setInt32(at + index * 4, body.argument(index));
			}
			var written = 0, operandCount = 0;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), first = written;
				while (row >= 0) {
					var rowAt = written * 4;
					if (tryMissing == null) {
						bytes.set(opcodes + written, body.opcode(row));
						bytes.setInt32(outputs + rowAt, body.output(row));
						for (operand in 0...body.operandCount(row))
							bytes.setInt32(operands + 4 * operandCount++, body.operand(row, operand));
						bytes.setInt32(operandEnds + rowAt, operandCount);
					}
					var auxVal = tryAuxReadOnly(body, row);
					if (tryMissing == null)
						bytes.setInt32(auxes + rowAt, auxVal);
					var posId = body.position(row).toInt();
					var pIdx:Int;
					if (posId == lastPosId) {
						pIdx = lastPosIdx;
					} else {
						lastPosId = posId;
						pIdx = identities.knownPosition(posId);
						lastPosIdx = pIdx;
						if (pIdx < 0)
							noteMissing().addPosition(posId);
					}
					if (pIdx >= 0 && tryMissing == null)
						bytes.setInt32(positions + rowAt, pIdx);
					written++;
					row = body.nextRow(row);
				}
				if (tryMissing == null) {
					bytes.setInt32(blockIds + block * 4, body.blockId(block));
					bytes.setInt32(blockRows + block * 4, written - first);
				}
			}
		}
		at = base + offsets[BINDINGS];
		for (index in 0...body.bindingCount()) {
			var bId = body.bindingIdentity(index);
			var bIdIdx = identities.knownString(bId);
			if (bIdIdx < 0)
				noteMissing().addString(bId);
			var bName = body.bindingName(index);
			var bNameIdx = identities.knownString(bName);
			if (bNameIdx < 0)
				noteMissing().addString(bName);
			var bAnchorIdx = IrBody.INLINE_ANCHOR, bStart = body.bindingScopeStart(index);
			if (body.isInlineBinding(index)) {
				bStart = identities.knownPosition(body.inlineBindingMarker(index).toInt());
				if (bStart < 0)
					noteMissing().addPosition(body.inlineBindingMarker(index).toInt());
			} else {
				var bAnchor = body.bindingAnchor(index);
				bAnchorIdx = identities.knownAnchor(bAnchor);
				if (bAnchorIdx < 0)
					noteMissing().addAnchor(bAnchor);
			}
			if (tryMissing == null) {
				bytes.setInt32(at, bIdIdx);
				bytes.setInt32(at + 4, bNameIdx);
				bytes.setInt32(at + 8, body.bindingValue(index));
				bytes.setInt32(at + 12, bAnchorIdx);
				bytes.setInt32(at + 16, bStart);
				bytes.setInt32(at + 20, body.bindingScopeEnd(index));
			}
			at += 24;
		}
		var result = tryMissing;
		tryMissing = null;
		return result;
	}

	inline function noteMissing():MissingIdentities {
		var m = tryMissing;
		if (m == null)
			tryMissing = m = new MissingIdentities();
		return m;
	}

	inline function tryAuxReadOnly(body:IrBody, row:Int):Int {
		var value = body.aux(row);
		return switch body.opcode(row).aux() {
			case Plain: value;
			case FloatIndex:
				if (tryMissing == null)
					target.setDouble(floatsAt + floats * 8, body.float(row));
				floats++;
			case StringIndex:
				var text = body.string(row);
				var sIdx = identities.knownString(text);
				if (sIdx < 0) {
					noteMissing().addString(text);
					0;
				} else {
					if (tryMissing == null)
						target.setInt32(stringsAt + strings * 4, sIdx);
					strings++;
				}
			case TypeId:
				var tIdx = identities.knownType(value);
				if (tIdx < 0) {
					noteMissing().addType(value);
					0;
				} else
					tIdx;
			case SymbolId:
				var symIdx = identities.knownSymbol(value);
				if (symIdx < 0) {
					noteMissing().addSymbol(value);
					0;
				} else
					symIdx;
			case SymbolFlag:
				var symId = value >> 1;
				var symIdx = identities.knownSymbol(symId);
				if (symIdx < 0) {
					noteMissing().addSymbol(symId);
					0;
				} else
					symIdx << 1 | (value & 1);
			case IntRun:
				var start = ints;
				if (tryMissing == null)
					for (index in 0...body.runLength(row))
						poolInt(body.auxInt(row, index));
				start;
			case SymbolRun:
				var symId = body.auxInt(row, 0);
				var symIdx = identities.knownSymbol(symId);
				if (symIdx < 0) {
					noteMissing().addSymbol(symId);
					0;
				} else {
					var start = ints;
					if (tryMissing == null) {
						poolInt(symIdx);
						for (index in 1...body.runLength(row))
							poolInt(body.auxInt(row, index));
					}
					start;
				}
			case SymbolPair:
				var sym0 = body.auxInt(row, 0), sym1 = body.auxInt(row, 1);
				var idx0 = identities.knownSymbol(sym0), idx1 = identities.knownSymbol(sym1);
				if (idx0 < 0 || idx1 < 0) {
					var m = noteMissing();
					if (idx0 < 0)
						m.addSymbol(sym0);
					if (idx1 < 0)
						m.addSymbol(sym1);
					0;
				} else {
					var start = ints;
					if (tryMissing == null) {
						poolInt(idx0);
						poolInt(idx1);
					}
					start;
				}
		};
	}

	/** Phase 2 (worker thread): measures `body` using pre-computed `meta` and `kind` without mutating `identities`. */
	function measureReadOnly(body:IrBody, metaData:Array<Int>, metaBase:Int, kindData:Array<Int>, kindStart:Int,
			kindLen:Int):Int {
		this.body = body;
		var limit = body.valueLimit();
		var named = this.named;
		if (named.length < limit)
			named.resize(limit);
		for (index in 0...limit)
			named[index] = false;
		this.namedLength = limit;
		meta.truncate(0);
		meta.push(metaData[metaBase]);
		meta.push(metaData[metaBase + 1]);
		meta.push(metaData[metaBase + 2]);
		meta.push(metaData[metaBase + 3]);
		meta.push(metaData[metaBase + 4]);
		kind.truncate(0);
		for (k in 0...kindLen)
			kind.push(kindData[kindStart + k]);
		for (index in 0...body.argumentCount())
			named[body.argument(index)] = true;
		var rows = 0, operands = 0, ints = 0, floats = 0, strings = 0;
		if (!body.edited) {
			rows = body.rowLimit();
			operands = body.operandPoolLength;
			for (row in 0...rows) {
				var output = body.output(row);
				if (output.exists())
					named[output] = true;
			}
			for (index in 0...operands)
				named[body.operandPoolCell(index)] = true;
			if (body.floats.length > 0 || body.hasStrings() || body.intsLength > 0) {
				for (row in 0...rows) {
					var op:IrOpcode = body.opcodeAt(row);
					switch op.aux() {
						case FloatIndex: floats++;
						case StringIndex: strings++;
						case IntRun, SymbolRun, SymbolPair: ints += body.runLength(row);
						case Plain, TypeId, SymbolId, SymbolFlag:
					}
				}
			}
		} else {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					rows++;
					var output = body.output(row);
					if (output.exists())
						named[output] = true;
					var count = body.operandCount(row);
					operands += count;
					for (operand in 0...count)
						named[body.operand(row, operand)] = true;
					switch body.opcode(row).aux() {
						case FloatIndex: floats++;
						case StringIndex: strings++;
						case IntRun, SymbolRun, SymbolPair: ints += body.runLength(row);
						case Plain, TypeId, SymbolId, SymbolFlag:
					}
					row = body.nextRow(row);
				}
			}
		}
		for (index in 0...body.bindingCount())
			named[body.bindingValue(index)] = true;

		lengths[META] = meta.length;
		lengths[KIND] = kind.length;
		lengths[VALUE_TYPES] = limit;
		lengths[VALUE_NAMES] = limit;
		lengths[ARGUMENTS] = body.argumentCount();
		lengths[BLOCK_IDS] = lengths[BLOCK_ROWS] = body.blockCount();
		lengths[OPCODES] = lengths[OUTPUTS] = lengths[OPERAND_ENDS] = lengths[AUXES] = rows;
		lengths[OPERANDS] = operands;
		lengths[INTS] = ints;
		lengths[FLOATS] = floats;
		lengths[STRINGS] = strings;
		lengths[POSITIONS] = rows;
		lengths[BINDINGS] = body.bindingCount() * BINDING_STRIDE;
		return place(lengths, offsets);
	}

	/** Phase 2 (worker thread): writes `body` into `bytes` using read-only identity lookups. */
	function fillReadOnly(bytes:Bytes, base:Int):Void {
		var body = this.body;
		if (body == null)
			throw new InternalError("an IR body written before it was measured");
		var named = this.named;
		writeHead(bytes, base, SHARED, lengths, offsets);
		var at = base + offsets[META];
		for (value in meta) {
			bytes.setInt32(at, value);
			at += 4;
		}
		at = base + offsets[KIND];
		for (value in kind) {
			bytes.setInt32(at, value);
			at += 4;
		}
		var types = base + offsets[VALUE_TYPES], names = base + offsets[VALUE_NAMES];
		for (id in 0...namedLength) {
			if (!named[id]) {
				bytes.setInt32(types + id * 4, -1);
				bytes.setInt32(names + id * 4, -1);
				continue;
			}
			var typeId = body.valuesCell(id << 1);
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			bytes.setInt32(types + id * 4, identities.knownType(typeId));
			bytes.setInt32(names + id * 4, identities.knownString(body.valueName(IrValueId.of(id))));
		}
		var blockIds = base + offsets[BLOCK_IDS],
			blockRows = base + offsets[BLOCK_ROWS],
			opcodes = base + offsets[OPCODES],
			outputs = base + offsets[OUTPUTS],
			operandEnds = base + offsets[OPERAND_ENDS],
			operands = base + offsets[OPERANDS],
			auxes = base + offsets[AUXES],
			positions = base + offsets[POSITIONS];
		target = bytes;
		intsAt = base + offsets[INTS];
		floatsAt = base + offsets[FLOATS];
		stringsAt = base + offsets[STRINGS];
		ints = floats = strings = 0;
		if (!body.edited) {
			body.writeColumnTo(IrBody.ARGUMENT_IDS, bytes, base + offsets[ARGUMENTS]);
			var blockCount = body.blockCount();
			for (block in 0...blockCount) {
				var bBase = block * 3, first = body.blocksCell(bBase + 1);
				bytes.setInt32(blockIds + block * 4, body.blocksCell(bBase));
				bytes.setInt32(blockRows + block * 4, first < 0 ? 0 : body.blocksCell(bBase + 2) - first + 1);
			}
			body.writeOpcodesTo(bytes, opcodes);
			var rowCount = body.rowLimit();
			for (row in 0...rowCount) {
				var rowAt = row * 4;
				bytes.setInt32(outputs + rowAt, body.output(row));
				bytes.setInt32(operandEnds + rowAt, body.operandEnd(row));
			}
			body.writeColumnTo(IrBody.OPERAND_POOL, bytes, operands);
			var lastPosId = -1, lastPosIdx = -1;
			for (row in 0...rowCount) {
				var rowAt = row * 4;
				bytes.setInt32(auxes + rowAt, auxReadOnly(body, row));
				var posId = body.position(row).toInt();
				if (posId != lastPosId) {
					lastPosId = posId;
					lastPosIdx = identities.knownPosition(posId);
				}
				bytes.setInt32(positions + rowAt, lastPosIdx);
			}
		} else {
			at = base + offsets[ARGUMENTS];
			for (index in 0...body.argumentCount())
				bytes.setInt32(at + index * 4, body.argument(index));
			var written = 0, operandCount = 0;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), first = written;
				while (row >= 0) {
					var rowAt = written * 4;
					bytes.set(opcodes + written, body.opcode(row));
					bytes.setInt32(outputs + rowAt, body.output(row));
					for (operand in 0...body.operandCount(row))
						bytes.setInt32(operands + 4 * operandCount++, body.operand(row, operand));
					bytes.setInt32(operandEnds + rowAt, operandCount);
					bytes.setInt32(auxes + rowAt, auxReadOnly(body, row));
					bytes.setInt32(positions + rowAt, identities.knownPosition(body.position(row).toInt()));
					written++;
					row = body.nextRow(row);
				}
				bytes.setInt32(blockIds + block * 4, body.blockId(block));
				bytes.setInt32(blockRows + block * 4, written - first);
			}
		}
		at = base + offsets[BINDINGS];
		for (index in 0...body.bindingCount()) {
			bytes.setInt32(at, identities.knownString(body.bindingIdentity(index)));
			bytes.setInt32(at + 4, identities.knownString(body.bindingName(index)));
			bytes.setInt32(at + 8, body.bindingValue(index));
			var inlined = body.isInlineBinding(index);
			bytes.setInt32(at + 12, inlined ? IrBody.INLINE_ANCHOR : identities.knownAnchor(body.bindingAnchor(index)));
			bytes.setInt32(at + 16, inlined
				? identities.knownPosition(body.inlineBindingMarker(index).toInt()) : body.bindingScopeStart(index));
			bytes.setInt32(at + 20, body.bindingScopeEnd(index));
			at += 24;
		}
	}

	function auxReadOnly(body:IrBody, row:Int):Int {
		var value = body.aux(row);
		return switch body.opcode(row).aux() {
			case Plain: value;
			case FloatIndex:
				target.setDouble(floatsAt + floats * 8, body.float(row));
				floats++;
			case StringIndex:
				target.setInt32(stringsAt + strings * 4, identities.knownString(body.string(row)));
				strings++;
			case TypeId: identities.knownType(value);
			case SymbolId: identities.knownSymbol(value);
			case SymbolFlag: identities.knownSymbol(value >> 1) << 1 | (value & 1);
			case IntRun:
				var start = ints;
				for (index in 0...body.runLength(row))
					poolInt(body.auxInt(row, index));
				start;
			case SymbolRun:
				var start = ints;
				poolInt(identities.knownSymbol(body.auxInt(row, 0)));
				for (index in 1...body.runLength(row))
					poolInt(body.auxInt(row, index));
				start;
			case SymbolPair:
				var start = ints;
				poolInt(identities.knownSymbol(body.auxInt(row, 0)));
				poolInt(identities.knownSymbol(body.auxInt(row, 1)));
				start;
		};
	}
	#end

	/**
	 * Lays out sections of `lengths` entries: each starts where the one before ends, on an 8-byte boundary, after the header and
	 * the section table. Puts where each starts in `offsets`, and gives the size. A section may be as long as the bytes that hold it
	 * can be, which 32-bit offsets bound.
	 */
	@:allow(compiler.ir.codec)
	static function place(lengths:Array<Int>, offsets:Array<Int>):Int {
		var offset = align((HEADER_WORDS + 2 * SECTIONS) * 4);
		for (section in 0...SECTIONS) {
			var length = lengths[section];
			if (length < 0 || length > Math.trunc((MAX_SIZE - offset) / elementSize(section)))
				throw new InternalError('IR body section $section with $length entries does not fit in $MAX_SIZE bytes');
			offsets[section] = offset;
			offset = align(offset + length * elementSize(section));
		}
		return offset;
	}

	/**
	 * Writes the header (`mode` among it) and the section table at `base`, and zeroes the bytes between each section's end and the
	 * next boundary, so equal contents are equal bytes.
	 */
	@:allow(compiler.ir.codec)
	static function writeHead(bytes:Bytes, base:Int, mode:Int, lengths:Array<Int>, offsets:Array<Int>):Void {
		bytes.setInt32(base, MAGIC);
		bytes.setInt32(base + 4, VERSION);
		bytes.setInt32(base + 8, mode);
		bytes.setInt32(base + 12, SECTIONS);
		for (section in 0...SECTIONS) {
			bytes.setInt32(base + (HEADER_WORDS + 2 * section) * 4, offsets[section]);
			bytes.setInt32(base + (HEADER_WORDS + 2 * section + 1) * 4, lengths[section]);
			var end = offsets[section] + lengths[section] * elementSize(section), boundary = align(end);
			if (boundary > end)
				bytes.fill(base + end, boundary - end, 0);
		}
	}

	/**
	 * Reads and checks the header and section table of `bytes` into `offsets` and `lengths`; gives what the file holds. Each
	 * section starts where the one before ends, aligned: one layout per content, so equal contents are equal bytes.
	 */
	@:allow(compiler.ir.codec)
	static function readSections(bytes:Bytes, offsets:Array<Int>, lengths:Array<Int>):Int {
		var table = align((HEADER_WORDS + 2 * SECTIONS) * 4);
		if (bytes.length < HEADER_WORDS * 4 || bytes.getInt32(0) != MAGIC)
			throw new InternalError("Invalid IR body");
		if (bytes.getInt32(4) != VERSION)
			throw new InternalError("Unsupported IR body version");
		var mode = bytes.getInt32(8);
		switch mode {
			case IDENTIFIED, SHARED, IDENTITIES:
			// A fingerprint identifies code; it is compared, never read back.
			case FINGERPRINT: throw new InternalError("An IR body fingerprint cannot be decoded");
			default: throw new InternalError("Invalid IR body mode");
		}
		if (bytes.getInt32(12) != SECTIONS || bytes.length < table)
			throw new InternalError("Invalid IR body section table");
		var end = table;
		for (section in 0...SECTIONS) {
			var offset = bytes.getInt32((HEADER_WORDS + 2 * section) * 4),
				length = bytes.getInt32((HEADER_WORDS + 2 * section + 1) * 4);
			if (offset != end || length < 0)
				throw new InternalError('Invalid IR body section $section');
			// Divided, not multiplied: a damaged length must not wrap around to one that fits.
			if (offset > bytes.length || length > Math.trunc((bytes.length - offset) / elementSize(section)))
				throw new InternalError("Truncated IR body");
			offsets.push(offset);
			lengths.push(length);
			end = align(offset + length * elementSize(section));
		}
		if (end != bytes.length)
			throw new InternalError(end > bytes.length ? "Truncated IR body" : "Trailing IR body data");
		return mode;
	}

	/** Whether `section` is one of the identity tables, which a body naming a shared table leaves empty. */
	public static inline function isIdentity(section:Int):Bool
		return section >= STRING_ENDS && section <= POSITION_TABLE;

	/** The most bytes a body or a table may take: what an `Int` offset aligned to 8 reaches. */
	static inline final MAX_SIZE = 0x7ffffff0;

	public static inline function elementSize(section:Int):Int
		return switch section {
			case STRING_BYTES, TYPE_BYTES, OPCODES: 1;
			case FLOATS: 8;
			default: 4;
		};

	public static inline function align(offset:Int):Int
		return (offset + 7) & ~7;
}

/** Reads what `IrBodyCodec` wrote into a new body, checking every section, index and reference as it goes. */
private class IrBodyReader {
	final bytes:Bytes;
	final offsets:Array<Int> = [];
	final lengths:Array<Int> = [];

	/** The tables the body names: its own, or a file's shared one. */
	final identities:IrIdentityReader;

	/** The ids of the body's blocks. */
	final blocks:Map<Int, Bool> = [];

	/** While `read` reads: the int pool, how much of it the rows read, and the float and string pools made. */
	var ints = new IrColumn();

	var intsRead = 0;
	final floats:Array<Float> = [];
	final strings:Array<String> = [];

	public function new(bytes:Bytes, shared:Null<IrIdentityReader>) {
		this.bytes = bytes;
		var mode = IrBodyCodec.readSections(bytes, offsets, lengths);
		if (shared == null) {
			if (mode != IrBodyCodec.IDENTIFIED)
				throw new InternalError("IR body names a shared identity table, which it was not given");
			identities = new IrIdentityReader(bytes, offsets, lengths);
		} else {
			if (mode != IrBodyCodec.SHARED)
				throw new InternalError("IR body holds its own identity tables, not a shared one");
			for (section in 0...IrBodyCodec.SECTIONS)
				if (lengths[section] != 0 && IrBodyCodec.isIdentity(section))
					throw new InternalError("IR body naming a shared identity table has tables of its own");
			identities = shared;
		}
	}

	public function readFunction(@:escaping decode:() -> IrBody):IrFunction {
		var meta = column(IrBodyCodec.META);
		if (meta.length != 5)
			throw new InternalError("Invalid IR body metadata");
		var valueTypes = column(IrBodyCodec.VALUE_TYPES), valueNames = column(IrBodyCodec.VALUE_NAMES);
		var arguments = [for (id in column(IrBodyCodec.ARGUMENTS)) {
			if (id < 0 || id >= valueTypes.length || id >= valueNames.length || valueTypes[id] < 0)
				throw new InternalError('IR body names value $id, which it does not declare');
			new compiler.ir.Ir.IrValue(id, text(valueNames[id]), IrTypeIds.type(type(valueTypes[id])));
		}];
		return IrFunction.ofStored(text(meta[0]), arguments, IrTypeIds.type(type(meta[1])), flag(meta[2]), meta[3],
			new IrKindReader(identities, column(IrBodyCodec.KIND)).read(), new RawBodySource(decode), meta[4]);
	}

	public function read():IrBody {
		var meta = column(IrBodyCodec.META);
		if (meta.length != 5)
			throw new InternalError("Invalid IR body metadata");
		var name = text(meta[0]),
			result = type(meta[1]),
			inlineHint = flag(meta[2]),
			retention:IrRetention = meta[3],
			nonNullMask = meta[4];
		var kind = new IrKindReader(identities, column(IrBodyCodec.KIND)).read();

		// The columns are copied as they lie, then their ids made this process's in place.
		var valueTypes = section(IrBodyCodec.VALUE_TYPES),
			valueCount = valueTypes.length,
			names = offsets[IrBodyCodec.VALUE_NAMES],
			valueNames:Array<String> = [];
		if (lengths[IrBodyCodec.VALUE_NAMES] != valueCount)
			throw new InternalError("IR body value columns differ in length");
		for (id in 0...valueCount) {
			var typeIndex = valueTypes[id], nameIndex = bytes.getInt32(names + id * 4);
			if (typeIndex >= 0) {
				IrBodyColumns.setName(valueNames, id, text(nameIndex));
				valueTypes[id] = type(typeIndex);
			} else if (nameIndex != -1)
				throw new InternalError('IR body names value $id, which has no type');
		}
		// The ids past the last value named stay taken, so an edit of the loaded body numbers the values it adds as one of the body
		// written would.
		inline function value(id:Int):Int {
			if (id < 0 || id >= valueCount || valueTypes[id] < 0)
				throw new InternalError('IR body names value $id, which it does not declare');
			return id;
		}
		var argumentIds = section(IrBodyCodec.ARGUMENTS);
		for (index in 0...argumentIds.length)
			value(argumentIds[index]);

		var blockIds = section(IrBodyCodec.BLOCK_IDS), blockRows = section(IrBodyCodec.BLOCK_ROWS), rowCount = 0;
		if (blockRows.length != blockIds.length)
			throw new InternalError("IR body block columns differ in length");
		for (index in 0...blockIds.length) {
			var id = blockIds[index];
			if (id < 0 || blocks.exists(id))
				throw new InternalError('IR body has block $id twice, or a negative one');
			blocks.set(id, true);
			if (blockRows[index] < 0 || blockRows[index] > lengths[IrBodyCodec.OPCODES] - rowCount)
				throw new InternalError("Invalid IR body block row count");
			rowCount += blockRows[index];
		}
		if (lengths[IrBodyCodec.OPCODES] != rowCount || lengths[IrBodyCodec.OUTPUTS] != rowCount
			|| lengths[IrBodyCodec.OPERAND_ENDS] != rowCount || lengths[IrBodyCodec.AUXES] != rowCount
			|| lengths[IrBodyCodec.POSITIONS] != rowCount)
			throw new InternalError("IR body row columns differ in length");
		var opcodes = IrByteColumn.ofBytes(bytes, offsets[IrBodyCodec.OPCODES], lengths[IrBodyCodec.OPCODES]),
			outputs = section(IrBodyCodec.OUTPUTS),
			operandEnds = section(IrBodyCodec.OPERAND_ENDS),
			operands = section(IrBodyCodec.OPERANDS),
			auxes = section(IrBodyCodec.AUXES),
			positions = section(IrBodyCodec.POSITIONS);
		ints = section(IrBodyCodec.INTS);
		var operandStart = 0, operandCount = operands.length;
		for (row in 0...rowCount) {
			var code = opcodes[row];
			if (code < 0 || code >= IrOpcode.COUNT)
				throw new InternalError('Invalid IR opcode $code');
			var opcode:IrOpcode = code, operandEnd = operandEnds[row];
			if (operandEnd < operandStart || operandEnd > operandCount)
				throw new InternalError("Invalid IR body operand range");
			for (operand in operandStart...operandEnd)
				value(operands[operand]);
			var output = outputs[row];
			if (output != -1)
				value(output);
			auxes[row] = auxOf(opcode, auxes[row], operandEnd - operandStart);
			positions[row] = identities.position(positions[row]).toInt();
			operandStart = operandEnd;
		}
		if (operandStart != operandCount)
			throw new InternalError("IR body has operands no row reads");
		if (intsRead != ints.length || floats.length != lengths[IrBodyCodec.FLOATS]
			|| strings.length != lengths[IrBodyCodec.STRINGS])
			throw new InternalError("IR body has pool entries no row reads");

		var bindings = offsets[IrBodyCodec.BINDINGS], bindingLength = lengths[IrBodyCodec.BINDINGS];
		if (bindingLength % IrBodyCodec.BINDING_STRIDE != 0)
			throw new InternalError("Invalid IR body binding column");
		var bindingIdentities:Array<String> = [],
			bindingNames:Array<String> = [],
			bindingValues = new IrColumn(),
			bindingAnchors = new IrColumn(),
			bindingStarts = new IrColumn(),
			bindingEnds = new IrColumn();
		var at = 0;
		while (at < bindingLength) {
			inline function field(offset:Int):Int
				return bytes.getInt32(bindings + (at + offset) * 4);
			bindingIdentities.push(text(field(0)));
			bindingNames.push(text(field(1)));
			bindingValues.push(value(field(2)));
			if (field(3) == IrBody.INLINE_ANCHOR) {
				bindingAnchors.push(IrBody.INLINE_ANCHOR);
				bindingStarts.push(identities.position(field(4)).toInt());
			} else {
				bindingAnchors.push(anchor(field(3)));
				bindingStarts.push(field(4));
			}
			bindingEnds.push(field(5));
			at += IrBodyCodec.BINDING_STRIDE;
		}

		var stored = new IrBodyColumns(opcodes, outputs, auxes, positions, operandEnds, operands, ints, floats, strings,
			blockIds, blockRows, valueTypes, valueNames, argumentIds, bindingIdentities, bindingNames, bindingAnchors,
			bindingStarts, bindingEnds, bindingValues);
		return IrBody.ofColumns(name, kind, result, inlineHint, retention, stored, nonNullMask);
	}

	/** Section `section`'s 32-bit integers. */
	function column(section:Int):Array<Int> {
		var at = offsets[section];
		return [for (index in 0...lengths[section]) bytes.getInt32(at + index * 4)];
	}

	/** Section `section`'s 32-bit integers as a column, copied as they lie. */
	inline function section(section:Int):IrColumn
		return IrColumn.ofBytes(bytes, offsets[section], lengths[section]);

	/**
	 * Row `row`'s auxiliary field, its indices made this process's ids. The pools hold each row's entries after the row before's,
	 * as the writer wrote them: an entry is read where it lies, its ids made this process's in place.
	 */
	function auxOf(opcode:IrOpcode, aux:Int, operandCount:Int):Int
		return switch opcode.aux() {
			case Plain: opcode == IrOpcode.Jump ? block(aux) : aux;
			case FloatIndex:
				if (aux != floats.length || aux >= lengths[IrBodyCodec.FLOATS])
					throw new InternalError("Invalid IR body float");
				floats.push(bytes.getDouble(offsets[IrBodyCodec.FLOATS] + aux * 8));
				aux;
			case StringIndex:
				if (aux != strings.length || aux >= lengths[IrBodyCodec.STRINGS])
					throw new InternalError("Invalid IR body string constant");
				strings.push(text(bytes.getInt32(offsets[IrBodyCodec.STRINGS] + aux * 4)));
				aux;
			case TypeId: type(aux);
			case SymbolId: symbol(aux);
			case SymbolFlag: symbol(aux >> 1) << 1 | (aux & 1);
			case SymbolRun:
				run(aux, 2);
				ints[aux] = symbol(ints[aux]);
				aux;
			case SymbolPair:
				run(aux, 2);
				ints[aux] = symbol(ints[aux]);
				ints[aux + 1] = symbol(ints[aux + 1]);
				aux;
			case IntRun: checkRun(opcode, aux, operandCount);
		};

	/** Takes the run of `length` entries at `at`, the next in the int pool; gives where it starts. */
	function run(at:Int, length:Int):Int {
		if (at != intsRead || length < 0 || length > ints.length - at)
			throw new InternalError("IR body run is out of range");
		intsRead += length;
		return at;
	}

	/** Takes the run of `opcode`'s shape (`IrBody.runLength`) at `at`, its blocks and flags checked; gives where it starts. */
	function checkRun(opcode:IrOpcode, at:Int, operandCount:Int):Int {
		switch opcode {
			case IrOpcode.Phi:
				run(at, operandCount);
				for (index in 0...operandCount)
					block(ints[at + index]);
			case IrOpcode.StaticDataAddress:
				run(at, 1);
				var count = ints[at];
				if (count < 0 || count > ints.length - at - 1)
					throw new InternalError("Invalid IR static data length");
				run(at + 1, count);
			case IrOpcode.ConstInt64:
				run(at, 2);
			case IrOpcode.BeginTry:
				run(at, 3);
				block(ints[at]);
				block(ints[at + 1]);
				flag(ints[at + 2]);
			case IrOpcode.EndTry:
				run(at, 2);
				block(ints[at]);
				flag(ints[at + 1]);
			case IrOpcode.Branch:
				run(at, 2);
				block(ints[at]);
				block(ints[at + 1]);
			case IrOpcode.Switch:
				run(at, 2);
				block(ints[at]);
				var count = ints[at + 1];
				if (count < 0 || count > ints.length - at - 2)
					throw new InternalError("Invalid IR switch target count");
				run(at + 2, count);
				for (index in 0...count)
					block(ints[at + 2 + index]);
			case IrOpcode.EnumField:
				run(at, 2);
			default:
				throw new InternalError('IR opcode $opcode has no run');
		}
		return at;
	}

	public function block(id:Int):Int {
		if (!blocks.exists(id))
			throw new InternalError('IR body names block $id, which it does not have');
		return id;
	}

	public inline function text(index:Int):String
		return identities.text(index);

	public inline function type(index:Int):Int
		return identities.type(index);

	inline function symbol(index:Int):Int
		return identities.symbol(index);

	inline function anchor(index:Int):Int
		return identities.anchor(index);

	public static function flag(value:Int):Bool
		return switch value {
			case 0: false;
			case 1: true;
			default: throw new InternalError("Invalid IR body flag");
		};
}

/** Reads the `KIND` section. */
private class IrKindReader {
	final identities:IrIdentityReader;
	final ints:Array<Int>;
	var at = 0;

	public function new(identities:IrIdentityReader, ints:Array<Int>) {
		this.identities = identities;
		this.ints = ints;
	}

	public function read():IrFunctionKind {
		var made = kind();
		if (at != ints.length)
			throw new InternalError("Trailing IR function kind data");
		return made;
	}

	/** A copy's original (`writeCopy`; a fingerprint, which leaves it out, is never read back). Its declaration follows. */
	function original():String {
		var id = next();
		if (id < 0)
			throw new InternalError("IR function kind copy without its original");
		return identities.text(id);
	}

	function kind():IrFunctionKind
		return switch next() {
			case 0: Ordinary;
			case 1:
				var source = type();
				ClosureAdapter(source, type());
			case 2: ClosureCast(type());
			case 3: ClosureVarargs(type());
			case 4: GenericSpecialization(text());
			case 5: SourceLambda;
			case 6: IterationAdapter;
			case 7: GeneratedHelper;
			case 8:
				var copied = original();
				OptionalScalar(copied, kind());
			case 9: NullableScalarArguments(flag());
			case 10: WasmClosureRestore;
			case 11:
				var copied = original();
				ScalarArguments(copied, kind());
			case 12:
				var namespace = next(), element = type();
				if (namespace < 0)
					throw new InternalError("Invalid value-array slot namespace");
				ValueArraySlot(namespace, element, slotOperation());
			case 13: EnumEquality(flag());
			case 14: EnumDynamicUnbox(type());
			case 15:
				var type = type();
				EnumTagAdapter(type, flag());
			case 16:
				var subject = type();
				Provider(subject, cast text());
			case 17: DefaultArgumentsEntry;
			case 18:
				var type = type();
				ScalarClosure(type, switch next() {
					case 0: SignatureCheck;
					case 1: Erase;
					case 2: Restore;
					case 3: ErasedCall;
					case 4: RestoredCall;
					default: throw new InternalError("Invalid scalar closure role");
				});
			case 19:
				ValueLaneRuntime(switch next() {
					case 0: CapacityFor;
					case 1: Reserve;
					case 2: PrepareWrite;
					case 3: ClearElement;
					case 4: ClearRange;
					case 5: Move;
					case 6: Resize;
					case 7: Insert;
					case 8: RemoveAt;
					case 9: Copy;
					case 10: Slice;
					case 11: Concat;
					case 12: Splice;
					case 13: Reverse;
					default: throw new InternalError("Invalid value-lane runtime role");
				});
			case 20:
				var type = type();
				EnumDynamicBox(type, flag());
			case 21:
				var type = type();
				EnumDynamicTest(type, flag());
			case 22: EnumDynamicEquality(flag());
			case 23:
				var type = type();
				InlineEnumCase(type, switch next() {
					case 0: Construct(caseIndex());
					case 1:
						var constructor = caseIndex();
						Field(constructor, caseIndex());
					case 2: NullValue;
					case 3: Index;
					case 4: IsNull;
					default: throw new InternalError("Invalid inline enum case role");
				});
			case 24:
				var owner = type(), field = text(), path = path();
				OptionalField(owner, field, path, switch next() {
					case 0: FieldRead;
					case 1: FieldWrite;
					case 2: PlaceRead(flag());
					case 3: PlaceWrite;
					case 4: PlaceMethod(text());
					default: throw new InternalError("Invalid optional field role");
				});
			case 25:
				var scalar = type();
				NullableScalar(scalar, switch next() {
					case 0: Require;
					case 1: Equal;
					case 2: Make;
					case 3: Payload;
					case 4:
						var size = next();
						if (size <= 0)
							throw new InternalError("Invalid nullable scalar storage size");
						Normalize(size, flag());
					default: throw new InternalError("Invalid nullable scalar role");
				});
			case 26: FreshArguments(original());
			default: throw new InternalError("Invalid IR function kind");
		};

	function slotOperation():IrValueArraySlotOperation {
		var tag = next();
		return switch tag {
			case 0, 1:
				var slot = next(), path = path(), carrier = flag();
				if (slot < 0)
					throw new InternalError("Invalid value-array slot");
				tag == 0 ? Read(slot, path, carrier) : Write(slot, path, carrier);
			case 2:
				var path = path();
				Check(path, flag());
			case 3:
				var path = path();
				OptionalWrite(path, type());
			case 4: RequireScalar(type());
			default: throw new InternalError("Invalid value-array slot operation");
		};
	}

	function path():Array<String> {
		var count = next();
		if (count < 0 || count > ints.length)
			throw new InternalError("Invalid IR function kind path");
		return [for (_ in 0...count) text()];
	}

	function next():Int {
		if (at >= ints.length)
			throw new InternalError("Truncated IR function kind");
		return ints[at++];
	}

	inline function text():String
		return identities.text(next());

	inline function type():IrType
		return IrTypeIds.type(identities.type(next()));

	inline function flag():Bool
		return IrBodyReader.flag(next());

	function caseIndex():Int {
		var index = next();
		if (index < 0)
			throw new InternalError("Invalid inline enum case index");
		return index;
	}
}

#if hl
private class MissingIdentities {
	public var types:Null<Array<Int>> = null;
	public var strings:Null<Array<String>> = null;
	public var symbols:Null<Array<Int>> = null;
	public var anchors:Null<Array<Int>> = null;
	public var positions:Null<Array<Int>> = null;

	public function new() {}

	public inline function addType(id:Int):Void {
		var list = types;
		if (list == null)
			types = list = [];
		list.push(id);
	}

	public inline function addString(text:String):Void {
		var list = strings;
		if (list == null)
			strings = list = [];
		list.push(text);
	}

	public inline function addSymbol(id:Int):Void {
		var list = symbols;
		if (list == null)
			symbols = list = [];
		list.push(id);
	}

	public inline function addAnchor(id:Int):Void {
		var list = anchors;
		if (list == null)
			anchors = list = [];
		list.push(id);
	}

	public inline function addPosition(id:Int):Void {
		var list = positions;
		if (list == null)
			positions = list = [];
		list.push(id);
	}
}

@:allow(compiler.ir.codec.IrBodyCodec)
private class SharedCompressWorker {
	// Slabs only hold completed payloads until the batch is emitted. A worker that only
	// discovers missing identities needs none. Oversized payloads get their own slab.
	static inline final SLAB_SIZE = 64 * 1024;

	final codec:IrBodyCodec;
	var rawScratch:std.bytes.Bytes = std.bytes.Bytes.alloc(16384);
	var packedScratch:std.bytes.Bytes = std.bytes.Bytes.alloc(16384);
	var slab:std.bytes.Bytes = std.bytes.Bytes.alloc(0);
	var slabPos:Int = 0;
	public var lastUncompressedSize:Int = 0;
	public var lastSlab:Null<std.bytes.Bytes> = null;
	public var lastOffset:Int = 0;
	public var lastLength:Int = 0;
	public var lastMissing:Null<MissingIdentities> = null;

	public function new(identities:IrIdentityWriter) {
		codec = new IrBodyCodec(identities, true);
	}

	public function tryEncodeAndCompress(body:IrBody, metaData:Array<Int>, metaBase:Int, kindData:Array<Int>,
			kindStart:Int, kindLen:Int):Void {
		if (codec.firstPositionMissing(body)) {
			lastMissing = codec.collectMissingOnly(body);
			lastUncompressedSize = 0;
			lastSlab = null;
			lastOffset = 0;
			lastLength = 0;
			return;
		}
		var size = codec.measureReadOnly(body, metaData, metaBase, kindData, kindStart, kindLen);
		if (rawScratch.length < size)
			rawScratch = std.bytes.Bytes.alloc(size + (size >> 2));
		var missing = codec.tryFillReadOnly(rawScratch, 0);
		if (missing != null) {
			lastMissing = missing;
			lastUncompressedSize = 0;
			lastSlab = null;
			lastOffset = 0;
			lastLength = 0;
			return;
		}
		lastMissing = null;
		compressRaw(size);
	}

	public function encodeAndCompressExact(body:IrBody, metaData:Array<Int>, metaBase:Int, kindData:Array<Int>,
			kindStart:Int, kindLen:Int):Void {
		var size = codec.measureReadOnly(body, metaData, metaBase, kindData, kindStart, kindLen);
		if (rawScratch.length < size)
			rawScratch = std.bytes.Bytes.alloc(size + (size >> 2));
		codec.fillReadOnly(rawScratch, 0);
		compressRaw(size);
	}

	function compressRaw(size:Int):Void {
		if (compiler.core.HostCompression.available && size >= IrBodyCodec.COMPRESS_THRESHOLD) {
			var maxPacked = compiler.core.HostCompression.maxCompressedSize(size);
			if (packedScratch.length < maxPacked)
				packedScratch = std.bytes.Bytes.alloc(maxPacked + (maxPacked >> 2));
			var packedSize = compiler.core.HostCompression.compressInto(rawScratch, size, packedScratch,
				compiler.core.HostCompression.FAST);
			if (packedSize > 0 && packedSize < size) {
				lastUncompressedSize = size;
				emitIntoSlab(packedScratch, packedSize);
				return;
			}
		}
		lastUncompressedSize = 0;
		emitIntoSlab(rawScratch, size);
	}

	inline function emitIntoSlab(src:std.bytes.Bytes, len:Int):Void {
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

/** A standalone body has no separate opcode summary. Decode it on the first query. */
private class RawBodySource implements compiler.ir.IrFunction.IrBodySource {
	final decode:() -> IrBody;
	var known:Null<IrBody>;

	public function new(@:escaping decode:() -> IrBody)
		this.decode = decode;

	public function body():IrBody {
		var body = known;
		if (body == null)
			known = body = decode();
		return body;
	}

	public function mayContain(opcode:IrOpcode):Bool
		return body().mayContain(opcode);

	public function numberIn(epoch:Int):Int {
		var body = known;
		return body != null && body.storeEpoch == epoch ? body.storeNumber : -1;
	}

	/** Nothing to note: every read gives the one decoded body, which carries its number. */
	public function numberedIn(epoch:Int, number:Int):Void {}

	public function matchesHeader(other:IrBody):Bool
		return true;
}
