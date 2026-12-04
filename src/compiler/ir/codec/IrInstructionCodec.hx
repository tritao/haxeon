package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.codec.IrValueTableCodec;
import compiler.ir.model.Ir.IrInstruction;
import compiler.ir.model.Ir.IrIntrinsic;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.IrSymbol;
import haxe.io.Bytes as HaxeBytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** Closed, versioned encoding for every persisted IR instruction operand. */
@:nullSafety(Strict)
class IrInstructionCodec {
	static inline final VERSION = 10;
	static final CONSTRUCTORS:Map<String, Bool> = [
		"Phi" => true,
		"ConstVoid" => true,
		"ConstInt" => true,
		"ConstFloat" => true,
		"ConstString" => true,
		"StaticDataAddress" => true,
		"PointerOffset" => true,
		"MemoryLoad" => true,
		"MemoryStore" => true,
		"ConstBool" => true,
		"ConstNull" => true,
		"TypeValue" => true,
		"ToDyn" => true,
		"IntToFloat" => true,
		"IntToInt64" => true,
		"Int64ToInt" => true,
		"Int64ToFloat" => true,
		"FloatToInt" => true,
		"FloatToFloat" => true,
		"SafeCast" => true,
		"BeginTry" => true,
		"EndTry" => true,
		"BeginCleanupTry" => true,
		"EndCleanupTry" => true,
		"Catch" => true,
		"GlobalGet" => true,
		"TypeDescriptor" => true,
		"GlobalSet" => true,
		"Add" => true,
		"Sub" => true,
		"Mul" => true,
		"Div" => true,
		"Mod" => true,
		"BitAnd" => true,
		"BitXor" => true,
		"BitOr" => true,
		"ShiftLeft" => true,
		"ShiftRight" => true,
		"UnsignedShiftRight" => true,
		"Less" => true,
		"LessEqual" => true,
		"Equal" => true,
		"UnsignedLess" => true,
		"UnsignedLessEqual" => true,
		"UnsignedDiv" => true,
		"UnsignedMod" => true,
		"UnsignedToFloat" => true,
		"Call" => true,
		"Intrinsic" => true,
		"CNativeCall" => true,
		"StaticClosure" => true,
		"InstanceClosure" => true,
		"CallClosure" => true,
		"ToVirtual" => true,
		"Upcast" => true,
		"ClassId" => true,
		"MethodCall" => true,
		"TerminalMethodCall" => true,
		"NewObject" => true,
		"ValueInit" => true,
		"FieldGet" => true,
		"FieldSet" => true,
		"ArrayGet" => true,
		"ArraySet" => true,
		"ArraySize" => true,
		"IteratorNew" => true,
		"IteratorHasNext" => true,
		"IteratorNext" => true,
		"MakeEnum" => true,
		"EnumIndex" => true,
		"EnumField" => true
	];

	/** `instruction`'s bytes; with `erase`, the names in it lose their lambda ordinals (see `IrTypeCodec.writeType`). */
	public static function encode(instruction:IrInstruction, erase:Bool = false):HaxeBytes {
		var output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("IRI");
		output.writeByte(VERSION);
		write(output, instruction, erase);
		return output.getBytes();
	}

	public static function decode(bytes:HaxeBytes, values:Map<Int, IrValue>):IrInstruction {
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		try {
			var magic = input.readString(3), version = input.readByte();
			if (magic != "IRI" || version < 1 || version > VERSION)
				throw new InternalError("Invalid IR instruction state");
			var result = read(input, bytes.length, values);
			if (input.position != bytes.length)
				throw new InternalError("Trailing IR instruction state data");
			return result;
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated IR instruction state");
		} catch (error:InternalError) {
			if (StringTools.startsWith(error.message, "Invalid IR") || error.message == "Unknown IR instruction")
				throw error;
			throw new InternalError("Invalid IR instruction operands");
		} catch (_:Dynamic) {
			throw new InternalError("Invalid IR instruction operands");
		}
	}

