package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.model.Ir.IrBlock;
import compiler.ir.model.Ir.IrInstruction;
import compiler.ir.model.Ir.IrTerminator;
import compiler.ir.model.Ir.IrValue;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrValueArraySlotOperation;
import compiler.ir.codec.IrInstructionCodec;
import compiler.ir.codec.IrTerminatorCodec;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.codec.IrValueTableCodec;
import compiler.ir.verify.IrVerifier;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;
import compiler.ir.model.SourceProvenance.SourceLocation;
import compiler.ir.model.SourceProvenance.SourceOrigin;

/** Deterministic framing for a complete SSA IR function. */
@:nullSafety(Strict)
class IrFunctionStateCodec {
	static inline final VERSION = 22;
	static inline final MAX_BLOCKS = 0x100000;
	static inline final MAX_INSTRUCTIONS = 0x1000000;

	public static function encode(fn:IrFunction):Bytes
		return encodeFunction(fn, true);

	/**
	 * Identifies what a function does, leaving out its name and where its code came from: two functions with the same
	 * fingerprint run the same code, wherever their source sits and whatever they are called. SourceLambda ordinals are left out of
	 * the names it mentions (`IrTypeCodec.withoutOrdinals`), so a lambda that only moved among its siblings keeps its
	 * fingerprint even though its environment and nested lambdas are renamed with it (see `LambdaAlignment`).
	 */
	public static function codeFingerprint(fn:IrFunction):String
		return haxe.crypto.Base64.encode(build.execution.ContentDigest.make(encodeFunction(fn, false, true)));

	/** With `erase`, names lose their lambda ordinals (see `codeFingerprint`). */
	static function encodeFunction(fn:IrFunction, identified:Bool, erase:Bool = false):Bytes {
		var values:Map<Int, IrValue> = [];
		for (argument in fn.arguments)
			collectValue(argument, values);
		if (identified)
			for (binding in fn.debugBindings)
				collectValue(binding.value, values);
		for (block in fn.blocks) {
			for (instruction in block.instructions)
				collectInstruction(instruction.value, values);
			var terminator = block.terminator;
			if (terminator != null)
				collectTerminator(terminator.value, values);
		}
		var valueBytes = IrValueTableCodec.encode([for (_ => value in values) value], identified, erase),
			output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("IRF");
		output.writeByte(VERSION);
		writeBytes(output, valueBytes);
		IrTypeCodec.writeString(output, identified ? fn.name : "");
		output.writeInt32(fn.arguments.length);
		for (argument in fn.arguments)
			IrValueTableCodec.writeReference(output, argument);
		IrTypeCodec.writeType(output, fn.result, 0, erase);
		output.writeByte(fn.inlineHint ? 1 : 0);
		output.writeByte(fn.retention);
		switch fn.kind {
			case Ordinary:
				output.writeByte(0);
			case ClosureAdapter(source, target):
				output.writeByte(1);
				IrTypeCodec.writeType(output, source, 0, erase);
				IrTypeCodec.writeType(output, target, 0, erase);
			case ClosureCast(target):
				output.writeByte(2);
				IrTypeCodec.writeType(output, target, 0, erase);
			case ClosureVarargs(target):
				output.writeByte(3);
				IrTypeCodec.writeType(output, target, 0, erase);
			case GenericSpecialization(generic):
				output.writeByte(4);
				// Which source function it copies is where its code came from, which a fingerprint leaves out.
				IrTypeCodec.writeString(output, identified ? generic : "");
			case SourceLambda:
				output.writeByte(5);
			case IterationAdapter:
				output.writeByte(9);
			case GeneratedHelper:
				output.writeByte(10);
			case OptionalScalar(original):
				output.writeByte(15);
				output.writeByte(original == null ? 0 : 1);
				if (original != null)
					IrTypeCodec.writeString(output, original);
			case NullableScalarArguments:
				output.writeByte(17);
			case WasmClosureRestore:
				output.writeByte(19);
			case ScalarArguments:
				output.writeByte(20);
			case ValueArraySlot(namespace, element, operation):
				output.writeByte(22);
				// The namespace is a linkage identifier, not part of the helper's behavior.
				output.writeInt32(identified ? namespace : 0);
				IrTypeCodec.writeType(output, element, 0, erase);
				writeSlotOperation(output, operation, erase);
			case EnumEquality(reflective):
				output.writeByte(23);
				output.writeByte(reflective ? 1 : 0);
			case EnumDynamicUnbox(type):
				output.writeByte(24);
				IrTypeCodec.writeType(output, type, 0, erase);
			case EnumTagAdapter(type, box):
				output.writeByte(25);
				IrTypeCodec.writeType(output, type, 0, erase);
				output.writeByte(box ? 1 : 0);
			case Provider(subject, operation):
				output.writeByte(26);
				IrTypeCodec.writeString(output, subject.toString());
				IrTypeCodec.writeString(output, operation);
		}
		var debugBindings = identified ? fn.debugBindings : [];
		output.writeInt32(debugBindings.length);
		for (binding in debugBindings) {
			IrTypeCodec.writeString(output, binding.identity);
			IrTypeCodec.writeString(output, binding.name);
			IrValueTableCodec.writeReference(output, binding.value);
			writeAnchor(output, binding.anchor);
			output.writeInt32(binding.scopeStart);
			output.writeInt32(binding.scopeEnd);
		}
		// A fingerprint describes whatever the compiler holds, including functions still being built; only persisted state must be
		// complete.
		if (identified && fn.blocks.length == 0 || fn.blocks.length > MAX_BLOCKS)
			throw new InternalError("Invalid IR function block count");
		var blocks:Map<Int, Bool> = [];
		output.writeInt32(fn.blocks.length);
		for (block in fn.blocks) {
			var blockId:Int = block.id;
			if (blockId < 0 || blocks.exists(blockId))
				throw new InternalError("Duplicate or invalid IR block ID");
			blocks.set(blockId, true);
			output.writeInt32(blockId);
		}
		for (block in fn.blocks) {
			if (block.instructions.length > MAX_INSTRUCTIONS)
				throw new InternalError("Too many IR instructions");
			output.writeInt32(block.instructions.length);
			for (instruction in block.instructions) {
				writeBytes(output, IrInstructionCodec.encode(instruction.value, erase));
				if (identified)
					writeProvenance(output, instruction.provenance);
			}
			// An unreachable block may stay open, as the continuation of a try whose every path returns or throws; the verifiers
			// check only reachable blocks. Rejecting it here made every such function compare as changed on each live edit.
			var blockTerminator = block.terminator;
			if (blockTerminator == null) {
				output.writeInt32(-1);
				continue;
			}
			var terminator = new BytesOutput();
			terminator.bigEndian = false;
			IrTerminatorCodec.write(terminator, blockTerminator.value);
			writeBytes(output, terminator.getBytes());
			if (identified)
				writeProvenance(output, blockTerminator.provenance);
		}
		return output.getBytes();
	}

