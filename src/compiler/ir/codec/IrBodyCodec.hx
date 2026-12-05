package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrFunction.IrValueArraySlotOperation;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/**
 * A function's body as bytes (ADR 0025, 6 and 7; `docs/design/IR_CORE_COLUMNS.md`, step 5): a header, a table of sections, and
 * the sections, each a column of little-endian 32-bit integers (or 64-bit floats, or bytes) starting on an 8-byte boundary, so
 * a reader can take a column where it lies. The rows are written in block order, so rows that edits unlinked are not written
 * and two bodies with the same rows in the same blocks write the same bytes.
 *
 * No id of this process is written. What a row holds by id (a type, a symbol, a source anchor, the reason a position names) is
 * an index into the body's identity sections, which hold the types and texts themselves; reading remaps each to this process's
 * id. A store that seeds the process's tables from its identity table (ADR 0025, 3) makes that remapping the identity.
 *
 * `fingerprint` writes what the function does and nothing of where it came from: no name, value names, positions or debug
 * bindings, and lambda ordinals left out of every name (`IrTypeCodec.withoutOrdinals`). Its bytes are hashed, never read back.
 */
@:nullSafety(Strict)
class IrBodyCodec {
	public static inline final MAGIC = 0x43425249; // "IRBC", little-endian
	public static inline final VERSION = 1;
	public static inline final HEADER_WORDS = 4;

	static inline final IDENTIFIED = 0;
	static inline final FINGERPRINT = 1;

	// Sections, in the order of the section table.
	public static inline final META = 0;
	public static inline final KIND = 1;
	public static inline final STRING_ENDS = 2;
	public static inline final STRING_BYTES = 3;
	public static inline final TYPE_ENDS = 4;
	public static inline final TYPE_BYTES = 5;
	public static inline final SYMBOLS = 6;
	public static inline final ANCHORS = 7;
	public static inline final VALUE_TYPES = 8;
	public static inline final VALUE_NAMES = 9;
	public static inline final ARGUMENTS = 10;
	public static inline final BLOCK_IDS = 11;
	public static inline final BLOCK_ROWS = 12;
	public static inline final OPCODES = 13;
	public static inline final OUTPUTS = 14;
	public static inline final OPERAND_ENDS = 15;
	public static inline final OPERANDS = 16;
	public static inline final AUXES = 17;
	public static inline final INTS = 18;
	public static inline final FLOATS = 19;
	public static inline final STRINGS = 20;
	public static inline final POSITIONS = 21;
	public static inline final BINDINGS = 22;
	public static inline final SECTIONS = 23;

	/** The integers per row of `POSITIONS`: flags, reason, anchor, start, end, line, column, end line, end column. */
	public static inline final POSITION_STRIDE = 9;

	/** The integers per binding of `BINDINGS`: identity, name, value, anchor, scope start, scope end. */
	public static inline final BINDING_STRIDE = 6;

	public static inline final LOCATED = 1;
	public static inline final GENERATED_TEXT = 2;
	public static inline final GENERATED = 4;

	/** The bytes of `fn`'s body, everything it holds. */
	public static function encode(fn:IrFunction):Bytes
		return new IrBodyCodec(false).write(bodyOf(fn));

	/** The function these bytes (from `encode`) are, its body frozen. */
	public static function decode(bytes:Bytes):IrFunction
		return IrFunction.ofBody(decodeBody(bytes));

	/** The frozen body these bytes (from `encode`) are. */
	public static function decodeBody(bytes:Bytes):IrBody
		return new IrBodyReader(bytes).read();

	/**
	 * Identifies what a function does, leaving out its name and where its code came from: two functions with the same fingerprint
	 * run the same code, wherever their source sits and whatever they are called. Lambda ordinals are left out of the names it
	 * mentions, so a lambda that only moved among its siblings keeps its fingerprint even though its environment and nested
	 * lambdas are renamed with it (see `LambdaAlignment`).
	 */
	public static function codeFingerprint(fn:IrFunction):String
		return haxe.crypto.Base64.encode(build.execution.ContentDigest.make(new IrBodyCodec(true).write(bodyOf(fn))));

	/** `fn`'s body, or its objects encoded for this read alone: a function made of objects keeps no body a reader made. */
	static function bodyOf(fn:IrFunction):IrBody {
		var known = fn.body;
		return known != null ? known : IrBodyBuilder.encode(fn);
	}

