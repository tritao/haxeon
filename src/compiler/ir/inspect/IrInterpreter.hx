package compiler.ir.inspect;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrBody;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrText;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.runtime.RuntimeType;
import runtime.DynamicAccess;
import runtime.EnumOf;
import runtime.ValueText;

/** Reference executor for the semantic SSA IR, independent of any target ABI. */
class IrInterpreter {
	final program:IrProgram;
	final functions:compiler.ir.pipeline.IrFunctionIndex;
	final enumKindQueries:Map<String, Bool> = [];

	/** The runtime symbol of each native declared under another name (a stdlib extern), which it executes as. */
	final runtimeSymbols:Map<String, String> = [];
	final globals:Map<String, Dynamic> = [];
	var steps:Int = 0;
	var maxSteps:Int;
	var identityHashState:Int = 0x6d2b79f5;
	final identityHashes:runtime.ObjectMap<InterpObject, Int> = new runtime.ObjectMap();

	public function new(program:IrProgram, maxSteps:Int = 1000000) {
		this.program = program;
		for (native in program.natives)
			if (native.library == "haxeon_runtime") {
				if (native.symbol == "__reflect_is_enum")
					enumKindQueries.set(native.name, true);
				else if (native.symbol != native.name)
					runtimeSymbols.set(native.name, native.symbol);
			}
		this.maxSteps = maxSteps;
		functions = new compiler.ir.pipeline.IrFunctionIndex("interpreter", program.functions);
		for (field in program.staticFields)
			globals.set(field.name, defaultValue(IrTypeTools.valueType(field.type)));
	}

	public function run(?functionName:String, ?arguments:Array<Dynamic>):Dynamic {
		var name = functionName == null ? program.entryPoint : functionName;
		var fn = functions.get(name);
		if (fn == null)
			throw new Exception('IR interpreter cannot find function "$name"');
		steps = 0;
		return execute(fn, arguments == null ? [] : arguments);
	}

	function execute(fn:IrFunction, arguments:Array<Dynamic>):Dynamic {
		if (arguments.length != fn.arguments.length)
			throw new Exception('IR interpreter call to ${fn.name} expected ${fn.arguments.length} arguments, got ${arguments.length}');
		var body = fn.encodedBody(), blocks:Map<Int, Int> = [], values:Map<Int, Dynamic> = [];
		for (block in 0...body.blockCount())
			blocks.set(body.blockId(block), block);
		for (index in 0...body.argumentCount())
			values.set(body.argument(index), arguments[index]);
		var current = body.blockId(0),
			predecessor:Null<Int> = null,
			activeCatches:Array<Int> = [],
			thrown:Dynamic = null;
		while (true) {
			if (++steps > maxSteps)
				throw new Exception('IR interpreter exceeded the ${maxSteps} step limit in ${fn.name}');
			var block = blocks.get(current);
			if (block == null)
				throw new Exception('IR interpreter reached unknown block $current in ${fn.name}');
			try {
				var terminator = body.terminatorRow(block), row = body.firstRow(block);
				while (row >= 0 && row != terminator) {
					var output = body.output(row);
					switch body.opcode(row) {
						case IrOpcode.Phi:
							if (predecessor == null)
								throw new Exception('IR interpreter reached phi $output without a predecessor');
							var found = false;
							for (input in 0...body.operandCount(row))
								if (body.auxInt(row, input) == predecessor) {
									values.set(output, value(values, body.operand(row, input)));
									found = true;
									break;
								}
							if (!found)
								throw new Exception('IR interpreter has no phi input from block $predecessor');
						case IrOpcode.BeginTry:
							activeCatches.push(body.auxInt(row, 0));
						case IrOpcode.EndTry:
							if (activeCatches.length > 0)
								activeCatches.pop();
						case IrOpcode.Catch:
							values.set(output, thrown);
							thrown = null;
						default:
							var result = executeRow(body, row, values);
							if (output.exists())
								values.set(output, result);
					}
					row = body.nextRow(row);
				}
				if (terminator < 0)
					throw new Exception('IR interpreter reached unterminated block $current');
				switch body.opcode(terminator) {
					case IrOpcode.Unreachable:
						// A trap, not a Haxe exception: nothing in the interpreted program may catch it.
						throw new IrInterpreterTrap("reached an Unreachable terminator in block " + current);
					case IrOpcode.Return:
						return value(values, body.operand(terminator, 0));
					case IrOpcode.Throw, IrOpcode.Rethrow:
						throw new InterpThrown(value(values, body.operand(terminator, 0)));
					case IrOpcode.Jump:
						predecessor = current;
						current = body.aux(terminator);
					case IrOpcode.Branch:
						predecessor = current;
						current = value(values, body.operand(terminator, 0)) ? body.auxInt(terminator,
							0) : body.auxInt(terminator, 1);
					default:
						predecessor = current;
						var index:Int = value(values, body.operand(terminator, 0)), count = body.auxInt(terminator, 1);
						current = (index >= 0
							&& index < count) ? body.auxInt(terminator, 2 + index) : body.auxInt(terminator, 0);
				}
			} catch (failure:Exception) {
				// A trap is no exception of the interpreted program: its own try blocks do not see it.
				if (activeCatches.length == 0 || (failure is IrInterpreterTrap))
					throw failure;
				thrown = if (failure is InterpThrown) cast(failure,
					InterpThrown).payload else if (failure is ValueException)
					cast(failure, ValueException).value else failure.message;
				predecessor = current;
				var nextCatch = activeCatches.pop();
				if (nextCatch == null)
					throw failure;
				current = nextCatch;
			}
		}
	}