	public static function write(output:BytesOutput, instruction:IrInstruction, erase:Bool = false):Void {
		switch instruction {
			case Phi(value, inputs):
				begin(output, "Phi", 2);
				writeValue(output, value);
				writePhiInputs(output, inputs);
			case ConstVoid(value):
				begin(output, "ConstVoid", 1);
				writeValue(output, value);
			case ConstInt(value, constant):
				begin(output, "ConstInt", 2);
				writeValue(output, value);
				writeInt(output, constant);
			case ConstFloat(value, constant):
				begin(output, "ConstFloat", 2);
				writeValue(output, value);
				writeFloat(output, constant);
			case ConstString(value, constant):
				begin(output, "ConstString", 2);
				writeValue(output, value);
				writeText(output, constant);
			case StaticDataAddress(value, bytes):
				begin(output, "StaticDataAddress", 2);
				writeValue(output, value);
				writeBytes(output, bytes);
			case PointerOffset(value, pointer, byteOffset):
				begin(output, "PointerOffset", 3);
				writeValue(output, value);
				writeValue(output, pointer);
				writeValue(output, byteOffset);
			case MemoryLoad(value, pointer, size, signed):
				begin(output, "MemoryLoad", 4);
				writeValue(output, value);
				writeValue(output, pointer);
				writeInt(output, size);
				writeBool(output, signed);
			case MemoryStore(pointer, value, size):
				begin(output, "MemoryStore", 3);
				writeValue(output, pointer);
				writeValue(output, value);
				writeInt(output, size);
			case ConstBool(value, constant):
				begin(output, "ConstBool", 2);
				writeValue(output, value);
				writeBool(output, constant);
			case ConstNull(value):
				begin(output, "ConstNull", 1);
				writeValue(output, value);
			case TypeValue(value, type):
				begin(output, "TypeValue", 2);
				writeValue(output, value);
				writeType(output, type, erase);
			case ToDyn(outputValue, value):
				writeTwoValues(output, "ToDyn", outputValue, value);
			case IntToFloat(outputValue, value):
				writeTwoValues(output, "IntToFloat", outputValue, value);
			case IntToInt64(outputValue, value):
				writeTwoValues(output, "IntToInt64", outputValue, value);
			case Int64ToInt(outputValue, value):
				writeTwoValues(output, "Int64ToInt", outputValue, value);
			case Int64ToFloat(outputValue, value):
				writeTwoValues(output, "Int64ToFloat", outputValue, value);
			case FloatToInt(outputValue, value):
				writeTwoValues(output, "FloatToInt", outputValue, value);
			case FloatToFloat(outputValue, value):
				writeTwoValues(output, "FloatToFloat", outputValue, value);
			case SafeCast(outputValue, value):
				writeTwoValues(output, "SafeCast", outputValue, value);
			case BeginTry(catchBlock, afterBlock, preserveExceptionStack):
				begin(output, preserveExceptionStack == true ? "BeginCleanupTry" : "BeginTry", 2);
				writeInt(output, catchBlock);
				writeInt(output, afterBlock);
			case EndTry(catchBlock, preserveExceptionStack):
				begin(output, preserveExceptionStack == true ? "EndCleanupTry" : "EndTry", 1);
				writeInt(output, catchBlock);
			case Catch(value):
				begin(output, "Catch", 1);
				writeValue(output, value);
			case GlobalGet(value, name):
				begin(output, "GlobalGet", 2);
				writeValue(output, value);
				writeName(output, name, erase);
			case TypeDescriptor(value, declaration):
				begin(output, "TypeDescriptor", 2);
				writeValue(output, value);
				writeName(output, declaration, erase);
			case GlobalSet(name, value):
				begin(output, "GlobalSet", 2);
				writeName(output, name, erase);
				writeValue(output, value);
			case Add(value, left, right):
				writeThreeValues(output, "Add", value, left, right);
			case Sub(value, left, right):
				writeThreeValues(output, "Sub", value, left, right);
			case Mul(value, left, right):
				writeThreeValues(output, "Mul", value, left, right);
			case Div(value, left, right):
				writeThreeValues(output, "Div", value, left, right);
			case Mod(value, left, right):
				writeThreeValues(output, "Mod", value, left, right);
			case BitAnd(value, left, right):
				writeThreeValues(output, "BitAnd", value, left, right);
			case BitXor(value, left, right):
				writeThreeValues(output, "BitXor", value, left, right);
			case BitOr(value, left, right):
				writeThreeValues(output, "BitOr", value, left, right);
			case ShiftLeft(value, left, right):
				writeThreeValues(output, "ShiftLeft", value, left, right);
			case ShiftRight(value, left, right):
				writeThreeValues(output, "ShiftRight", value, left, right);
			case UnsignedShiftRight(value, left, right):
				writeThreeValues(output, "UnsignedShiftRight", value, left, right);
			case Less(value, left, right):
				writeThreeValues(output, "Less", value, left, right);
			case LessEqual(value, left, right):
				writeThreeValues(output, "LessEqual", value, left, right);
			case Equal(value, left, right):
				writeThreeValues(output, "Equal", value, left, right);
			case UnsignedLess(value, left, right):
				writeThreeValues(output, "UnsignedLess", value, left, right);
			case UnsignedLessEqual(value, left, right):
				writeThreeValues(output, "UnsignedLessEqual", value, left, right);
			case UnsignedDiv(value, left, right):
				writeThreeValues(output, "UnsignedDiv", value, left, right);
			case UnsignedMod(value, left, right):
				writeThreeValues(output, "UnsignedMod", value, left, right);
			case UnsignedToFloat(outputValue, value):
				writeTwoValues(output, "UnsignedToFloat", outputValue, value);
			case Call(value, name, arguments):
				begin(output, "Call", 3);
				writeValue(output, value);
				writeName(output, name.name, erase);
				writeValues(output, arguments);
			case Intrinsic(value, operation, arguments):
				begin(output, "Intrinsic", 4);
				writeValue(output, value);
				switch operation {
					case EnumDynamicBox(type):
						writeInt(output, 0);
						writeType(output, type, erase);
					case EnumDynamicView(type):
						writeInt(output, 1);
						writeType(output, type, erase);
					case EnumTagBox(type):
						writeInt(output, 2);
						writeType(output, type, erase);
					case EnumTagUnbox(type):
						writeInt(output, 3);
						writeType(output, type, erase);
					case InlineEnumBox(type):
						writeInt(output, 4);
						writeType(output, type, erase);
					case InlineEnumUnbox(type):
						writeInt(output, 5);
						writeType(output, type, erase);
				}
				writeValues(output, arguments);
			case CNativeCall(value, name, arguments):
				begin(output, "CNativeCall", 3);
				writeValue(output, value);
				writeName(output, name, erase);
				writeValues(output, arguments);
			case StaticClosure(value, name):
				begin(output, "StaticClosure", 2);
				writeValue(output, value);
				writeName(output, name.name, erase);
			case InstanceClosure(value, name, receiver):
				begin(output, "InstanceClosure", 3);
				writeValue(output, value);
				writeName(output, name.name, erase);
				writeValue(output, receiver);
			case CallClosure(value, closure, arguments):
				begin(output, "CallClosure", 3);
				writeValue(output, value);
				writeValue(output, closure);
				writeValues(output, arguments);
			case ToVirtual(outputValue, value):
				writeTwoValues(output, "ToVirtual", outputValue, value);
			case Upcast(outputValue, value):
				writeTwoValues(output, "Upcast", outputValue, value);
			case ClassId(outputValue, value):
				writeTwoValues(output, "ClassId", outputValue, value);
			case MethodCall(value, object, name, arguments, terminalReceiver):
				begin(output, terminalReceiver == true ? "TerminalMethodCall" : "MethodCall", 4);
				writeValue(output, value);
				writeValue(output, object);
				writeName(output, name, erase);
				writeValues(output, arguments);
			case NewObject(value, name):
				begin(output, "NewObject", 2);
				writeValue(output, value);
				writeName(output, name, erase);
			case ValueInit(value):
				begin(output, "ValueInit", 1);
				writeValue(output, value);
			case FieldGet(value, object, name):
				begin(output, "FieldGet", 3);
				writeValue(output, value);
				writeValue(output, object);
				writeName(output, name, erase);
			case FieldSet(object, name, value):
				begin(output, "FieldSet", 3);
				writeValue(output, object);
				writeName(output, name, erase);
				writeValue(output, value);
			case ArrayGet(value, array, index):
				writeThreeValues(output, "ArrayGet", value, array, index);
			case ArraySet(array, index, value):
				writeThreeValues(output, "ArraySet", array, index, value);
			case ArraySize(value, array):
				writeTwoValues(output, "ArraySize", value, array);
			case IteratorNew(value, array):
				writeTwoValues(output, "IteratorNew", value, array);
			case IteratorHasNext(value, iterator):
				writeTwoValues(output, "IteratorHasNext", value, iterator);
			case IteratorNext(value, iterator):
				writeTwoValues(output, "IteratorNext", value, iterator);
			case MakeEnum(value, name, constructor, arguments):
				begin(output, "MakeEnum", 4);
				writeValue(output, value);
				writeName(output, name, erase);
				writeInt(output, constructor);
				writeValues(output, arguments);
			case EnumIndex(outputValue, value):
				writeTwoValues(output, "EnumIndex", outputValue, value);
			case EnumField(outputValue, value, constructor, field):
				begin(output, "EnumField", 4);
				writeValue(output, outputValue);
				writeValue(output, value);
				writeInt(output, constructor);
				writeInt(output, field);
		}
	}