	final fingerprint:Bool;
	final sections:Array<Array<Int>> = [for (_ in 0...SECTIONS)[]];
	final floats:Array<Float> = [];
	final stringIndices:Map<String, Int> = [];
	final stringBytes = new BytesOutput();
	final typeIndices:Map<Int, Int> = [];
	final typeBytes = new BytesOutput();
	final symbolIndices:Map<Int, Int> = [];
	final anchorIndices:Map<Int, Int> = [];

	function new(fingerprint:Bool) {
		this.fingerprint = fingerprint;
		stringBytes.bigEndian = false;
		typeBytes.bigEndian = false;
	}

	function write(body:IrBody):Bytes {
		// The rows in block order, and the values they, the arguments and the bindings name: the rest is not written.
		var rows:Array<Int> = [], named:Array<Bool> = [for (_ in 0...body.valueLimit()) false];
		for (index in 0...body.argumentCount())
			named[body.argument(index)] = true;
		var blockIds = sections[BLOCK_IDS], blockRows = sections[BLOCK_ROWS];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), count = 0;
			while (row >= 0) {
				rows.push(row);
				count++;
				var output = body.output(row);
				if (output.exists())
					named[output] = true;
				for (operand in 0...body.operandCount(row))
					named[body.operand(row, operand)] = true;
				row = body.nextRow(row);
			}
			blockIds.push(body.blockId(block));
			blockRows.push(count);
		}
		if (!fingerprint)
			for (index in 0...body.bindingCount())
				named[body.bindingValue(index)] = true;

		var meta = sections[META];
		meta.push(fingerprint ? -1 : string(body.name));
		meta.push(type(body.result));
		meta.push(body.inlineHint ? 1 : 0);
		meta.push(body.retention);
		writeKind(sections[KIND], body.kind);

		var valueTypes = sections[VALUE_TYPES], valueNames = sections[VALUE_NAMES];
		for (id in 0...named.length) {
			if (!named[id]) {
				valueTypes.push(-1);
				if (!fingerprint)
					valueNames.push(-1);
				continue;
			}
			var value = IrValueId.of(id), typeId = body.valueTypeId(value);
			if (typeId < 0)
				throw new InternalError('IR body ${body.name} names value $id, which has no type');
			valueTypes.push(type(typeId));
			if (!fingerprint)
				valueNames.push(string(body.valueName(value)));
		}
		for (index in 0...body.argumentCount())
			sections[ARGUMENTS].push(body.argument(index));

		var opcodes = sections[OPCODES],
			outputs = sections[OUTPUTS],
			operandEnds = sections[OPERAND_ENDS],
			operands = sections[OPERANDS],
			auxes = sections[AUXES];
		for (row in rows) {
			opcodes.push(body.opcode(row));
			outputs.push(body.output(row));
			for (operand in 0...body.operandCount(row))
				operands.push(body.operand(row, operand));
			operandEnds.push(operands.length);
			auxes.push(aux(body, row));
		}
		if (!fingerprint) {
			var positions = sections[POSITIONS];
			for (row in rows) {
				var position = body.position(row), reason = position.generatedReason(), located = position.located();
				positions.push((located ? LOCATED : 0) | (located && position.generatedText() ? GENERATED_TEXT : 0)
					| (reason != null ? GENERATED : 0));
				positions.push(reason != null ? string(reason) : -1);
				positions.push(located ? anchor(position.anchor()) : -1);
				positions.push(located ? position.start() : 0);
				positions.push(located ? position.end() : 0);
				positions.push(located ? position.line() : 0);
				positions.push(located ? position.column() : 0);
				positions.push(located ? position.endLine() : 0);
				positions.push(located ? position.endColumn() : 0);
			}
			var bindings = sections[BINDINGS];
			for (index in 0...body.bindingCount()) {
				bindings.push(string(body.bindingIdentity(index)));
				bindings.push(string(body.bindingName(index)));
				bindings.push(body.bindingValue(index));
				bindings.push(anchor(body.bindingAnchor(index)));
				bindings.push(body.bindingScopeStart(index));
				bindings.push(body.bindingScopeEnd(index));
			}
		}
		return layOut();
	}

	/** Row `row`'s auxiliary field, its ids made indices into the identity sections and its pool entries copied. */
	function aux(body:IrBody, row:Int):Int {
		var value = body.aux(row), ints = sections[INTS];
		return switch body.opcode(row).aux() {
			case Plain: value;
			case FloatIndex:
				floats.push(body.float(row));
				floats.length - 1;
			case StringIndex:
				var constants = sections[STRINGS];
				constants.push(string(body.string(row)));
				constants.length - 1;
			case TypeId: type(value);
			case SymbolId: symbol(value);
			case SymbolFlag: symbol(value >> 1) << 1 | (value & 1);
			case IntRun:
				var start = ints.length;
				for (index in 0...body.runLength(row))
					ints.push(body.auxInt(row, index));
				start;
			case SymbolRun:
				var start = ints.length;
				ints.push(symbol(body.auxInt(row, 0)));
				for (index in 1...body.runLength(row))
					ints.push(body.auxInt(row, index));
				start;
		};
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

	/** The index of `text` among the body's strings, with lambda ordinals left out in a fingerprint. */
	function string(text:String):Int {
		var written = fingerprint ? IrTypeCodec.withoutOrdinals(text) : text, known = stringIndices.get(written);
		if (known != null)
			return known;
		var ends = sections[STRING_ENDS], index = ends.length, bytes = haxe.io.Bytes.ofString(written);
		stringBytes.writeFullBytes(bytes, 0, bytes.length);
		ends.push(stringBytes.length);
		stringIndices.set(written, index);
		return index;
	}

	/** The index among the body's types of the type with id `id`. */
	function type(id:Int):Int {
		var known = typeIndices.get(id);
		if (known != null)
			return known;
		var ends = sections[TYPE_ENDS], index = ends.length;
		IrTypeCodec.writeType(typeBytes, IrTypeIds.type(id), 0, fingerprint);
		ends.push(typeBytes.length);
		typeIndices.set(id, index);
		return index;
	}

	inline function typeOf(type:IrType):Int
		return this.type(IrTypeIds.id(type));

	/** The index among the body's symbols of the symbol with id `id`. */
	function symbol(id:Int):Int {
		var known = symbolIndices.get(id);
		if (known != null)
			return known;
		var symbols = sections[SYMBOLS], index = symbols.length;
		symbols.push(string(IrSymbol.at(id).name));
		symbolIndices.set(id, index);
		return index;
	}

	/** The index among the body's anchors of anchor `id`, written by its file and name, which outlive this process's numbering. */
	function anchor(id:Int):Int {
		var known = anchorIndices.get(id);
		if (known != null)
			return known;
		var anchors = sections[ANCHORS], index = anchors.length, entry = compiler.core.SourceAnchor.at(id);
		anchors.push(string(entry.path + "\n" + entry.key));
		anchorIndices.set(id, index);
		return index;
	}

	/** The header, the section table (an offset and a length per section) and the sections, each on an 8-byte boundary. */
	function layOut():Bytes {
		var texts = stringBytes.getBytes(), typeData = typeBytes.getBytes();
		var lengths:Array<Int> = [], offsets:Array<Int> = [], offset = align((HEADER_WORDS + 2 * SECTIONS) * 4);
		for (section in 0...SECTIONS) {
			var length = switch section {
				case STRING_BYTES: texts.length;
				case TYPE_BYTES: typeData.length;
				case FLOATS: floats.length;
				default: sections[section].length;
			};
			lengths.push(length);
			offsets.push(offset);
			offset = align(offset + length * elementSize(section));
		}
		var result = haxe.io.Bytes.alloc(offset);
		result.fill(0, offset, 0);
		result.setInt32(0, MAGIC);
		result.setInt32(4, VERSION);
		result.setInt32(8, fingerprint ? FINGERPRINT : IDENTIFIED);
		result.setInt32(12, SECTIONS);
		for (section in 0...SECTIONS) {
			result.setInt32((HEADER_WORDS + 2 * section) * 4, offsets[section]);
			result.setInt32((HEADER_WORDS + 2 * section + 1) * 4, lengths[section]);
			var at = offsets[section];
			switch section {
				case STRING_BYTES:
					result.blit(at, texts, 0, texts.length);
				case TYPE_BYTES:
					result.blit(at, typeData, 0, typeData.length);
				case FLOATS:
					for (index in 0...floats.length)
						result.setDouble(at + index * 8, floats[index]);
				default:
					var column = sections[section];
					for (index in 0...column.length)
						result.setInt32(at + index * 4, column[index]);
			}
		}
		return result;
	}

	public static inline function elementSize(section:Int):Int
		return switch section {
			case STRING_BYTES, TYPE_BYTES: 1;
			case FLOATS: 8;
			default: 4;
		};

	public static inline function align(offset:Int):Int
		return (offset + 7) & ~7;
}