	public static function decode(bytes:Bytes):IrFunction {
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		try {
			if (input.readString(3) != "IRF")
				throw new InternalError("Invalid IR function state");
			var version = input.readByte();
			if (version != VERSION)
				throw new InternalError("Unsupported IR function state version");
			var valuesArray = IrValueTableCodec.decode(readBytes(input, bytes.length)),
				values = IrValueTableCodec.byId(valuesArray),
				name = IrTypeCodec.readString(input, bytes.length),
				argumentCount = input.readInt32();
			if (argumentCount < 0 || argumentCount > IrValueTableCodec.MAX_VALUES)
				throw new InternalError("Invalid IR function argument count");
			var arguments = [for (_ in 0...argumentCount) IrValueTableCodec.readReference(input, values)],
				result = IrTypeCodec.readType(input, bytes.length, 0),
				debugBindings:Array<compiler.ir.model.IrFunction.IrDebugBinding> = [];
			var inlineHint = input.readByte() != 0,
				retention:compiler.ir.model.IrFunction.IrRetention = input.readByte();
			var kind:compiler.ir.model.IrFunction.IrFunctionKind = switch input.readByte() {
				case 0: Ordinary;
				case 1: ClosureAdapter(IrTypeCodec.readType(input, bytes.length, 0),
					IrTypeCodec.readType(input, bytes.length, 0));
				case 2: ClosureCast(IrTypeCodec.readType(input, bytes.length, 0));
				case 3: ClosureVarargs(IrTypeCodec.readType(input, bytes.length, 0));
				case 4: GenericSpecialization(IrTypeCodec.readString(input, bytes.length));
				case 5: SourceLambda;
				case 9: IterationAdapter;
				case 10: GeneratedHelper;
				case 15:
					var present = input.readByte();
					if (present != 0 && present != 1)
						throw new InternalError("Invalid optional scalar origin");
					OptionalScalar(present == 0 ? null : IrTypeCodec.readString(input, bytes.length));
				case 17: NullableScalarArguments;
				case 19: WasmClosureRestore;
				case 20: ScalarArguments;
				case 22:
					var namespace = input.readInt32();
					if (namespace < 0)
						throw new InternalError("Invalid value-array slot namespace");
					ValueArraySlot(namespace, IrTypeCodec.readType(input, bytes.length, 0),
						readSlotOperation(input, bytes.length));
				case 23:
					var flag = input.readByte();
					if (flag != 0 && flag != 1)
						throw new InternalError("Invalid enum equality role");
					EnumEquality(flag == 1);
				case 24: EnumDynamicUnbox(IrTypeCodec.readType(input, bytes.length, 0));
				case 25:
					var type = IrTypeCodec.readType(input, bytes.length, 0), flag = input.readByte();
					if (flag != 0 && flag != 1)
						throw new InternalError("Invalid enum tag adapter role");
					EnumTagAdapter(type, flag == 1);
				case 26:
					var subject = compiler.ir.model.TypeKey.fromPersisted(IrTypeCodec.readString(input, bytes.length));
					Provider(subject, cast IrTypeCodec.readString(input, bytes.length));
				default: throw new InternalError("Invalid IR function kind");
			};
			var bindingCount = input.readInt32();
			if (bindingCount < 0 || bindingCount > IrValueTableCodec.MAX_VALUES)
				throw new InternalError("Invalid IR debug binding count");
			for (_ in 0...bindingCount) {
				var identity = IrTypeCodec.readString(input, bytes.length),
					name = IrTypeCodec.readString(input, bytes.length),
					value = IrValueTableCodec.readReference(input, values);
				debugBindings.push({
					identity: identity,
					name: name,
					value: value,
					anchor: readAnchor(input, bytes.length),
					scopeStart: input.readInt32(),
					scopeEnd: input.readInt32()
				});
			}
			var blockCount = input.readInt32();
			if (blockCount <= 0 || blockCount > MAX_BLOCKS)
				throw new InternalError("Invalid IR function block count");
			var blocks:Array<IrBlock> = [], blockIds:Map<Int, Bool> = [];
			for (_ in 0...blockCount) {
				var id = input.readInt32();
				if (id < 0 || blockIds.exists(id))
					throw new InternalError("Duplicate or invalid IR block ID");
				blockIds.set(id, true);
				blocks.push(new IrBlock(id));
			}
			for (block in blocks) {
				var instructionCount = input.readInt32();
				if (instructionCount < 0 || instructionCount > MAX_INSTRUCTIONS)
					throw new InternalError("Invalid IR instruction count");
				for (_ in 0...instructionCount) {
					var instruction = IrInstructionCodec.decode(readBytes(input, bytes.length), values),
						provenance = readProvenance(input, bytes.length);
					block.instructions.push(new Located(instruction, provenance));
				}
				var terminatorLength = input.readInt32();
				if (terminatorLength == -1)
					continue;
				var terminatorBytes = readSized(input, bytes.length, terminatorLength),
					terminatorInput = new BytesInput(terminatorBytes);
				terminatorInput.bigEndian = false;
				var decodedTerminator = IrTerminatorCodec.read(terminatorInput, values, blockIds);
				block.terminator = new Located(decodedTerminator, readProvenance(input, bytes.length));
				if (terminatorInput.position != terminatorBytes.length)
					throw new InternalError("Trailing IR terminator data");
			}
			if (input.position != bytes.length)
				throw new InternalError("Trailing IR function state data");
			return new IrFunction(name, arguments, result, blocks, kind, debugBindings, inlineHint, retention);
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated IR function state");
		}
	}