	public static function read(input:BytesInput, totalLength:Int, values:Map<Int, IrValue>):IrInstruction {
		var name = readString(input, totalLength);
		if (!CONSTRUCTORS.exists(name))
			throw new InternalError("Unknown IR instruction");
		var count = input.readInt32();
		function arity(expected:Int):Void
			if (count != expected)
				throw new InternalError("Invalid IR instruction operand count");
		return switch name {
			case "Phi":
				arity(2);
				Phi(readValue(input, values), readPhiInputs(input, values));
			case "ConstVoid":
				arity(1);
				ConstVoid(readValue(input, values));
			case "ConstInt":
				arity(2);
				ConstInt(readValue(input, values), readInt(input));
			case "ConstFloat":
				arity(2);
				ConstFloat(readValue(input, values), readFloat(input));
			case "ConstString":
				arity(2);
				ConstString(readValue(input, values), readText(input, totalLength));
			case "StaticDataAddress":
				arity(2);
				StaticDataAddress(readValue(input, values), readBytes(input, totalLength));
			case "PointerOffset":
				arity(3);
				PointerOffset(readValue(input, values), readValue(input, values), readValue(input, values));
			case "MemoryLoad":
				arity(4);
				MemoryLoad(readValue(input, values), readValue(input, values), readInt(input), readBool(input));
			case "MemoryStore":
				arity(3);
				MemoryStore(readValue(input, values), readValue(input, values), readInt(input));
			case "ConstBool":
				arity(2);
				ConstBool(readValue(input, values), readBool(input));
			case "ConstNull":
				arity(1);
				ConstNull(readValue(input, values));
			case "TypeValue":
				arity(2);
				TypeValue(readValue(input, values), readType(input, totalLength));
			case "ToDyn":
				arity(2);
				ToDyn(readValue(input, values), readValue(input, values));
			case "IntToFloat":
				arity(2);
				IntToFloat(readValue(input, values), readValue(input, values));
			case "IntToInt64":
				arity(2);
				IntToInt64(readValue(input, values), readValue(input, values));
			case "Int64ToInt":
				arity(2);
				Int64ToInt(readValue(input, values), readValue(input, values));
			case "Int64ToFloat":
				arity(2);
				Int64ToFloat(readValue(input, values), readValue(input, values));
			case "FloatToInt":
				arity(2);
				FloatToInt(readValue(input, values), readValue(input, values));
			case "FloatToFloat":
				arity(2);
				FloatToFloat(readValue(input, values), readValue(input, values));
			case "SafeCast":
				arity(2);
				SafeCast(readValue(input, values), readValue(input, values));
			case "BeginTry":
				arity(2);
				BeginTry(readInt(input), readInt(input), false);
			case "BeginCleanupTry":
				arity(2);
				BeginTry(readInt(input), readInt(input), true);
			case "EndTry":
				arity(1);
				EndTry(readInt(input), false);
			case "EndCleanupTry":
				arity(1);
				EndTry(readInt(input), true);
			case "Catch":
				arity(1);
				Catch(readValue(input, values));
			case "GlobalGet":
				arity(2);
				GlobalGet(readValue(input, values), readText(input, totalLength));
			case "TypeDescriptor":
				arity(2);
				TypeDescriptor(readValue(input, values), readText(input, totalLength));
			case "GlobalSet":
				arity(2);
				GlobalSet(readText(input, totalLength), readValue(input, values));
			case "Add":
				arity(3);
				Add(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Sub":
				arity(3);
				Sub(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Mul":
				arity(3);
				Mul(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Div":
				arity(3);
				Div(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Mod":
				arity(3);
				Mod(readValue(input, values), readValue(input, values), readValue(input, values));
			case "BitAnd":
				arity(3);
				BitAnd(readValue(input, values), readValue(input, values), readValue(input, values));
			case "BitXor":
				arity(3);
				BitXor(readValue(input, values), readValue(input, values), readValue(input, values));
			case "BitOr":
				arity(3);
				BitOr(readValue(input, values), readValue(input, values), readValue(input, values));
			case "ShiftLeft":
				arity(3);
				ShiftLeft(readValue(input, values), readValue(input, values), readValue(input, values));
			case "ShiftRight":
				arity(3);
				ShiftRight(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedShiftRight":
				arity(3);
				UnsignedShiftRight(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Less":
				arity(3);
				Less(readValue(input, values), readValue(input, values), readValue(input, values));
			case "LessEqual":
				arity(3);
				LessEqual(readValue(input, values), readValue(input, values), readValue(input, values));
			case "Equal":
				arity(3);
				Equal(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedLess":
				arity(3);
				UnsignedLess(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedLessEqual":
				arity(3);
				UnsignedLessEqual(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedDiv":
				arity(3);
				UnsignedDiv(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedMod":
				arity(3);
				UnsignedMod(readValue(input, values), readValue(input, values), readValue(input, values));
			case "UnsignedToFloat":
				arity(2);
				UnsignedToFloat(readValue(input, values), readValue(input, values));
			case "Call":
				arity(3);
				Call(readValue(input, values), IrSymbol.of(readText(input, totalLength)), readValues(input, values));
			case "Intrinsic":
				arity(4);
				var value = readValue(input, values),
					tag = readInt(input),
					type = readType(input, totalLength);
				var operation:IrIntrinsic = switch tag {
					case 0: EnumDynamicBox(type);
					case 1: EnumDynamicView(type);
					case 2: EnumTagBox(type);
					case 3: EnumTagUnbox(type);
					case 4: InlineEnumBox(type);
					case 5: InlineEnumUnbox(type);
					default: throw new InternalError("Invalid IR intrinsic");
				};
				Intrinsic(value, operation, readValues(input, values));
			case "CNativeCall":
				arity(3);
				CNativeCall(readValue(input, values), readText(input, totalLength), readValues(input, values));
			case "StaticClosure":
				arity(2);
				StaticClosure(readValue(input, values), IrSymbol.of(readText(input, totalLength)));
			case "InstanceClosure":
				arity(3);
				InstanceClosure(readValue(input, values), IrSymbol.of(readText(input, totalLength)),
					readValue(input, values));
			case "CallClosure":
				arity(3);
				CallClosure(readValue(input, values), readValue(input, values), readValues(input, values));
			case "ToVirtual":
				arity(2);
				ToVirtual(readValue(input, values), readValue(input, values));
			case "Upcast":
				arity(2);
				Upcast(readValue(input, values), readValue(input, values));
			case "ClassId":
				arity(2);
				ClassId(readValue(input, values), readValue(input, values));
			case "MethodCall":
				arity(4);
				MethodCall(readValue(input, values), readValue(input, values), readText(input, totalLength),
					readValues(input, values), false);
			case "TerminalMethodCall":
				arity(4);
				MethodCall(readValue(input, values), readValue(input, values), readText(input, totalLength),
					readValues(input, values), true);
			case "NewObject":
				arity(2);
				NewObject(readValue(input, values), readText(input, totalLength));
			case "ValueInit":
				arity(1);
				ValueInit(readValue(input, values));
			case "FieldGet":
				arity(3);
				FieldGet(readValue(input, values), readValue(input, values), readText(input, totalLength));
			case "FieldSet":
				arity(3);
				FieldSet(readValue(input, values), readText(input, totalLength), readValue(input, values));
			case "ArrayGet":
				arity(3);
				ArrayGet(readValue(input, values), readValue(input, values), readValue(input, values));
			case "ArraySet":
				arity(3);
				ArraySet(readValue(input, values), readValue(input, values), readValue(input, values));
			case "ArraySize":
				arity(2);
				ArraySize(readValue(input, values), readValue(input, values));
			case "IteratorNew":
				arity(2);
				IteratorNew(readValue(input, values), readValue(input, values));
			case "IteratorHasNext":
				arity(2);
				IteratorHasNext(readValue(input, values), readValue(input, values));
			case "IteratorNext":
				arity(2);
				IteratorNext(readValue(input, values), readValue(input, values));
			case "MakeEnum":
				arity(4);
				MakeEnum(readValue(input, values), readText(input, totalLength), readInt(input),
					readValues(input, values));
			case "EnumIndex":
				arity(2);
				EnumIndex(readValue(input, values), readValue(input, values));
			case "EnumField":
				arity(4);
				EnumField(readValue(input, values), readValue(input, values), readInt(input), readInt(input));
			default: throw new InternalError("Unknown IR instruction");
		};
	}

	static function expectTag(input:BytesInput, expected:Int):Void
		if (input.readByte() != expected)
			throw new InternalError("Invalid IR instruction operand tag");

	static function readValue(input:BytesInput, values:Map<Int, IrValue>):IrValue {
		expectTag(input, 0);
		return IrValueTableCodec.readReference(input, values);
	}

	static function readInt(input:BytesInput):Int {
		expectTag(input, 1);
		return input.readInt32();
	}

	static function readFloat(input:BytesInput):Float {
		expectTag(input, 2);
		return input.readDouble();
	}

	static function readBool(input:BytesInput):Bool {
		expectTag(input, 3);
		var value = input.readByte();
		if (value != 0 && value != 1)
			throw new InternalError("Invalid IR boolean operand");
		return value == 1;
	}

	static function readText(input:BytesInput, total:Int):String {
		expectTag(input, 4);
		return readString(input, total);
	}

	static function readBytes(input:BytesInput, total:Int):Array<Int> {
		expectTag(input, 8);
		var count = input.readInt32();
		if (count <= 0 || count > total || count > 0x100000)
			throw new InternalError("Invalid IR byte array");
		return [for (_ in 0...count) input.readByte()];
	}

	static function readValues(input:BytesInput, values:Map<Int, IrValue>):Array<IrValue> {
		expectTag(input, 5);
		var count = input.readInt32();
		if (count < 0 || count > 0x100000)
			throw new InternalError("Invalid IR operand array");
		return [for (_ in 0...count) readValue(input, values)];
	}

	static function readType(input:BytesInput, total:Int):IrType {
		expectTag(input, 6);
		return IrTypeCodec.readType(input, total, 0);
	}

	static function readPhiInputs(input:BytesInput, values:Map<Int, IrValue>):Array<compiler.ir.model.Ir.IrPhiInput> {
		expectTag(input, 5);
		var count = input.readInt32();
		if (count < 0 || count > 0x100000)
			throw new InternalError("Invalid IR operand array");
		var result = [];
		for (_ in 0...count) {
			expectTag(input, 7);
			var block = input.readInt32();
			if (block < 0)
				throw new InternalError("Invalid IR block reference");
			result.push({block: block, value: IrValueTableCodec.readReference(input, values)});
		}
		return result;
	}

	static function begin(output:BytesOutput, name:String, count:Int):Void {
		writeString(output, name);
		output.writeInt32(count);
	}

	static function writeValue(output:BytesOutput, value:IrValue):Void {
		output.writeByte(0);
		IrValueTableCodec.writeReference(output, value);
	}

	static function writeInt(output:BytesOutput, value:Int):Void {
		output.writeByte(1);
		output.writeInt32(value);
	}

	static function writeFloat(output:BytesOutput, value:Float):Void {
		output.writeByte(2);
		output.writeDouble(value);
	}

	static function writeBool(output:BytesOutput, value:Bool):Void {
		output.writeByte(3);
		output.writeByte(value ? 1 : 0);
	}

	/** A function, object, global, field or enum name: written like text, its lambda ordinals left out in a fingerprint. */
	static function writeName(output:BytesOutput, value:String, erase:Bool):Void
		writeText(output, erase ? IrTypeCodec.withoutOrdinals(value) : value);

	static function writeText(output:BytesOutput, value:String):Void {
		output.writeByte(4);
		writeString(output, value);
	}

	static function writeBytes(output:BytesOutput, values:Array<Int>):Void {
		if (values.length == 0 || values.length > 0x100000)
			throw new InternalError("Invalid IR byte array");
		output.writeByte(8);
		output.writeInt32(values.length);
		for (value in values) {
			if (value < 0 || value > 255)
				throw new InternalError("Invalid IR byte value");
			output.writeByte(value);
		}
	}

	static function writeType(output:BytesOutput, value:IrType, erase:Bool):Void {
		output.writeByte(6);
		IrTypeCodec.writeType(output, value, 0, erase);
	}

	static function writeValues(output:BytesOutput, values:Array<IrValue>):Void {
		if (values.length > 0x100000)
			throw new InternalError("Invalid IR operand array");
		output.writeByte(5);
		output.writeInt32(values.length);
		for (value in values)
			writeValue(output, value);
	}

	static function writePhiInputs(output:BytesOutput, inputs:Array<compiler.ir.model.Ir.IrPhiInput>):Void {
		if (inputs.length > 0x100000)
			throw new InternalError("Invalid IR operand array");
		output.writeByte(5);
		output.writeInt32(inputs.length);
		for (input in inputs) {
			output.writeByte(7);
			output.writeInt32(input.block);
			IrValueTableCodec.writeReference(output, input.value);
		}
	}

	static function writeTwoValues(output:BytesOutput, name:String, first:IrValue, second:IrValue):Void {
		begin(output, name, 2);
		writeValue(output, first);
		writeValue(output, second);
	}

	static function writeThreeValues(output:BytesOutput, name:String, first:IrValue, second:IrValue,
			third:IrValue):Void {
		begin(output, name, 3);
		writeValue(output, first);
		writeValue(output, second);
		writeValue(output, third);
	}

	static function readOperand(input:BytesInput, totalLength:Int, values:Map<Int, IrValue>):Dynamic
		return switch input.readByte() {
			case 0: IrValueTableCodec.readReference(input, values);
			case 1: input.readInt32();
			case 2: input.readDouble();
			case 3:
				var value = input.readByte();
				if (value != 0 && value != 1)
					throw new InternalError("Invalid IR boolean operand");
				value == 1;
			case 4: readString(input, totalLength);
			case 5:
				var count = input.readInt32();
				if (count < 0 || count > 0x100000)
					throw new InternalError("Invalid IR operand array");
				[for (_ in 0...count) readOperand(input, totalLength, values)];
			case 6: IrTypeCodec.readType(input, totalLength, 0);
			case 7: {block: input.readInt32(), value: IrValueTableCodec.readReference(input, values)};
			default: throw new InternalError("Invalid IR instruction operand tag");
		};

	static function writeString(output:BytesOutput, value:String):Void {
		var bytes = HaxeBytes.ofString(value);
		if (bytes.length > 0x100000)
			throw new InternalError("Invalid IR instruction string");
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	static function readString(input:BytesInput, totalLength:Int):String {
		var length = input.readInt32();
		if (length < 0 || length > 0x100000 || length > totalLength - input.position)
			throw new InternalError("Invalid IR instruction string");
		return input.readString(length);
	}
}