/** Reads what `IrBodyCodec` wrote into a new body, checking every section, index and reference as it goes. */
@:nullSafety(Strict)
private class IrBodyReader {
	static inline final MAX_COUNT = 0x1000000;

	final bytes:Bytes;
	final offsets:Array<Int> = [];
	final lengths:Array<Int> = [];
	final strings:Array<String> = [];
	final types:Array<Int> = [];
	final symbols:Array<Int> = [];
	final anchors:Array<Int> = [];

	/** The ids of the body's blocks. */
	final blocks:Map<Int, Bool> = [];

	public function new(bytes:Bytes)
		this.bytes = bytes;

	public function read():IrBody {
		readHeader();
		var stringEnds = column(IrBodyCodec.STRING_ENDS), start = 0;
		for (end in stringEnds) {
			if (end < start || end > lengths[IrBodyCodec.STRING_BYTES])
				throw new InternalError("Invalid IR body string table");
			strings.push(bytes.getString(offsets[IrBodyCodec.STRING_BYTES] + start, end - start));
			start = end;
		}
		start = 0;
		for (end in column(IrBodyCodec.TYPE_ENDS)) {
			if (end < start || end > lengths[IrBodyCodec.TYPE_BYTES])
				throw new InternalError("Invalid IR body type table");
			var input = new BytesInput(bytes.sub(offsets[IrBodyCodec.TYPE_BYTES] + start, end - start));
			input.bigEndian = false;
			var type = try IrTypeCodec.readType(input, end - start,
				0) catch (_:haxe.io.Eof) throw new InternalError("Truncated IR body type");
			if (input.position != end - start)
				throw new InternalError("Trailing IR body type data");
			types.push(IrTypeIds.id(type));
			start = end;
		}
		for (index in column(IrBodyCodec.SYMBOLS))
			symbols.push(IrSymbol.of(text(index)).id);
		for (index in column(IrBodyCodec.ANCHORS))
			anchors.push(anchorOf(text(index)));

		var meta = column(IrBodyCodec.META);
		if (meta.length != 4)
			throw new InternalError("Invalid IR body metadata");
		var name = text(meta[0]), result = type(meta[1]), inlineHint = flag(meta[2]), retention:IrRetention = meta[3];
		var kind = new IrKindReader(this, column(IrBodyCodec.KIND)).read();

		var builder = new IrBodyBuilder();
		var valueTypes = column(IrBodyCodec.VALUE_TYPES),
			valueNames = column(IrBodyCodec.VALUE_NAMES),
			valueCount = valueTypes.length;
		if (valueNames.length != valueCount)
			throw new InternalError("IR body value columns differ in length");
		for (id in 0...valueCount) {
			var typeIndex = valueTypes[id];
			if (typeIndex >= 0)
				builder.defineValue(IrValueId.of(id), text(valueNames[id]), type(typeIndex));
			else if (valueNames[id] != -1)
				throw new InternalError('IR body names value $id, which has no type');
		}
		inline function value(id:Int):IrValueId {
			if (id < 0 || id >= valueCount || valueTypes[id] < 0)
				throw new InternalError('IR body names value $id, which it does not declare');
			return IrValueId.of(id);
		}
		for (id in column(IrBodyCodec.ARGUMENTS))
			builder.addArgument(value(id));

		var blockIds = column(IrBodyCodec.BLOCK_IDS), blockRows = column(IrBodyCodec.BLOCK_ROWS), rowCount = 0;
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
		var opcodes = column(IrBodyCodec.OPCODES),
			outputs = column(IrBodyCodec.OUTPUTS),
			operandEnds = column(IrBodyCodec.OPERAND_ENDS),
			operands = column(IrBodyCodec.OPERANDS),
			auxes = column(IrBodyCodec.AUXES),
			ints = column(IrBodyCodec.INTS),
			constants = column(IrBodyCodec.STRINGS),
			positions = column(IrBodyCodec.POSITIONS);
		if (opcodes.length != rowCount || outputs.length != rowCount || operandEnds.length != rowCount
			|| auxes.length != rowCount || positions.length != rowCount * IrBodyCodec.POSITION_STRIDE)
			throw new InternalError("IR body row columns differ in length");
		var row = 0, operandStart = 0;
		for (index in 0...blockIds.length) {
			builder.beginBlock(blockIds[index]);
			for (_ in 0...blockRows[index]) {
				var code = opcodes[row];
				if (code < 0 || code >= IrOpcode.COUNT)
					throw new InternalError('Invalid IR opcode $code');
				var opcode:IrOpcode = code, operandEnd = operandEnds[row];
				if (operandEnd < operandStart || operandEnd > operands.length)
					throw new InternalError("Invalid IR body operand range");
				for (at in operandStart...operandEnd)
					builder.operandId(value(operands[at]));
				var output = outputs[row];
				if (output != -1)
					value(output);
				var aux = auxOf(builder, opcode, auxes[row], operandEnd - operandStart, ints, constants);
				builder.row(opcode, output, aux, position(positions, row));
				operandStart = operandEnd;
				row++;
			}
		}
		if (operandStart != operands.length)
			throw new InternalError("IR body has operands no row reads");
		var bindings = column(IrBodyCodec.BINDINGS);
		if (bindings.length % IrBodyCodec.BINDING_STRIDE != 0)
			throw new InternalError("Invalid IR body binding column");
		var at = 0;
		while (at < bindings.length) {
			builder.bindingOf(text(bindings[at]), text(bindings[at + 1]), value(bindings[at + 2]),
				anchor(bindings[at + 3]),
				bindings[at + 4], bindings[at + 5]);
			at += IrBodyCodec.BINDING_STRIDE;
		}
		return builder.finishAs(name, kind, result, inlineHint, retention).freeze(false);
	}