	function executeRow(body:IrBody, row:Int, values:Map<Int, Dynamic>):Dynamic {
		var opcode = body.opcode(row),
			output = body.output(row),
			outType = output.exists() ? body.valueType(output) : Void;
		inline function input(index:Int):Dynamic
			return value(values, body.operand(row, index));
		inline function inputType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		inline function inputs(from:Int):Array<Dynamic>
			return [for (index in from...body.operandCount(row)) input(index)];
		return switch opcode {
			case IrOpcode.ConstVoid: null;
			case IrOpcode.ConstInt: outType == I64 ? std.Int64.ofInt(body.aux(row)) : (body.aux(row):Dynamic);
			case IrOpcode.ConstInt64: std.Int64.make(body.auxInt(row, 0), body.auxInt(row, 1));
			case IrOpcode.ConstFloat: body.float(row);
			case IrOpcode.ConstString: body.string(row);
			case IrOpcode.StaticDataAddress:
				throw new Exception("IR interpreter cannot execute target static data addresses");
			case IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet, IrOpcode.MemoryStore:
				throw new Exception("IR interpreter cannot execute unmanaged native memory operations");
			case IrOpcode.ConstBool: body.aux(row) != 0;
			case IrOpcode.ConstNull: switch outType {
					case EnumTag(_): 0;
					default: null;
				};
			case IrOpcode.TypeValue: new InterpTypeRef(body.typeOperand(row));
			// A Float32 boxes at its width, as a sized integer does through its box function.
			case IrOpcode.ToDyn: inputType(0) == F32 ? new InterpSizedBox(F32, input(0)) : input(0);
			case IrOpcode.IntToInt64: std.Int64.ofInt(input(0));
			case IrOpcode.Int64ToInt: std.Int64.toInt(input(0));
			case IrOpcode.Int64ToFloat:
				// The high word times 2^32 is exact, so adding the unsigned low word rounds once, as the targets' conversion does.
				var wide:Int64 = input(0);
				wide.high * 4294967296.0 + (wide.low < 0 ? wide.low + 4294967296.0 : wide.low);
			case IrOpcode.SafeCast:
				var actual:Dynamic = input(0);
				switch outType {
					case _ if (actual is InterpSizedBox):
						actual = cast(actual, InterpSizedBox).unboxAs(outType);
					case Function(_, _) if (actual != null):
						actual = closureView(actual, outType);
					case Array(element) if (actual != null):
						checkArrayCast(actual, element);
					case Obj(targetSym) if (actual != null
						&& !objectIsOfType(actual, targetSym.name())): var target = targetSym.name();
						throw new Exception('Cannot cast to "$target"');
					case TypeRef if (actual != null && !(actual is InterpTypeRef)):
						throw new Exception("Cannot cast to a type handle");
					case I32 if (inputType(0) == Dyn && actual != null):
						if (!numericValue(actual))
							throw new Exception("Cannot cast to Int");
						actual = Math.trunc(actual);
					default:
				}
				actual;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr if (outType == I64):
				var a:Int64 = cast input(0), b:Int64 = cast input(1);
				switch opcode {
					case IrOpcode.Add: a + b;
					case IrOpcode.Sub: a - b;
					case IrOpcode.Mul: a * b;
					case IrOpcode.Div: a / b;
					case IrOpcode.Mod: a % b;
					case IrOpcode.BitAnd: a & b;
					case IrOpcode.BitXor: a ^ b;
					default: a | b;
				}
			case IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight if (outType == I64):
				var a:Int64 = cast input(0), shift:Int = input(1);
				switch opcode {
					case IrOpcode.ShiftLeft: a << shift;
					case IrOpcode.ShiftRight: a >> shift;
					default: a >>> shift;
				}
			case IrOpcode.Less if (inputType(0) == I64): std.Int64.compare(cast input(0), cast input(1)) < 0;
			case IrOpcode.LessEqual if (inputType(0) == I64): std.Int64.compare(cast input(0), cast input(1)) <= 0;
			case IrOpcode.Equal if (inputType(0) == I64 && inputType(1) == I64):
				std.Int64.compare(cast input(0), cast input(1)) == 0;
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				var order = std.Int64.ucompare(unsignedWide(input(0), inputType(0)),
					unsignedWide(input(1), inputType(1)));
				opcode == IrOpcode.UnsignedLess ? order < 0 : order <= 0;
			case IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				var division = unsignedDivision(unsignedWide(input(0), inputType(0)),
					unsignedWide(input(1), inputType(1))),
					result = opcode == IrOpcode.UnsignedDiv ? division.quotient : division.remainder;
				outType == I32 ? std.Int64.toInt(result) : result;
			case IrOpcode.UnsignedToFloat:
				var wide = unsignedWide(input(0), inputType(0));
				(wide.high < 0 ? wide.high + 4294967296.0 : wide.high) * 4294967296.0
					+ (wide.low < 0 ? wide.low + 4294967296.0 : wide.low);
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul if (outType == I32):
				var a:Int = input(0), b:Int = input(1);
				switch opcode {
					case IrOpcode.Add: a + b;
					case IrOpcode.Sub: a - b;
					default: a * b;
				}
			case IrOpcode.Add: input(0) + input(1);
			case IrOpcode.Sub: input(0) - input(1);
			case IrOpcode.Mul: input(0) * input(1);
			case IrOpcode.Div: input(0) / input(1);
			case IrOpcode.Mod: Math.trunc(input(0)) % Math.trunc(input(1));
			case IrOpcode.BitAnd: Math.trunc(input(0)) & Math.trunc(input(1));
			case IrOpcode.BitXor: Math.trunc(input(0)) ^ Math.trunc(input(1));
			case IrOpcode.BitOr: Math.trunc(input(0)) | Math.trunc(input(1));
			case IrOpcode.ShiftLeft: Math.trunc(input(0)) << Math.trunc(input(1));
			case IrOpcode.ShiftRight: Math.trunc(input(0)) >> Math.trunc(input(1));
			case IrOpcode.UnsignedShiftRight: Math.trunc(input(0)) >>> Math.trunc(input(1));
			case IrOpcode.Less: input(0) < input(1);
			case IrOpcode.LessEqual: input(0) <= input(1);
			case IrOpcode.Equal:
				switch [inputType(0), inputType(1)] {
					case [F32 | F64, F32 | F64]:
						var leftFloat:Float = input(0), rightFloat:Float = input(1);
						leftFloat == rightFloat;
					default: input(0) == input(1);
				}
			case IrOpcode.IntToFloat: input(0);
			case IrOpcode.FloatToInt: Math.trunc(input(0));
			case IrOpcode.FloatToFloat:
				var floatValue:Float = input(0);
				outType == F32 ? runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(floatValue)) : floatValue;
			case IrOpcode.Select:
				(input(0):Bool) ? input(1) : input(2);
			case IrOpcode.FloatUnary:
				var floatValue:Float = input(0);
				var op:IrOpcode.IrFloatUnaryOp = body.aux(row);
				var res:Float = switch op {
					case Sqrt: Math.sqrt(floatValue);
					case Abs: Math.abs(floatValue);
					case Floor: Math.ffloor(floatValue);
					case Ceil: Math.fceil(floatValue);
					case Trunc:
						if (Math.isNaN(floatValue) || !Math.isFinite(floatValue) || floatValue == 0.0)
							floatValue
								else if (floatValue > 0.0) Math.ffloor(floatValue) else Math.fceil(floatValue);
					case Nearest:
						if (Math.isNaN(floatValue) || !Math.isFinite(floatValue) || floatValue == 0.0)
							floatValue
								else {
								var lower = Math.ffloor(floatValue);
								var diff = floatValue - lower;
								if (diff < 0.5) lower
								else if (diff > 0.5) lower + 1.0
								else (lower % 2.0 == 0.0) ? lower : lower + 1.0;
							}
					default: throw new compiler.core.InternalError('Unsupported FloatUnary op ${body.aux(row)}');
				};
				outType == F32 ? runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(res)) : res;
			case IrOpcode.GlobalGet: globals.get(body.symbol(row).name);
			case IrOpcode.TypeDescriptor: globals.get(compiler.ir.passes.objects.IrTypeDescriptors
				.global(body.symbol(row).name));
			case IrOpcode.GlobalSet:
				globals.set(body.symbol(row).name, input(0));
				null;
			case IrOpcode.NewObject: newObject(body.symbol(row).name);
			case IrOpcode.NewArray:
				var length = Math.trunc(input(0));
				if (length < 0)
					throw new Exception("Negative array length");
				var element = switch outType {
					case Array(e): e;
					default: Dyn;
				};
				var fill = defaultValue(element);
				new InterpArray([for (_ in 0...length) fill], length + 8, element);
			case IrOpcode.ValueInit: newObject(compiler.ir.IrTypeTools.valueObjectName(outType));
			// The interpreter's objects are read by name, so a structure's field is one of whatever object it holds.
			case IrOpcode.FieldGet: objectField(input(0), body.symbol(row).name);
			case IrOpcode.StructureGet: objectField(input(0), IrStructureAccess.fieldName(body, row));
			case IrOpcode.FieldSet:
				setObjectField(input(0), body.symbol(row).name, input(1));
				null;
			case IrOpcode.StructureSet:
				setObjectField(input(0), IrStructureAccess.fieldName(body, row), input(1));
				null;
			case IrOpcode.ArrayGet: arrayGet(input(0), Math.trunc(input(1)));
			case IrOpcode.ArraySet:
				var element = switch inputType(0) {
					case Array(element): element;
					default: Dyn;
				};
				arraySet(input(0), Math.trunc(input(1)), stored(element, input(2)), defaultValue(element));
				null;
			case IrOpcode.ArraySize: interpArray(input(0)).values.length;
			case IrOpcode.IteratorNew: new InterpIterator(interpArray(input(0)));
			case IrOpcode.IteratorHasNext:
				var cursor = interpIterator(input(0));
				cursor.position < cursor.values.values.length;
			case IrOpcode.IteratorNext:
				var cursor = interpIterator(input(0));
				if (cursor.position >= cursor.values.values.length)
					throw new Exception("Iterator has no next value");
				cursor.values.values[cursor.position++];
			case IrOpcode.Call:
				executeCall(body, row, body.symbol(row).name, outType, values);
			case IrOpcode.CNativeCall:
				throw new Exception('IR interpreter cannot execute ordinary C native "${body.symbol(row).name}" without a host binding');
			case IrOpcode.StaticClosure:
				var name = body.symbol(row).name;
				new InterpClosure(functions.get(name), null, outType, null, functions.exists(name) ? null : name);
			case IrOpcode.InstanceClosure: new InterpClosure(functions.findSymbol(body.symbol(row)), input(0), outType);
			case IrOpcode.CallClosure:
				var callable:InterpClosure = cast input(0);
				invokeClosure(callable, inputs(1));
			case IrOpcode.MethodCall:
				var receiver = input(0),
					functionName = methodFunction(interpObject(receiver).type, body.symbol(row).name),
					target = functions.get(functionName),
					args:Array<Dynamic> = [receiver];
				if (target == null)
					throw new Exception('IR interpreter has no method "$functionName"');
				for (index in 1...body.operandCount(row)) {
					var item = input(index);
					// The interpreter has no non-null native pointer values; a Dynamic value cannot
					// satisfy a pointer parameter merely because its host representation is an Int.
					if (item != null && EnumOf.enumEq(inputType(index), Dyn)
						&& EnumOf.enumEq(target.arguments[index].type, RawPtr))
						throw new Exception("Invalid cast to runtime.RawBytes");
					args.push(item);
				}
				execute(target, args);
			case IrOpcode.ToVirtual, IrOpcode.Upcast, IrOpcode.ExactCast: input(0);
			case IrOpcode.ClassId: classIdOf(input(0));
			case IrOpcode.ExactTypeTest:
				var reference:InterpTypeRef = cast input(1),
					value:Dynamic = input(0);
				switch reference.type {
					case Obj(targetSym): var target = targetSym.name();
						(value is InterpObject) && cast(value, InterpObject).type == target;
					default: false;
				};
			case IrOpcode.NullCheck:
				switch inputType(0) {
					case EnumTag(_):
						var tag:Int = input(0);
						if (tag == 0)
							throw new Exception("Null access");
					default:
						if (input(0) == null)
							throw new Exception("Null access");
				}
				null;
			case IrOpcode.MakeEnum:
				switch outType {
					case EnumTag(_): body.auxInt(row, 1) + 1;
					default: new InterpEnum(body.symbol(row).name, body.auxInt(row, 1), inputs(0));
				};
			case IrOpcode.EnumIndex:
				switch inputType(0) {
					case EnumTag(_):
						var tag:Int = input(0);
						if (tag == 0)
							throw new Exception("Null access");
						tag - 1;
					default: cast(input(0), InterpEnum).constructor;
				};
			case IrOpcode.EnumField: cast(input(0), InterpEnum).fields[body.auxInt(row, 1)];
			default: throw new Exception('IR interpreter does not yet execute ${opcode.name()}');
		};
	}

	/** A call row of `name`: the operations the passes name as calls, a function of the program, or a native. */
	function executeCall(body:IrBody, row:Int, name:String, outType:IrType, values:Map<Int, Dynamic>):Dynamic {
		var count = body.operandCount(row);
		inline function input(index:Int):Dynamic
			return value(values, body.operand(row, index));
		inline function inputType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		var intrinsic = body.symbol(row).intrinsic();
		switch intrinsic {
			case IrIntrinsic.ResultArea:
				return new Map<Int, Dynamic>();
			case IrIntrinsic.AreaStore:
				var area:Map<Int, Dynamic> = cast input(0);
				area.set(input(1), input(2));
				return null;
			case IrIntrinsic.AreaLoad:
				var area:Map<Int, Dynamic> = cast input(0);
				return area.get(input(1));
			case IrIntrinsic.ReferenceIdentity:
				return input(0) == input(1);
			case IrIntrinsic.ScalarWordPack, IrIntrinsic.ScalarWordUnpack
				if (count == 1 && IrScalarWordBits.valid(intrinsic, inputType(0), outType)):
				return switch [inputType(0), outType] {
					case [EnumTag(_), I32] | [I32, EnumTag(_)]: input(0);
					default: throw new Exception("IR interpreter cannot execute native scalar word transport");
				};
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack:
				return input(0);
			default:
		}
		if (name == IrArrayFactory.NAME) {
			var element = switch outType {
				case Array(element): element;
				default: throw new Exception("Invalid array factory result");
			}, length = Math.trunc(input(0));
			return new InterpArray([for (_ in 0...length) defaultValue(element)], length + 8, element);
		}
		var args = [for (index in 0...count) input(index)];
		var fn = functions.get(name);
		if (fn != null)
			return execute(fn, args);
		var result = executeNative(name, args);
		if (name.startsWith("__array_alloc_") && name != "__array_alloc_typed_ref"
			&& (result is InterpArray))
			switch outType {
				case Array(element):
					var array:InterpArray = cast result;
					array.elementType = element;
					for (index in 0...array.values.length)
						array.values[index] = defaultValue(element);
				default:
			}
		if (count > 0
			&& (name.startsWith("__array_copy_")
			|| name.startsWith("__array_slice_")
			|| name.startsWith("__array_concat_")))
			switch inputType(0) {
				case Array(element): copyArrayRangeValues(interpArray(result), element);
				default:
			}
		return result;
	}

	/** The runtime's walk record operations (`RuntimeType.WALK_PREFIX`), on `InterpMapWalk`. */
	function executeWalk(operation:String, arguments:Array<Dynamic>):Dynamic {
		if (operation == "new")
			return new InterpMapWalk();
		var walk:InterpMapWalk = cast arguments[0];
		return switch operation {
			case "moved": walk.moved(arguments[1]);
			case "drop":
				walk.drop(arguments[1], arguments[2]);
				null;
			case "cleared": walk.cleared();
			case "translate": walk.translate(arguments[1]);
			case "successor": walk.next;
			default: throw new Exception('Unsupported walk record operation "$operation"');
		};
	}

	function executeNative(declared:String, arguments:Array<Dynamic>):Dynamic {
		var name = runtimeSymbols.get(declared) ?? declared;
		// A closure's receiver query is declared once per closure signature, all under the one symbol it shares.
		if (name == compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY) {
			var value = arguments[0], probe = arguments[1];
			if (!(value is InterpClosure) || !(probe is InterpClosure))
				return null;
			var closure:InterpClosure = cast value,
				expected:InterpClosure = cast probe;
			return (closure.target == expected.target
				&& closure.nativeName == expected.nativeName) ? closure.receiver : null;
		}
		var typed = IrArrayNatives.parse(name);
		if (typed != null)
			return typedArrayNative(typed.operation, typed.element, arguments);
		var walkOperation = RuntimeType.walkOperation(name);
		if (walkOperation != null)
			return executeWalk(walkOperation, arguments);

		if (enumKindQueries.exists(name))
			return (arguments[0] is InterpEnum);
		return switch name {
			case "__exit": null;
			case "__dynamic_object_type_id":
				(arguments[0] is InterpObject)
					? IrTypeIdentity.id(Obj(SymbolTable.intern(cast(arguments[0], InterpObject).type))) : 0;
			// The class id of an object of a numbered class, -1 for any other value.
			case compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID:
				(arguments[0] is InterpObject)
					? program.classIds.ids.get(cast(arguments[0], InterpObject).type) ?? -1 : -1;
			case "__std_is_exact_type":
				var reference:InterpTypeRef = cast arguments[1],
					input:Dynamic = arguments[0];
				switch reference.type {
					case Obj(targetSym): var target = targetSym.name();
						(input is InterpObject) && cast(input, InterpObject).type == target;
					case Enum(targetSym): var target = targetSym.name();
						(input is InterpEnum) && cast(input, InterpEnum).type == target;
					// A boxed number is exactly its own type.
					case I8 | U8 | I16 | U16 | I32 | U32 | I64 | U64 | F32 | F64:
						var type = numberType(input);
						type != null && IrTypeIdentity.same(type, reference.type);
					case Bool: input is Bool;
					default: false;
				};
			case "__std_is_of_type":
				var reference:InterpTypeRef = cast arguments[1],
					input = arguments[0];
				switch reference.type {
					case Obj(targetSym): var target = targetSym.name();
						objectIsOfType(input, target);
					case Enum(targetSym): var target = targetSym.name();
						(input is InterpEnum) && cast(input, InterpEnum).type == target;
					case Virtual(targetSym): var target = targetSym.name();
						objectImplements(input, target);
					// A boxed number is each type its own widens to (ADR 0024 decision 5): an Int a Float and an Int64.
					case I8 | U8 | I16 | U16 | I32 | U32 | I64 | U64 | F32 | F64:
						var type = numberType(input);
						type != null
							&& (IrTypeIdentity.same(type, reference.type) || IrTypeTools.widens(type, reference.type));
					case Bool: input is Bool;
					case TypeRef: (input is InterpTypeRef);
					case Bytes: (input is String);
					case ManagedBytes: isBytes(input);
					case Array(_): (input is InterpArray);
					case Iterator(element): (input is InterpIterator)
						&& IrVerifier.sameType(cast(input, InterpIterator).values.elementType, element);
					default: false;
				};
			case "__closure_is_of_type": (arguments[0] is InterpClosure)
				&& IrVerifier.sameType(cast(arguments[0], InterpClosure).type, cast(arguments[1], InterpTypeRef).type);
			case "__array_alloc_typed_ref":
				new InterpArray([for (_ in 0...Math.trunc(arguments[0])) null], Math.trunc(arguments[0]) + 8,
					cast(arguments[1], InterpTypeRef).type);
			case "__runtime_fail":
				throw new Exception('${arguments[1]}');
			case "__array_check_cast":
				checkArrayCast(arguments[0], cast(arguments[1], InterpTypeRef).type);
			case "__array_join_bytes":
				interpArray(arguments[0]).values.join('${arguments[1]}');
			case "__array_copy_any", "__array_slice_any", "__array_concat_any":
				var operation = name.removePrefix("__array_");
				typedArrayNative(operation.slice(operation.startIndex(), operation.findLast("_")), Dyn, arguments);
			case "__array_get_any":
				interpArray(arguments[0]).values[Math.trunc(arguments[1])];
			case "__array_set_any":
				interpArray(arguments[0]).values[Math.trunc(arguments[1])] = arguments[2];
			case "__string_concat": [for (part in arguments) '$part'].join("");
			case "__string_concat3": '${arguments[0]}' + '${arguments[1]}' + '${arguments[2]}';
			case "__string_equal": arguments[0] == null || arguments[1] == null ? arguments[0]
				== arguments[1] : '${arguments[0]}' == '${arguments[1]}';
			case "__string_hash": stringHash(arguments[0]);
			case "__string_utf8_length": '${arguments[0]}'.byteLength();
			case "__string_byte_at": utf8ByteAt('${arguments[0]}', Math.trunc(arguments[1]));
			case "__string_is_ascii": isAsciiText('${arguments[0]}');
			case "__string_byte_find": '${arguments[0]}'.utf8Bytes()
				.indexOf('${arguments[1]}', Math.trunc(arguments[2]));
			case "__string_byte_find_last": utf8FindLast('${arguments[0]}', '${arguments[1]}',
				Math.trunc(arguments[2]));
			case "__string_byte_matches_at": utf8MatchesAt('${arguments[0]}', '${arguments[1]}',
				Math.trunc(arguments[2]), Math.trunc(arguments[3]));
			case "__string_byte_slice": std.bytes.Bytes.ofString('${arguments[0]}')
				.getString(Math.trunc(arguments[1]), Math.trunc(arguments[2]) - Math.trunc(arguments[1]));
			case "__string_compare_full": compareUtf8('${arguments[0]}', '${arguments[1]}');
			case "__string_to_lower_case": '${arguments[0]}'.toLowerCase();
			case "__string_to_upper_case": '${arguments[0]}'.toUpperCase();
			case "__f32_to_i32_bits", "__float_to_f32_bits": runtime.FloatBits.toInt32(arguments[0]);
			case "__i32_to_f32_bits", "__f32_bits_to_float": runtime.FloatBits.fromInt32(arguments[0]);
			case "__f64_to_i64_bits": runtime.FloatBits.toInt64(arguments[0]);
			case "__i64_to_f64_bits":
				var bits:Int64 = cast arguments[0];
				runtime.FloatBits.fromInt64(std.Int64.make(bits.high, bits.low));
			case "__int64_make": std.Int64.make(arguments[0], arguments[1]);
			case "__int64_of_int": std.Int64.ofInt(arguments[0]);
			case "__int64_ushr": std.Int64.ushr(cast arguments[0], Math.trunc(arguments[1]));
			case "__int64_xor": std.Int64.xor(cast arguments[0], cast arguments[1]);
			case "__int64_mul": std.Int64.mul(cast arguments[0], cast arguments[1]);
			case "__int64_div": std.Int64.div(cast arguments[0], cast arguments[1]);
			case "__int64_mod": std.Int64.mod(cast arguments[0], cast arguments[1]);
			case "__int64_and": std.Int64.and(cast arguments[0], cast arguments[1]);
			case "__int64_compare": std.Int64.compare(cast arguments[0], cast arguments[1]);
			case "__std_int_f64": Math.trunc(arguments[0]);
			case "__std_int_dynamic": Math.trunc(arguments[0]);
			case "__math_ceil": Math.trunc(Math.ceil(arguments[0]));
			case "__math_floor": Math.trunc(Math.floor(arguments[0]));
			case "__std_string": '${arguments[0]}';
			case "__dynamic_equal": dynamicEqual(arguments[0], arguments[1]);
			case "__array_reserve": null;
			case "__identity_hash":
				var source:InterpObject = cast arguments[0];
				if (source == null) 0 else if (identityHashes.exists(source)) identityHashes.get(source) else {
					var hash = identityHashState;
					hash ^= hash << 13;
					hash ^= hash >>> 17;
					hash ^= hash << 5;
					identityHashState = hash;
					identityHashes.set(source, hash);
					hash;
				}
			case "__reflect_is_object":
				arguments[0] != null
					&& !(arguments[0] is InterpSizedBox)
					&& !(arguments[0] is Bool)
					&& !(arguments[0] is Int)
					&& !(arguments[0] is Float)
					&& !(arguments[0] is String)
					&& !DynamicAccess.isFunction(arguments[0]);
			case "__reflect_array_length": interpArray(arguments[0]).values.length;
			case "__reflect_array_get": interpArray(arguments[0]).values[Math.trunc(arguments[1])];
			case "__call_stack_frames", "__exception_stack_frames", "std.StackTrace.callStackFrames",
				"std.StackTrace.exceptionStackFrames":
				null;
			case "__stack_frame_symbols", "__call_stack", "__exception_stack", "std.StackTrace.stackFrameSymbols",
				"std.StackTrace.nativeCallStack", "std.StackTrace.nativeExceptionStack":
				new InterpArray([]);
			default:
				var width = IrInstructions.sizedBoxWidth(name);
				if (width == null)
					throw new Exception('IR interpreter cannot execute native "$name"');
				new InterpSizedBox(width, arguments[0]);
		};
	}

	function dynamicEqual(left:Dynamic, right:Dynamic):Bool {
		// Numbers are equal by value, whatever their boxes, as the targets' box readers take them.
		var leftNumber = InterpNumber.read(left), rightNumber = InterpNumber.read(right);
		if (leftNumber != null && rightNumber != null)
			return leftNumber.equals(rightNumber);
		if (left == right)
			return true;
		if ((left is InterpEnum) && (right is InterpEnum)) {
			var leftEnum:InterpEnum = cast left,
				rightEnum:InterpEnum = cast right;
			if (leftEnum.type != rightEnum.type
				|| leftEnum.constructor != rightEnum.constructor
				|| leftEnum.fields.length != rightEnum.fields.length)
				return false;
			for (index in 0...leftEnum.fields.length)
				if (!dynamicEqual(leftEnum.fields[index], rightEnum.fields[index]))
					return false;
			return true;
		}
		return false;
	}

	function newObject(typeName:String):InterpObject {
		var object = new InterpObject(typeName),
			declaration = objectDeclaration(typeName);
		initializeObjectFields(object, declaration);
		return object;
	}

	/** Targetless IR stores values as interpreter objects, so range copies must copy those values. */
	function copyArrayRangeValues(array:InterpArray, element:IrType):Void {
		if (!isInlineValue(element))
			return;
		for (index in 0...array.values.length)
			array.values[index] = copyInlineValue(array.values[index], element);
	}

	function isInlineValue(type:IrType):Bool
		return switch type {
			case Nullable(element): isInlineValue(element);
			case Obj(nameSym): var name = nameSym.name();
				var declaration = objectDeclaration(name);
				declaration != null && declaration.isValue;
			default: false;
		};

	function copyInlineValue(input:Dynamic, type:IrType):Dynamic {
		if (input == null)
			return null;
		return switch type {
			case Nullable(element): copyInlineValue(input, element);
			case Obj(nameSym): var name = nameSym.name();
				var declaration = objectDeclaration(name);
				if (declaration == null || !declaration.isValue) input;
				else {
					var original = interpObject(input), copy = newObject(name);
					for (field in declaration.fields)
						copy.fields.set(field.name,
							copyInlineValue(original.fields.get(field.name), IrTypeTools.valueType(field.type)));
					copy;
				}
			default: input;
		};
	}

	function initializeObjectFields(object:InterpObject, declaration:Null<compiler.ir.Ir.IrObject>):Void {
		if (declaration == null)
			return;
		if (declaration.base != null)
			initializeObjectFields(object, objectDeclaration(declaration.base));
		for (field in declaration.fields)
			object.fields.set(field.name, switch IrTypeTools.valueType(field.type) {
				case Obj(nameSym): var name = nameSym.name();
					var nested = objectDeclaration(name);
					nested != null && nested.isValue ? newObject(name) : null;
				default: defaultValue(IrTypeTools.valueType(field.type));
			});
	}

	function objectDeclaration(typeName:String):Null<compiler.ir.Ir.IrObject> {
		for (object in program.objects)
			if (object.name == typeName)
				return object;
		return null;
	}

	function objectIsOfType(input:Dynamic, target:String):Bool {
		if (!(input is InterpObject))
			return false;
		var current = objectDeclaration(cast(input, InterpObject).type);
		while (current != null) {
			if (current.name == target)
				return true;
			current = current.base == null ? null : objectDeclaration(current.base);
		}
		return false;
	}

	function objectImplements(input:Dynamic, target:String):Bool {
		if (!(input is InterpObject))
			return false;
		function reaches(name:String, visited:Map<String, Bool>):Bool {
			if (name == target)
				return true;
			if (visited.exists(name))
				return false;
			visited.set(name, true);
			for (entry in program.interfaces)
				if (entry.name == name)
					for (base in entry.bases)
						if (reaches(base, visited))
							return true;
			return false;
		}
		var current = objectDeclaration(cast(input, InterpObject).type);
		while (current != null) {
			for (name in current.interfaces)
				if (reaches(name, []))
					return true;
			current = current.base == null ? null : objectDeclaration(current.base);
		}
		return false;
	}

	/**
	 * Whether `input` is a box of a 64-bit integer. An Int is an Int64 too, as it widens to one, so its box is told apart.
	 */
	public static function isInt64(input:Dynamic):Bool
		return input is Int64 && !(input is Int);

	/** Whether `input` is a Bytes object: haxe.io.Bytes is std.bytes.Bytes, a typedef that is not a runtime type. */
	static function isBytes(input:Dynamic):Bool
		return input is std.bytes.Bytes;

	/** An `I32` read as unsigned, zero-extended, or an `I64` as it is. */
	static function unsignedWide(input:Dynamic, type:IrType):Int64
		return type == I32 ? std.Int64.make(0, (input:Int)) : (cast input:Int64);

	/** Unsigned 64-bit division from the signed one; a zero divisor gives 0, as the targets do. */
	static function unsignedDivision(a:Int64, b:Int64):{quotient:Int64, remainder:Int64} {
		if (b == 0)
			return {quotient: 0, remainder: 0};
		var quotient:Int64 = if (b < 0)(std.Int64.ucompare(a, b) >= 0 ? 1 : 0) else ((a >>> 1) / b) << 1;
		var remainder = a - quotient * b;
		if (std.Int64.ucompare(remainder, b) >= 0) {
			quotient += 1;
			remainder -= b;
		}
		return {quotient: quotient, remainder: remainder};
	}

	static function numericValue(input:Dynamic):Bool
		return input is Int || input is Float;

	/** The type of the number box `input`: its width, Int, Int64 or Float; null for anything else. */
	static function numberType(input:Dynamic):Null<IrType> {
		if (input is InterpSizedBox)
			return cast(input, InterpSizedBox).width;
		if (input is Int)
			return I32;
		if (isInt64(input))
			return I64;
		return input is Float ? F64 : null;
	}

	function closureView(input:Dynamic, type:IrType):InterpClosure {
		if (!(input is InterpClosure))
			throw new Exception("Cannot cast to a function");
		var source:InterpClosure = cast input;
		if (IrVerifier.sameType(source.type, type))
			return source;
		var sourceArity = switch source.type {
			case Function(args, _): args.length;
			default: -1;
		};
		var targetArity = switch type {
			case Function(args, _): args.length;
			default: -1;
		};
		if (sourceArity < 0 || sourceArity != targetArity)
			throw new Exception("Cannot cast function with a different arity");
		return new InterpClosure(source.target, source.receiver, type, source, source.nativeName);
	}

	function invokeClosure(closure:InterpClosure, args:Array<Dynamic>):Dynamic {
		if (closure.source == null) {
			if (closure.receiver != null)
				args.unshift(closure.receiver);
			var target = closure.target;
			if (target != null)
				return execute(target, args);
			var nativeName = closure.nativeName;
			if (nativeName == null)
				throw new Exception("IR interpreter closure has neither a target nor a native");
			return executeNative(nativeName, args);
		}
		var source = closure.source;
		var sourceSignature = switch source.type {
			case Function(arguments, result): {arguments: arguments, result: result};
			default: throw new Exception("Invalid function type");
		};
		var targetSignature = switch closure.type {
			case Function(arguments, result): {arguments: arguments, result: result};
			default: throw new Exception("Invalid function type");
		};
		var converted = [
			for (index in 0...args.length)
				closureConvert(args[index], targetSignature.arguments[index], sourceSignature.arguments[index])
		];
		var result = invokeClosure(source, converted);
		return closureConvert(result, sourceSignature.result, targetSignature.result);
	}

	function closureConvert(input:Dynamic, from:IrType, to:IrType):Dynamic {
		if (IrVerifier.sameType(from, to))
			return input;
		return switch [from, to] {
			case [_, Void]: null;
			case [Void, I32]: 0;
			case [Void, I64]: std.Int64.ofInt(0);
			case [Void, Bool]: false;
			case [Void, F32 | F64]: 0.0;
			case [Void, _]: null;
			case [I32, Bool]: input != 0;
			case [_, Dyn | SharedRef]: input;
			case [_, Array(element)]: checkArrayCast(input, element);
			case [_, Function(_, _)] if (input != null): closureView(input, to);
			case [_, I32] if (input != null && numericValue(input)): Math.trunc(input);
			case [_, F32] if (input != null
				&& numericValue(input)): runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(input));
			case [_, F64] if (input != null && numericValue(input)): (input:Float);
			case [_, _] if (matchesArrayElement(input, to)): input;
			default: throw new Exception('Cannot convert closure value from ${from} to ${to}');
		};
	}

	function checkArrayCast(input:Dynamic, element:IrType):Dynamic {
		if (input == null)
			return null;
		if (!(input is InterpArray))
			throw new Exception("Cannot cast to Array");
		var array:InterpArray = cast input;
		// Open structures can view dynamic storage or records of a different shape.
		if (element.match(Dyn | SharedRef)
			|| (element.match(Structure(_)) && IrTypeTools.isRecordStorage(array.elementType))
			|| IrVerifier.sameType(IrTypeTools.runtimeType(element), IrTypeTools.runtimeType(array.elementType)))
			return array;
		// The runtimes' message: the storage's element type, then the view's.
		var mismatch =
			'Array element type mismatch: ${IrText.printType(array.elementType)} -> ${IrText.printType(element)}';
		if (!EnumOf.enumEq(IrTypeTools.runtimeType(array.elementType), Dyn))
			throw new Exception(mismatch);
		for (item in array.values)
			if (!matchesArrayElement(item, element))
				throw new Exception(mismatch);
		array.elementType = element;
		return array;
	}

	function matchesArrayElement(input:Dynamic, type:IrType):Bool {
		if (input == null)
			return switch type {
				case Nullable(_) | Bytes | Array(_) | Enum(_) | Virtual(_) | Structure(_) | Function(_,
					_) | Dyn | SharedRef: true;
				case Obj(nameSym): var name = nameSym.name();
					var object = objectDeclaration(name);
					object == null || !object.isValue;
				default: false;
			};
		return switch type {
			case Nullable(element): matchesArrayElement(input, element);
			case Dyn, SharedRef: true;
			// A sized box fills storage of each type its width widens to.
			case I32 | I64 | F64 if (input is InterpSizedBox):
				IrTypeTools.widens(cast(input, InterpSizedBox).width, type);
			case I32: input is Int;
			case F64: (input is Float && !(input is Int));
			case Bool: input is Bool;
			case I64: isInt64(input);
			case Bytes: (input is String);
			case ManagedBytes: isBytes(input);
			case Obj(nameSym): var name = nameSym.name();
				objectIsOfType(input, name);
			case Virtual(nameSym): var name = nameSym.name();
				objectImplements(input, name);
			case Enum(nameSym): var name = nameSym.name();
				(input is InterpEnum) && cast(input, InterpEnum).type == name;
			case Array(_): (input is InterpArray);
			case Function(_, _): (input is InterpClosure)
				&& IrVerifier.sameType(cast(input, InterpClosure).type, type);
			default: false;
		};
	}

	function classIdOf(object:Dynamic):Int {
		if (object == null)
			throw new Exception("IR interpreter: class id of null");
		var id = program.classIds.ids.get((cast object:InterpObject).type);
		if (id == null)
			throw new Exception('IR interpreter: class ${(cast object : InterpObject).type} has no class id');
		return id;
	}

	function objectField(object:Dynamic, name:String):Dynamic {
		var value:InterpObject = cast object;
		if (value == null)
			throw new Exception("IR interpreter field access on null");
		if (value.fields.exists(name))
			return value.fields.get(name);
		throw new Exception('IR interpreter unknown field "$name"');
	}

	function setObjectField(object:Dynamic, name:String, input:Dynamic):Void {
		var value:InterpObject = cast object;
		if (value == null)
			throw new Exception("IR interpreter field write on null");
		var declaration = objectDeclaration(value.type);
		while (declaration != null) {
			var found = false;
			for (field in declaration.fields)
				if (field.name == name) {
					found = true;
					var scalar = IrFieldStorage.scalar(field.type, field.nativeLayout),
						narrowInteger = switch IrTypeTools.valueType(field.type) {
							case I32: true;
							case Nullable(I32) if (input != null):
								scalar = IrFieldStorage.nullable(field.type);
								true;
							default: false;
						};
					if (narrowInteger && scalar != null && scalar.size > 0 && scalar.size < 4) {
						var shift = 32 - scalar.size * 8,
							truncated = Math.trunc(input) << shift;
						input = scalar.signed ? truncated >> shift : truncated >>> shift;
					} else if (IrTypeTools.valueType(field.type) == F32)
						input = runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(input));
					break;
				}
			if (found || declaration.base == null)
				break;
			declaration = objectDeclaration(declaration.base);
		}
		value.fields.set(name, input);
	}

	/** The typed array function `operation` of an array that keeps `element` (`IrArrayNatives`). */
	function typedArrayNative(operation:String, element:IrType, arguments:Array<Dynamic>):Dynamic
		return switch operation {
			case "alloc":
				new InterpArray([for (_ in 0...Math.trunc(arguments[0])) null], Math.trunc(arguments[0]) + 8);
			case "index_of":
				interpArray(arguments[0]).values.indexOf(arguments[1]);
			case "copy":
				var source = interpArray(arguments[0]);
				new InterpArray(source.values.copy(), source.capacity, source.elementType);
			case "slice":
				var source = interpArray(arguments[0]),
					sliced = source.values.slice(Math.trunc(arguments[1]), Math.trunc(arguments[2]));
				new InterpArray(sliced, sliced.length + 8, source.elementType);
			case "concat":
				var left = interpArray(arguments[0]),
					right = interpArray(arguments[1]);
				new InterpArray(left.values.concat(right.values), left.values.length + right.values.length + 8,
					left.elementType);
			case "push":
				var pushed = interpArray(arguments[0]);
				pushed.values.push(stored(element, arguments[1]));
				pushed.capacity = pushed.values.length + 8;
				pushed.values.length;
			case "pop":
				var popped = interpArray(arguments[0]);
				popped.values.length == 0 ? null : popped.values.pop();
			case "shift":
				var shifted = interpArray(arguments[0]);
				shifted.values.length == 0 ? null : shifted.values.shift();
			case "unshift":
				var unshifted = interpArray(arguments[0]);
				unshifted.values.unshift(stored(element, arguments[1]));
				unshifted.capacity = unshifted.values.length + 8;
				unshifted.values.length;
			case "insert":
				var inserted = interpArray(arguments[0]);
				inserted.values.insert(Math.trunc(arguments[1]), stored(element, arguments[2]));
				inserted.capacity = inserted.values.length + 8;
				null;
			case "splice":
				var source = interpArray(arguments[0]),
					removed = source.values.splice(Math.trunc(arguments[1]), Math.trunc(arguments[2]));
				new InterpArray(removed, removed.length + 8, source.elementType);
			case "remove":
				interpArray(arguments[0]).values.remove(arguments[1]);
			case "reverse":
				interpArray(arguments[0]).values.reverse();
				null;
			// As the runtime's: a longer array gains the element type's zero, a shorter one drops its tail.
			case "resize":
				var resized = interpArray(arguments[0]),
					length = Math.trunc(arguments[1]);
				if (length < 0)
					throw new Exception("IR interpreter: Array.resize length must be non-negative");
				if (length < resized.values.length)
					resized.values.splice(length, resized.values.length - length);
				while (resized.values.length < length)
					resized.values.push(defaultValue(element));
				if (resized.capacity < length)
					resized.capacity = length;
				null;
			default: throw new Exception('IR interpreter cannot execute array operation "$operation"');
		};

	/** `value` as an array that keeps `element` holds it: an 8- or 16-bit integer wraps to its width and sign. */
	static function stored(element:IrType, value:Dynamic):Dynamic
		return switch element {
			case I8: (Math.trunc(value) << 24) >> 24;
			case U8: Math.trunc(value) & 0xFF;
			case I16: (Math.trunc(value) << 16) >> 16;
			case U16: Math.trunc(value) & 0xFFFF;
			default: value;
		};

	function arrayGet(array:Dynamic, index:Int):Dynamic {
		var value = interpArray(array);
		if (index < 0 || index >= value.values.length)
			throw new Exception('IR interpreter array index $index is out of bounds');
		return value.values[index];
	}

	function arraySet(array:Dynamic, index:Int, input:Dynamic, initial:Dynamic):Void {
		var value = interpArray(array);
		if (index < 0)
			throw new Exception('IR interpreter array index $index is out of bounds');
		// Haxe array writes grow the array. Iterator comprehensions start with
		// an empty result because their final length is not known in advance.
		while (value.values.length <= index)
			value.values.push(initial);
		if (value.capacity < value.values.length)
			value.capacity = value.values.length + 8;
		value.values[index] = input;
	}

	function interpArray(value:Dynamic):InterpArray {
		var array:InterpArray = cast value;
		if (array == null)
			throw new Exception("IR interpreter array access on null");
		return array;
	}

	function interpIterator(value:Dynamic):InterpIterator {
		var iterator:InterpIterator = cast value;
		if (iterator == null)
			throw new Exception("IR interpreter iterator access on null");
		return iterator;
	}

	function interpObject(value:Dynamic):InterpObject {
		var object:InterpObject = cast value;
		if (object == null)
			throw new Exception("IR interpreter object access on null");
		return object;
	}

	function methodFunction(typeName:String, name:String):String {
		var declaration = objectDeclaration(typeName);
		if (declaration != null) {
			for (method in declaration.methods)
				if (method.name == name)
					return method.functionName.name;
			if (declaration.base != null)
				return methodFunction(declaration.base, name);
		}
		throw new Exception('IR interpreter unknown method "$typeName.$name"');
	}

	/** `__string_hash`: any hash of the text does, as nothing outside one run sees it; null hashes to 0. */
	/** `__string_byte_find_last`: where the last `needle` that ends at `before` or earlier starts, or -1. */
	static function utf8FindLast(value:String, needle:String, before:Int):Int {
		var length = needle.byteLength(),
			end = before < value.byteLength() ? before : value.byteLength(),
			at = end - length;
		while (at >= 0 && !utf8MatchesAt(value, needle, at, length))
			at--;
		return at < 0 ? -1 : at;
	}

	/** `__string_byte_matches_at`: whether the first `length` bytes of `needle` are at byte `at` of `value`. */
	static function utf8MatchesAt(value:String, needle:String, at:Int, length:Int):Bool {
		if (length <= 0)
			return true;
		var bytes = value.utf8Bytes(), wanted = needle.utf8Bytes();
		if (at < 0 || length > wanted.length || at > bytes.length - length)
			return false;
		for (index in 0...length)
			if (bytes.get(at + index) != wanted.get(index))
				return false;
		return true;
	}

	/** `__string_byte_at`: the UTF-8 byte at `offset`, or -1 outside `value`. */
	static function utf8ByteAt(value:String, offset:Int):Int {
		var bytes = value.utf8Bytes();
		return offset < 0 || offset >= bytes.length ? -1 : bytes.get(offset);
	}

	/** `__string_is_ascii`: whether no byte of `value` is 0x80 or above. */
	static function isAsciiText(value:String):Bool {
		var bytes = value.utf8Bytes();
		for (index in 0...bytes.length)
			if (bytes.get(index) >= 0x80)
				return false;
		return true;
	}

	/** `__string_compare_full`: the order of the UTF-8 bytes, which is that of the code points. */
	static function compareUtf8(left:String, right:String):Int {
		var a = left.utf8Bytes(), b = right.utf8Bytes();
		for (index in 0...(a.length < b.length ? a.length : b.length))
			if (a.get(index) != b.get(index))
				return a.get(index) - b.get(index);
		return a.length - b.length;
	}

	static function stringHash(value:Dynamic):Int {
		if (value == null)
			return 0;
		var bytes = ValueText.of(value).utf8Bytes(), hash = bytes.length;
		for (index in 0...bytes.length)
			hash = hash * 31 + bytes.get(index);
		return hash;
	}

	static function defaultValue(type:compiler.ir.Ir.IrType):Dynamic
		return switch type {
			case I32, EnumTag(_), I8, U8, I16, U16, U32: 0;
			case I64, U64: std.Int64.ofInt(0);
			case Bool: false;
			case F32, F64: 0.0;
			default: null;
		};

	static function value(values:Map<Int, Dynamic>, value:IrValueId):Dynamic {
		if (!values.exists(value))
			throw new Exception('IR interpreter read of undefined value $value');
		return values.get(value);
	}
}

