package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.model.Ir.IrType;
import compiler.ir.codec.IrIdentities.IrIdentityReader;
import compiler.ir.codec.IrIdentities.IrIdentityWriter;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBody.IrBodyColumns;
import compiler.ir.model.IrByteColumn;
import compiler.ir.model.IrColumn;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrFunction.IrValueArraySlotOperation;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;
import haxe.io.Bytes;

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
@:nullSafety(Strict)
class IrBodyCodec {
	public static inline final MAGIC = 0x43425249; // "IRBC", little-endian
	public static inline final VERSION = 6;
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

	/** The integers per entry of `POSITION_TABLE`: flags, reason, anchor, start, end, line, column, end line, end column. */
	public static inline final POSITION_STRIDE = 9;

	/** The integers per binding of `BINDINGS`: identity, name, value, anchor, scope start, scope end. */
	public static inline final BINDING_STRIDE = 6;

	public static inline final LOCATED = 1;
	public static inline final GENERATED_TEXT = 2;
	public static inline final GENERATED = 4;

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

	/**
	 * Writes every body of `bodies` to `output` with `identities`, compressing bodies of at least `COMPRESS_THRESHOLD` bytes
	 * individually with LZ4 fast mode (reusing two scratch buffers across the batch), followed by a compact uncompressed header
	 * table so `decodeSharedHeader` can construct `IrFunction` metadata at load time without decompressing any body.
	 */
	public static function writeSharedCompressed(bodies:Array<IrBody>, identities:IrIdentityWriter,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var codec = new IrBodyCodec(identities, true), fill = codec.fill;
		#if hl
		var rawScratch = haxe.io.Bytes.alloc(0), packedScratch = haxe.io.Bytes.alloc(0);
		#end
		var headers:Array<Int> = [];
		for (body in bodies) {
			var size = codec.measure(body);
			#if hl
			if (size >= COMPRESS_THRESHOLD) {
				if (rawScratch.length < size)
					rawScratch = haxe.io.Bytes.alloc(size + (size >> 2));
				codec.fill(rawScratch, 0);
				var maxPacked = portable.Lz4.maxCompressedSize(size);
				if (packedScratch.length < maxPacked)
					packedScratch = haxe.io.Bytes.alloc(maxPacked + (maxPacked >> 2));
				var packedSize = portable.Lz4.compressInto(rawScratch, size, packedScratch, portable.Lz4.FAST);
				if (packedSize > 0 && packedSize < size) {
					output.int(size);
					var view = #if haxeon haxe.io.Bytes.view(packedScratch, 0, packedSize) #else packedScratch.sub(0,
						packedSize) #end;
					output.bytes(view);
				} else {
					output.int(0);
					output.laidOut(size, (target, base) -> target.blit(base, rawScratch, 0, size));
				}
			} else {
				output.int(0);
				output.laidOut(size, fill);
			}
			#else
			output.int(0);
			output.laidOut(size, fill);
			#end
			headers.push(codec.meta[0]);
			headers.push(codec.meta[1]);
			headers.push(codec.meta[2]);
			headers.push(codec.meta[3]);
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
		}
		output.laidOut(headers.length * 4, (target, base) -> {
			for (index in 0...headers.length)
				target.setInt32(base + index * 4, headers[index]);
		});
	}

	/**
	 * The function described by the compact header at byte offset `headerOffset` in `headers` (written by
	 * `writeSharedCompressed`), without decoding or decompressing the body: `decode` gives the body at the first read of it.
	 */
	public static function decodeSharedHeader(headers:Bytes, headerOffset:Int, identities:IrIdentityReader,
			@:escaping decode:() -> IrBody):IrFunction {
		var name = identities.text(headers.getInt32(headerOffset));
		var result = IrTypeIds.type(identities.type(headers.getInt32(headerOffset + 4)));
		var inlineHint = IrBodyReader.flag(headers.getInt32(headerOffset + 8));
		var retention:IrRetention = headers.getInt32(headerOffset + 12);
		var kindLen = headers.getInt32(headerOffset + 16);
		var kindInts = [for (i in 0...kindLen) headers.getInt32(headerOffset + 20 + i * 4)];
		var argAt = headerOffset + 20 + kindLen * 4;
		var argCount = headers.getInt32(argAt);
		argAt += 4;
		var arguments = [for (_ in 0...argCount) {
			var id = headers.getInt32(argAt);
			var argName = identities.text(headers.getInt32(argAt + 4));
			var argType = IrTypeIds.type(identities.type(headers.getInt32(argAt + 8)));
			argAt += 12;
			new compiler.ir.model.Ir.IrValue(id, argName, argType);
		}];
		var kind = new IrKindReader(identities, kindInts).read();
		return IrFunction.ofStored(name, arguments, result, inlineHint, retention, kind, decode);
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
		return haxe.crypto.Base64
			.encode(portable.ContentDigest.make(new IrBodyCodec(new IrIdentityWriter(true, false), false)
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
	var target:Bytes = haxe.io.Bytes.alloc(0);

	var intsAt = 0;
	var floatsAt = 0;
	var stringsAt = 0;
	var ints = 0;
	var floats = 0;
	var strings = 0;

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
			var opcodesCol = body.opcodes,
				outputsCol = body.outputs,
				operandPoolCol = body.operandPool;
			rows = opcodesCol.length;
			operands = operandPoolCol.length;
			for (row in 0...rows) {
				var output = outputsCol[row];
				if (output >= 0)
					named[output] = true;
			}
			for (index in 0...operands)
				named[operandPoolCol[index]] = true;
			if (body.floats.length > 0 || body.strings.length > 0 || body.ints.length > 0) {
				for (row in 0...rows) {
					var op:IrOpcode = opcodesCol[row];
					switch op.aux() {
						case FloatIndex: floats++;
						case StringIndex: strings++;
						case IntRun, SymbolRun: ints += body.runLength(row);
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
						case IntRun, SymbolRun: ints += body.runLength(row);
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
		var valueTypesCol = body.valueTypes, valueNamesArr = body.valueNames;
		for (id in 0...namedLength) {
			if (!named[id]) {
				bytes.setInt32(types + id * 4, -1);
				if (!fingerprint)
					bytes.setInt32(names + id * 4, -1);
				continue;
			}
			var typeId = valueTypesCol[id];
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			bytes.setInt32(types + id * 4, type(typeId));
			if (!fingerprint)
				bytes.setInt32(names + id * 4, string(valueNamesArr[id]));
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
		ints = floats = strings = 0;
		if (!body.edited) {
			body.argumentIds.writeTo(bytes, base + offsets[ARGUMENTS]);
			body.blockIds.writeTo(bytes, blockIds);
			var blockCount = body.blockIds.length,
				firstRows = body.blockFirstRows,
				lastRows = body.blockLastRows;
			for (block in 0...blockCount) {
				var first = firstRows[block];
				bytes.setInt32(blockRows + block * 4, first < 0 ? 0 : lastRows[block] - first + 1);
			}
			body.opcodes.writeTo(bytes, opcodes);
			body.outputs.writeTo(bytes, outputs);
			body.operandEnds.writeTo(bytes, operandEnds);
			body.operandPool.writeTo(bytes, operands);
			var rowCount = body.opcodes.length, posCol = body.positions;
			if (!fingerprint) {
				for (row in 0...rowCount) {
					var rowAt = row * 4;
					bytes.setInt32(auxes + rowAt, aux(body, row));
					bytes.setInt32(positions + rowAt,
						identities.position(compiler.ir.model.IrPosition.ofInt(posCol[row])));
				}
			} else {
				for (row in 0...rowCount)
					bytes.setInt32(auxes + row * 4, aux(body, row));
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
				bytes.setInt32(at + 12, anchor(body.bindingAnchor(index)));
				bytes.setInt32(at + 16, body.bindingScopeStart(index));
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
		var size = measure(body), written = haxe.io.Bytes.alloc(size);
		fill(written, 0);
		var from = offsets[VALUE_TYPES];
		identities.measure(lengths);
		var total = place(lengths, offsets), result = haxe.io.Bytes.alloc(total);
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
		};
	}

	inline function poolInt(value:Int):Void {
		target.setInt32(intsAt + ints * 4, value);
		ints++;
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
			case OptionalScalar(original):
				out.push(8);
				out.push(original == null ? -1 : string(original));
			case NullableScalarArguments:
				out.push(9);
			case WasmClosureRestore:
				out.push(10);
			case ScalarArguments:
				out.push(11);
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
				out.push(string(subject.toString()));
				out.push(string(operation));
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

	/**
	 * Lays out sections of `lengths` entries: each starts where the one before ends, on an 8-byte boundary, after the header and
	 * the section table. Puts where each starts in `offsets`, and gives the size.
	 */
	@:allow(compiler.ir.codec)
	static function place(lengths:Array<Int>, offsets:Array<Int>):Int {
		var offset = align((HEADER_WORDS + 2 * SECTIONS) * 4);
		for (section in 0...SECTIONS) {
			offsets[section] = offset;
			offset = align(offset + lengths[section] * elementSize(section));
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
			if (lengths[section] < 0 || lengths[section] > MAX_COUNT)
				throw new InternalError('IR body section $section length ${lengths[section]} exceeds maximum $MAX_COUNT');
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
			if (offset != end || length < 0 || length > MAX_COUNT
				|| length * elementSize(section) > bytes.length - offset)
				throw new InternalError(offset + length * elementSize(section) > bytes.length
					? "Truncated IR body" : 'Invalid IR body section $section');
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

	/** The most entries a section or count may have. */
	public static inline final MAX_COUNT = 0x1000000;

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
@:nullSafety(Strict)
private class IrBodyReader {
	static inline final MAX_COUNT = IrBodyCodec.MAX_COUNT;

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
		if (meta.length != 4)
			throw new InternalError("Invalid IR body metadata");
		var valueTypes = column(IrBodyCodec.VALUE_TYPES), valueNames = column(IrBodyCodec.VALUE_NAMES);
		var arguments = [for (id in column(IrBodyCodec.ARGUMENTS)) {
			if (id < 0 || id >= valueTypes.length || id >= valueNames.length || valueTypes[id] < 0)
				throw new InternalError('IR body names value $id, which it does not declare');
			new compiler.ir.model.Ir.IrValue(id, text(valueNames[id]), IrTypeIds.type(type(valueTypes[id])));
		}];
		return IrFunction.ofStored(text(meta[0]), arguments, IrTypeIds.type(type(meta[1])), flag(meta[2]), meta[3],
			new IrKindReader(identities, column(IrBodyCodec.KIND)).read(), decode);
	}

	public function read():IrBody {
		var meta = column(IrBodyCodec.META);
		if (meta.length != 4)
			throw new InternalError("Invalid IR body metadata");
		var name = text(meta[0]), result = type(meta[1]), inlineHint = flag(meta[2]), retention:IrRetention = meta[3];
		var kind = new IrKindReader(identities, column(IrBodyCodec.KIND)).read();

		// The columns are copied as they lie, then their ids made this process's in place.
		var stored = new IrBodyColumns();
		var valueTypes = section(IrBodyCodec.VALUE_TYPES),
			valueCount = valueTypes.length,
			names = offsets[IrBodyCodec.VALUE_NAMES],
			valueNames:Array<String> = [];
		if (lengths[IrBodyCodec.VALUE_NAMES] != valueCount)
			throw new InternalError("IR body value columns differ in length");
		for (id in 0...valueCount) {
			var typeIndex = valueTypes[id], nameIndex = bytes.getInt32(names + id * 4);
			if (typeIndex >= 0) {
				valueNames.push(text(nameIndex));
				valueTypes[id] = type(typeIndex);
			} else if (nameIndex != -1)
				throw new InternalError('IR body names value $id, which has no type');
			else
				valueNames.push("");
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
			if (blockRows[index] < 0 || blockRows[index] > MAX_COUNT)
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
			bindingAnchors.push(anchor(field(3)));
			bindingStarts.push(field(4));
			bindingEnds.push(field(5));
			at += IrBodyCodec.BINDING_STRIDE;
		}

		stored.opcodes = opcodes;
		stored.outputs = outputs;
		stored.auxes = auxes;
		stored.positions = positions;
		stored.operandEnds = operandEnds;
		stored.operands = operands;
		stored.ints = ints;
		stored.floats = floats;
		stored.strings = strings;
		stored.blockIds = blockIds;
		stored.blockRows = blockRows;
		stored.valueTypes = valueTypes;
		stored.valueNames = valueNames;
		stored.argumentIds = argumentIds;
		stored.bindingIdentities = bindingIdentities;
		stored.bindingNames = bindingNames;
		stored.bindingAnchors = bindingAnchors;
		stored.bindingStarts = bindingStarts;
		stored.bindingEnds = bindingEnds;
		stored.bindingValues = bindingValues;
		return IrBody.ofColumns(name, kind, result, inlineHint, retention, stored);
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
				if (count < 0 || count > MAX_COUNT)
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
				if (count < 0 || count > MAX_COUNT)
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
@:nullSafety(Strict)
private class IrKindReader {
	final identities:IrIdentityReader;
	final ints:Array<Int>;
	var at = 0;

	public function new(identities:IrIdentityReader, ints:Array<Int>) {
		this.identities = identities;
		this.ints = ints;
	}

	public function read():IrFunctionKind {
		var kind:IrFunctionKind = switch next() {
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
				var original = next();
				OptionalScalar(original < 0 ? null : identities.text(original));
			case 9: NullableScalarArguments;
			case 10: WasmClosureRestore;
			case 11: ScalarArguments;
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
				var subject = compiler.ir.model.TypeKey.fromPersisted(text());
				Provider(subject, cast text());
			case 17: DefaultArgumentsEntry;
			default: throw new InternalError("Invalid IR function kind");
		};
		if (at != ints.length)
			throw new InternalError("Trailing IR function kind data");
		return kind;
	}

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
			throw new InternalError("Invalid value-array slot path");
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
}