	function readHeader():Void {
		var table = IrBodyCodec.align((IrBodyCodec.HEADER_WORDS + 2 * IrBodyCodec.SECTIONS) * 4);
		if (bytes.length < IrBodyCodec.HEADER_WORDS * 4 || bytes.getInt32(0) != IrBodyCodec.MAGIC)
			throw new InternalError("Invalid IR body");
		if (bytes.getInt32(4) != IrBodyCodec.VERSION)
			throw new InternalError("Unsupported IR body version");
		switch bytes.getInt32(8) {
			case 0:
			// A fingerprint identifies code; it is compared, never read back.
			case 1: throw new InternalError("An IR body fingerprint cannot be decoded");
			default: throw new InternalError("Invalid IR body mode");
		}
		if (bytes.getInt32(12) != IrBodyCodec.SECTIONS || bytes.length < table)
			throw new InternalError("Invalid IR body section table");
		// Each section starts where the one before ends, aligned: one layout per body, so equal bodies are equal bytes.
		var end = table;
		for (section in 0...IrBodyCodec.SECTIONS) {
			var offset = bytes.getInt32((IrBodyCodec.HEADER_WORDS + 2 * section) * 4),
				length = bytes.getInt32((IrBodyCodec.HEADER_WORDS + 2 * section + 1) * 4);
			if (offset != end || length < 0 || length > MAX_COUNT
				|| length * IrBodyCodec.elementSize(section) > bytes.length - offset)
				throw new InternalError(offset + length * IrBodyCodec.elementSize(section) > bytes.length
					? "Truncated IR body" : 'Invalid IR body section $section');
			offsets.push(offset);
			lengths.push(length);
			end = IrBodyCodec.align(offset + length * IrBodyCodec.elementSize(section));
		}
		if (end != bytes.length)
			throw new InternalError(end > bytes.length ? "Truncated IR body" : "Trailing IR body data");
	}