/**
 * A number boxed at a width of its own (ADR 0024 decision 5), as `IrInstructions.toDynSized` boxes one and `ToDyn` a
 * Float32: `held` is the value its compute type holds, an Int, the Int64 of a UInt64's bits, or a Float32's Float.
 */
private class InterpSizedBox {
	public final width:IrType;
	public final held:Dynamic;

	public function new(width:IrType, held:Dynamic) {
		this.width = width;
		this.held = held;
	}

	/** The value as `type`, a cast from Dynamic does: an integer truncated, a Float converted, any other type the box. */
	/** The number the box holds, as the targets' box readers take it. */
	public function number():InterpNumber
		return switch width {
			case F32: new InterpNumber(InterpNumber.FLOAT, 0, held);
			case U32: new InterpNumber(InterpNumber.INTEGER, std.Int64.make(0, held), 0);
			case U64:
				var bits:Int64 = held;
				new InterpNumber(bits < 0 ? InterpNumber.UNSIGNED : InterpNumber.INTEGER, bits, 0);
			default: new InterpNumber(InterpNumber.INTEGER, std.Int64.ofInt(held), 0);
		};

	public function unboxAs(type:IrType):Dynamic {
		var number = number();
		return switch type {
			case I32: number.kind == InterpNumber.FLOAT ? Math.trunc(number.number) : number.integer.low;
			case I64: number.kind == InterpNumber.FLOAT ? std.Int64.fromFloat(number.number) : number.integer;
			case F64 | F32: number.asFloat();
			case Nullable(element): unboxAs(element);
			default: this;
		};
	}