	static function writeProvenance(output:BytesOutput, provenance:SourceProvenance):Void {
		var location = provenance.location;
		output.writeByte(location == null ? 0 : 1);
		if (location != null) {
			writeAnchor(output, location.anchor);
			output.writeInt32(location.start);
			output.writeInt32(location.end);
			output.writeInt32(location.line);
			output.writeInt32(location.column);
			output.writeInt32(location.endLine);
			output.writeInt32(location.endColumn);
			output.writeByte(location.generatedText ? 1 : 0);
		}
		switch provenance.origin {
			case UserSource:
				output.writeByte(0);
			case CompilerGenerated(reason):
				output.writeByte(1);
				IrTypeCodec.writeString(output, reason);
		}
	}

	static function readProvenance(input:BytesInput, limit:Int):SourceProvenance {
		var hasLocation = input.readByte();
		if (hasLocation != 0 && hasLocation != 1)
			throw new InternalError("Invalid IR provenance location flag");
		var location:Null<SourceLocation> = null;
		if (hasLocation == 1)
			location = new SourceLocation(readAnchor(input, limit), input.readInt32(), input.readInt32(),
				input.readInt32(),
				input.readInt32(), input.readInt32(), input.readInt32(), input.readByte() != 0);
		var origin:SourceOrigin = switch input.readByte() {
			case 0: UserSource;
			case 1: CompilerGenerated(IrTypeCodec.readString(input, limit));
			default: throw new InternalError("Invalid IR provenance origin");
		};
		return new SourceProvenance(location, origin);
	}