	/** Section `section`'s 32-bit integers. */
	function column(section:Int):Array<Int> {
		var at = offsets[section];
		return [for (index in 0...lengths[section]) bytes.getInt32(at + index * 4)];
	}

	/** Row `row`'s auxiliary field, its indices made this process's ids and its pool entries made the builder's. */
	function auxOf(builder:IrBodyBuilder, opcode:IrOpcode, aux:Int, operandCount:Int, ints:Array<Int>,
			constants:Array<Int>):Int
		return switch opcode.aux() {
			case Plain: opcode == IrOpcode.Jump ? block(aux) : aux;
			case FloatIndex:
				if (aux < 0 || aux >= lengths[IrBodyCodec.FLOATS])
					throw new InternalError("Invalid IR body float");
				builder.float(bytes.getDouble(offsets[IrBodyCodec.FLOATS] + aux * 8));
			case StringIndex:
				if (aux < 0 || aux >= constants.length)
					throw new InternalError("Invalid IR body string constant");
				builder.string(text(constants[aux]));
			case TypeId: type(aux);
			case SymbolId: symbol(aux);
			case SymbolFlag: symbol(aux >> 1) << 1 | (aux & 1);
			case SymbolRun:
				var start = builder.poolStart();
				builder.int(symbol(entry(ints, aux)));
				builder.int(entry(ints, aux + 1));
				start;
			case IntRun: copyRun(builder, opcode, aux, operandCount, ints);
		};