	public function toString():String {
		var number = number();
		return switch number.kind {
			case InterpNumber.FLOAT: '${number.number}';
			case InterpNumber.UNSIGNED:
				// The tenth by a signed division of the halved bits, then the last digit.
				var tenth = std.Int64.div(std.Int64.ushr(number.integer, 1), 5);
				std.Int64.toStr(tenth) + std.Int64.toStr(std.Int64.sub(number.integer, std.Int64.mul(tenth, 10)));
			default: std.Int64.toStr(number.integer);
		};
	}
}

/**
 * A number as the targets' box readers take it (`WasmNumberBoxes`, HashLink's `hl_box_number`): an integer as an Int64,
 * a UInt64 past the Int64 range as its bits, a Float as a Float.
 */
private class InterpNumber {
	public static inline final INTEGER = 1;
	public static inline final FLOAT = 2;
	public static inline final UNSIGNED = 3;

	public final kind:Int;
	public final integer:Int64;
	public final number:Float;

	public function new(kind:Int, integer:Int64, number:Float) {
		this.kind = kind;
		this.integer = integer;
		this.number = number;
	}

	/** The number `input` holds, or null when it holds none. */
	public static function read(input:Dynamic):Null<InterpNumber> {
		if (input is InterpSizedBox)
			return cast(input, InterpSizedBox).number();
		if (input is Int)
			return new InterpNumber(INTEGER, std.Int64.ofInt(input), 0);
		if (IrInterpreter.isInt64(input))
			return new InterpNumber(INTEGER, input, 0);
		return input is Float ? new InterpNumber(FLOAT, 0, input) : null;
	}