	/** An anchor by its file and name, which outlive the process's numbering of anchors. */
	static function writeAnchor(output:BytesOutput, anchor:Int):Void {
		var entry = compiler.core.SourceAnchor.at(anchor);
		IrTypeCodec.writeString(output, entry.path + "\n" + entry.key);
	}

	static function readAnchor(input:BytesInput, limit:Int):Int {
		var text = IrTypeCodec.readString(input, limit), separator = text.indexOf("\n");
		if (separator <= 0)
			throw new InternalError("Invalid IR source anchor");
		return compiler.core.SourceAnchor.of(text.substr(0, separator), text.substr(separator + 1)).id;
	}

	public static function verify(functions:Array<IrFunction>, context:compiler.ir.model.Ir.IrProgram):Void {
		var program = new compiler.ir.model.Ir.IrProgram(context.entryPoint);
		program.natives = context.natives;
		program.cNatives = context.cNatives;
		program.objects = context.objects;
		program.interfaces = context.interfaces;
		program.enums = context.enums;
		program.staticFields = context.staticFields;
		program.functions = functions;
		IrVerifier.verify(program);
	}

	static function collectInstruction(instruction:IrInstruction, values:Map<Int, IrValue>):Void {
		switch instruction {
			case Phi(output, inputs):
				collectValue(output, values);
				for (input in inputs)
					collectValue(input.value, values);
			case ConstVoid(output), ConstInt(output, _), ConstFloat(output, _), ConstString(output, _),
				StaticDataAddress(output, _), ConstBool(output, _),
				ConstNull(output), TypeValue(output, _), Catch(output), GlobalGet(output, _), TypeDescriptor(output, _),
				StaticClosure(output, _), NewObject(output, _),
				ValueInit(output):
				collectValue(output, values);
			case PointerOffset(output, pointer, byteOffset):
				collectValue(output, values);
				collectValue(pointer, values);
				collectValue(byteOffset, values);
			case MemoryLoad(output, pointer, _, _):
				collectValue(output, values);
				collectValue(pointer, values);
			case ToDyn(output, value), IntToFloat(output, value), IntToInt64(output, value), Int64ToInt(output, value),
				Int64ToFloat(output, value), FloatToInt(output, value), UnsignedToFloat(output, value),
				FloatToFloat(output, value),
				SafeCast(output, value), InstanceClosure(output, _, value), ToVirtual(output, value),
				Upcast(output, value), ClassId(output, value),
				ArraySize(output, value), IteratorNew(output, value), IteratorHasNext(output, value),
				IteratorNext(output, value), EnumIndex(output, value),
				EnumField(output, value, _, _):
				collectValue(output, values);
				collectValue(value, values);
			case Add(output, left, right), Sub(output, left, right), Mul(output, left, right), Div(output, left, right),
				Mod(output, left, right),
				BitAnd(output, left, right), BitXor(output, left, right), BitOr(output, left, right),
				ShiftLeft(output, left, right),
				ShiftRight(output, left, right), UnsignedShiftRight(output, left, right), Less(output, left, right),
				LessEqual(output, left, right),
				Equal(output, left, right), ArrayGet(output, left, right), UnsignedLess(output, left, right),
				UnsignedLessEqual(output, left, right), UnsignedDiv(output, left, right),
				UnsignedMod(output, left, right):
				collectValue(output, values);
				collectValue(left, values);
				collectValue(right, values);
			case Call(output, _, arguments), CNativeCall(output, _, arguments), Intrinsic(output, _, arguments),
				CallClosure(output, _, arguments),
				MethodCall(output, _, _, arguments, _), MakeEnum(output, _, _, arguments):
				collectValue(output, values);
				for (argument in arguments)
					collectValue(argument, values);
				switch instruction {
					case CallClosure(_, closure, _): collectValue(closure, values);
					case MethodCall(_, object, _, _, _): collectValue(object, values);
					default:
				}
			case GlobalSet(_, value):
				collectValue(value, values);
			case FieldGet(output, object, _):
				collectValue(output, values);
				collectValue(object, values);
			case FieldSet(object, _, value):
				collectValue(object, values);
				collectValue(value, values);
			case ArraySet(array, index, value):
				collectValue(array, values);
				collectValue(index, values);
				collectValue(value, values);
			case MemoryStore(pointer, value, _):
				collectValue(pointer, values);
				collectValue(value, values);
			case BeginTry(_, _, _), EndTry(_, _):
		}
	}