	/** A run of `opcode`'s shape (`IrBody.runLength`) from `ints` at `at`, its blocks and flags checked; gives where it starts. */
	function copyRun(builder:IrBodyBuilder, opcode:IrOpcode, at:Int, operandCount:Int, ints:Array<Int>):Int {
		var start = builder.poolStart();
		switch opcode {
			case IrOpcode.Phi:
				for (index in 0...operandCount)
					builder.int(block(entry(ints, at + index)));
			case IrOpcode.StaticDataAddress:
				var count = entry(ints, at);
				if (count < 0 || count > MAX_COUNT)
					throw new InternalError("Invalid IR static data length");
				builder.int(count);
				for (index in 0...count)
					builder.int(entry(ints, at + 1 + index));
			case IrOpcode.BeginTry:
				builder.int(block(entry(ints, at)));
				builder.int(block(entry(ints, at + 1)));
				builder.int(flag(entry(ints, at + 2)) ? 1 : 0);
			case IrOpcode.EndTry:
				builder.int(block(entry(ints, at)));
				builder.int(flag(entry(ints, at + 1)) ? 1 : 0);
			case IrOpcode.Branch:
				builder.int(block(entry(ints, at)));
				builder.int(block(entry(ints, at + 1)));
			case IrOpcode.Switch:
				builder.int(block(entry(ints, at)));
				var count = entry(ints, at + 1);
				if (count < 0 || count > MAX_COUNT)
					throw new InternalError("Invalid IR switch target count");
				builder.int(count);
				for (index in 0...count)
					builder.int(block(entry(ints, at + 2 + index)));
			case IrOpcode.EnumField:
				builder.int(entry(ints, at));
				builder.int(entry(ints, at + 1));
			default:
				throw new InternalError('IR opcode $opcode has no run');
		}
		return start;
	}

	static function entry(ints:Array<Int>, index:Int):Int {
		if (index < 0 || index >= ints.length)
			throw new InternalError("IR body run is out of range");
		return ints[index];
	}

	function position(positions:Array<Int>, row:Int):IrPosition {
		var at = row * IrBodyCodec.POSITION_STRIDE, flags = positions[at];
		if (flags < 0 || flags > 7)
			throw new InternalError("Invalid IR position flags");
		var reason = flags & IrBodyCodec.GENERATED != 0 ? text(positions[at + 1]) : null;
		if (flags & IrBodyCodec.LOCATED == 0)
			return IrPosition.make(false, 0, 0, 0, 0, 0, 0, 0, false, reason);
		return IrPosition.make(true, anchor(positions[at + 2]), positions[at + 3], positions[at + 4], positions[at + 5],
			positions[at + 6], positions[at + 7], positions[at + 8], flags & IrBodyCodec.GENERATED_TEXT != 0, reason);
	}

	public function block(id:Int):Int {
		if (!blocks.exists(id))
			throw new InternalError('IR body names block $id, which it does not have');
		return id;
	}

	public function text(index:Int):String {
		if (index < 0 || index >= strings.length)
			throw new InternalError('IR body names string $index, which it does not have');
		return strings[index];
	}

	public function type(index:Int):Int {
		if (index < 0 || index >= types.length)
			throw new InternalError('IR body names type $index, which it does not have');
		return types[index];
	}

	function symbol(index:Int):Int {
		if (index < 0 || index >= symbols.length)
			throw new InternalError('IR body names symbol $index, which it does not have');
		return symbols[index];
	}

	function anchor(index:Int):Int {
		if (index < 0 || index >= anchors.length)
			throw new InternalError('IR body names anchor $index, which it does not have');
		return anchors[index];
	}

	static function anchorOf(text:String):Int {
		var separator = text.indexOf("\n");
		if (separator <= 0)
			throw new InternalError("Invalid IR source anchor");
		return compiler.core.SourceAnchor.of(text.substr(0, separator), text.substr(separator + 1)).id;
	}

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
	final reader:IrBodyReader;
	final ints:Array<Int>;
	var at = 0;

	public function new(reader:IrBodyReader, ints:Array<Int>) {
		this.reader = reader;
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
				OptionalScalar(original < 0 ? null : reader.text(original));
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
		return reader.text(next());

	inline function type():IrType
		return IrTypeIds.type(reader.type(next()));

	inline function flag():Bool
		return IrBodyReader.flag(next());
}