	/** The value as a Float: one past the Int64 range unsigned. */
	public function asFloat():Float {
		if (kind == FLOAT)
			return number;
		var high:Float = integer.high, low:Float = integer.low;
		if (kind == UNSIGNED && high < 0)
			high += 4294967296.0;
		return high * 4294967296.0 + (low < 0 ? low + 4294967296.0 : low);
	}

	/** Equal as the targets' readers compare: as Floats when either is one, else of one kind with equal bits. */
	public function equals(other:InterpNumber):Bool
		return kind == FLOAT || other.kind == FLOAT ? asFloat() == other.asFloat() : kind == other.kind
			&& integer == other.integer;
}

private class InterpObject {
	public final type:String;
	public final fields:Map<String, Dynamic> = [];

	public function new(type:String)
		this.type = type;
}

private class InterpArray {
	public final values:Array<Dynamic>;
	public var capacity:Int;
	public var elementType:IrType;

	public function new(values:Array<Dynamic>, ?capacity:Int, ?elementType:IrType) {
		this.values = values;
		this.capacity = capacity == null ? values.length : capacity;
		this.elementType = elementType == null ? Dyn : elementType;
	}
}

private class InterpIterator {
	public final values:InterpArray;
	public var position:Int = 0;

	public function new(values:InterpArray)
		this.values = values;
}