	static function collectTerminator(terminator:IrTerminator, values:Map<Int, IrValue>):Void {
		switch terminator {
			case Return(value), Throw(value), Rethrow(value), Branch(value, _, _), Switch(value, _, _):
				collectValue(value, values);
			case Jump(_), Unreachable:
		}
	}

	static function collectValue(value:IrValue, values:Map<Int, IrValue>):Void {
		var id:Int = value.id;
		var previous = values.get(id);
		if (previous != null) {
			if (previous != value
				&& (previous.name != value.name || !compiler.ir.model.IrTypeIdentity.same(previous.type, value.type)))
				throw new InternalError("Conflicting IR value identity");
		}
		values.set(id, value);
	}

	static function writeSlotPath(output:BytesOutput, path:Array<String>):Void {
		output.writeInt32(path.length);
		for (part in path)
			IrTypeCodec.writeString(output, part);
	}

	static function readSlotPath(input:BytesInput, limit:Int):Array<String> {
		var count = input.readInt32();
		if (count < 0 || count > Std.int((limit - input.position) / 4))
			throw new InternalError("Invalid value-array slot path");
		return [for (_ in 0...count) IrTypeCodec.readString(input, limit)];
	}

	static function writeSlotOperation(output:BytesOutput, operation:IrValueArraySlotOperation, erase:Bool):Void {
		switch operation {
			case Read(slot, path, carrier), Write(slot, path, carrier):
				output.writeByte(switch operation {
					case Read(_, _, _): 0;
					default: 1;
				});
				output.writeInt32(slot);
				writeSlotPath(output, path);
				output.writeByte(carrier ? 1 : 0);
			case Check(path, includeSelf):
				output.writeByte(2);
				writeSlotPath(output, path);
				output.writeByte(includeSelf ? 1 : 0);
			case OptionalWrite(path, type):
				output.writeByte(3);
				writeSlotPath(output, path);
				IrTypeCodec.writeType(output, type, 0, erase);
			case RequireScalar(type):
				output.writeByte(4);
				IrTypeCodec.writeType(output, type, 0, erase);
		}
	}

	static function readSlotBool(input:BytesInput):Bool {
		var value = input.readByte();
		if (value != 0 && value != 1)
			throw new InternalError("Invalid value-array slot flag");
		return value == 1;
	}

	static function readSlotOperation(input:BytesInput, limit:Int):IrValueArraySlotOperation {
		var tag = input.readByte();
		return switch tag {
			case 0, 1:
				var slot = input.readInt32();
				if (slot < 0)
					throw new InternalError("Invalid value-array slot");
				var path = readSlotPath(input, limit),
					carrier = readSlotBool(input);
				tag == 0 ? Read(slot, path, carrier) : Write(slot, path, carrier);
			case 2: Check(readSlotPath(input, limit), readSlotBool(input));
			case 3: OptionalWrite(readSlotPath(input, limit), IrTypeCodec.readType(input, limit, 0));
			case 4: RequireScalar(IrTypeCodec.readType(input, limit, 0));
			default: throw new InternalError("Invalid value-array slot operation");
		};
	}

	static function writeBytes(output:BytesOutput, bytes:Bytes):Void {
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	static function readBytes(input:BytesInput, totalLength:Int):Bytes
		return readSized(input, totalLength, input.readInt32());

	static function readSized(input:BytesInput, totalLength:Int, length:Int):Bytes {
		if (length < 0 || length > 0x10000000 || length > totalLength - input.position)
			throw new InternalError("Invalid IR function section length");
		return input.read(length);
	}
}