private class InterpEnum {
	public final type:String;
	public final constructor:Int;
	public final fields:Array<Dynamic>;

	public function new(type:String, constructor:Int, fields:Array<Dynamic>) {
		this.type = type;
		this.constructor = constructor;
		this.fields = fields;
	}
}

private class InterpTypeRef {
	public final type:compiler.ir.Ir.IrType;

	public function new(type:compiler.ir.Ir.IrType)
		this.type = type;
}

private class InterpClosure {
	public final target:Null<IrFunction>;
	public final receiver:Dynamic;
	public final type:IrType;
	public final source:Null<InterpClosure>;
	public final nativeName:Null<String>;

	public function new(target:Null<IrFunction>, receiver:Dynamic, type:IrType, ?source:InterpClosure,
			?nativeName:String) {
		this.target = target;
		this.receiver = receiver;
		this.type = type;
		this.source = source;
		this.nativeName = nativeName;
	}
}

/**
 * The record loops over a map walk with (`RuntimeType.WALK_PREFIX`): once the map moved its entries, the positions it
 * dropped, null for every position, and the successor.
 */
private class InterpMapWalk {
	public var next:Null<InterpMapWalk> = null;

	var drops:Null<Array<Int>> = null;

	public function new() {}

	public function moved(dropped:Int):InterpMapWalk {
		drops = [for (_ in 0...dropped) 0];
		next = new InterpMapWalk();
		return next;
	}

	public function drop(index:Int, position:Int):Void {
		var dropped = drops;
		if (dropped == null)
			throw new Exception("A walk record drop before its move");
		dropped[index] = position;
	}

	public function cleared():InterpMapWalk {
		next = new InterpMapWalk();
		return next;
	}

	public function translate(position:Int):Int {
		var dropped = drops;
		if (dropped == null)
			return 0;
		var before = 0;
		while (before < dropped.length && dropped[before] < position)
			before++;
		return position - before;
	}
}

/** A value thrown by the interpreted program, carried across host frames without wrapping in ValueException. */
private class InterpThrown extends Exception {
	public final payload:Dynamic;

	public function new(payload:Dynamic) {
		super('$payload');
		this.payload = payload;
	}
}

/** The interpreter reached an `Unreachable` terminator: a trap, as on the backends. */
class IrInterpreterTrap extends Exception {
	public function new(message:String)
		super(message);
}
