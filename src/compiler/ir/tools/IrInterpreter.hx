package compiler.ir.tools;

import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.model.Ir.IrBlock;
import compiler.ir.model.Ir.IrInstruction;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrTerminator;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.IrFieldStorage;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.verify.IrVerifier;

/** Reference executor for the semantic SSA IR, independent of any target ABI. */
class IrInterpreter {
	final program:IrProgram;
	final functions:Map<String, IrFunction> = [];
	final enumKindQueries:Map<String, Bool> = [];

	/** The runtime symbol of each native declared under another name (a stdlib extern), which it executes as. */
	final runtimeSymbols:Map<String, String> = [];
	final globals:Map<String, Dynamic> = [];
	var steps:Int;
	var maxSteps:Int;
	var reactiveHashState:Int = 0x6d2b79f5;
	final reactiveHashes:haxe.ds.ObjectMap<InterpObject, Int> = new haxe.ds.ObjectMap();

	public function new(program:IrProgram, ?maxSteps:Int = 1000000) {
		this.program = program;
		for (native in program.natives)
			if (native.library == "haxeon_runtime") {
				if (native.symbol == "__reflect_is_enum")
					enumKindQueries.set(native.name, true);
				else if (native.symbol != native.name)
					runtimeSymbols.set(native.name, native.symbol);
			}
		this.maxSteps = maxSteps;
		for (fn in program.functions)
			functions.set(fn.name, fn);
		for (field in program.staticFields)
			globals.set(field.name, defaultValue(field.type));
	}

	public function run(?functionName:String, ?arguments:Array<Dynamic>):Dynamic {
		var name = functionName == null ? program.entryPoint : functionName;
		if (!functions.exists(name))
			throw 'IR interpreter cannot find function "$name"';
		steps = 0;
		return execute(functions.get(name), arguments == null ? [] : arguments);
	}

	function execute(fn:IrFunction, arguments:Array<Dynamic>):Dynamic {
		if (arguments.length != fn.arguments.length)
			throw 'IR interpreter call to ${fn.name} expected ${fn.arguments.length} arguments, got ${arguments.length}';
		var blocks:Map<Int, IrBlock> = [], values:Map<Int, Dynamic> = [];
		for (block in fn.blocks)
			blocks.set(block.id, block);
		for (index in 0...fn.arguments.length)
			values.set(fn.arguments[index].id, arguments[index]);
		var current = fn.blocks[0].id,
			predecessor:Null<Int> = null,
			activeCatch:Null<Int> = null,
			thrown:Dynamic = null;
		while (true) {
			if (++steps > maxSteps)
				throw 'IR interpreter exceeded the ${maxSteps} step limit in ${fn.name}';
			var block = blocks.get(current);
			if (block == null)
				throw 'IR interpreter reached unknown block $current in ${fn.name}';
			try {
				for (located in block.instructions)
					switch located.value {
						case Phi(output, inputs):
							if (predecessor == null)
								throw 'IR interpreter reached phi ${output.id} without a predecessor';
							var found = false;
							for (input in inputs)
								if (input.block == predecessor) {
									values.set(output.id, value(values, input.value));
									found = true;
									break;
								}
							if (!found)
								throw 'IR interpreter has no phi input from block $predecessor';
						case BeginTry(catchBlock, _, _):
							activeCatch = catchBlock;
						case EndTry(_, _):
							activeCatch = null;
						case Catch(output):
							values.set(output.id, thrown);
							thrown = null;
						default:
							var output = outputOf(located.value),
								result = executeInstruction(located.value, values);
							if (output != null)
								values.set(output.id, result);
					}
				if (block.terminator == null)
					throw 'IR interpreter reached unterminated block $current';
				switch block.terminator.value {
					case Unreachable:
						// A trap, not a Haxe exception: nothing in the interpreted program may catch it.
						throw new IrInterpreterTrap("reached an Unreachable terminator in block " + current);
					case Return(result):
						return value(values, result);
					case Throw(result), Rethrow(result):
						throw value(values, result);
					case Jump(target):
						predecessor = current;
						current = target;
					case Branch(condition, yes, no):
						predecessor = current;
						current = value(values, condition) ? yes : no;
					case Switch(selector, targets, otherwise):
						predecessor = current;
						var index:Int = value(values, selector);
						current = index >= 0 && index < targets.length ? targets[index] : otherwise;
				}
			} catch (failure:Dynamic) {
				// A trap is no exception of the interpreted program: its own try blocks do not see it.
				if (activeCatch == null || Std.isOfType(failure, IrInterpreterTrap))
					throw failure;
				thrown = failure;
				predecessor = current;
				current = activeCatch;
				activeCatch = null;
			}
		}
	}

	function executeInstruction(instruction:IrInstruction, values:Map<Int, Dynamic>):Dynamic {
		return switch instruction {
			case ConstVoid(_): null;
			case ConstInt(output, value): output.type == I64 ? haxe.Int64.ofInt(value) : (value:Dynamic);
			case ConstFloat(_, value): value;
			case ConstString(_, value): value;
			case StaticDataAddress(_, _): throw "IR interpreter cannot execute target static data addresses";
			case PointerOffset(_, _, _), MemoryLoad(_, _, _, _), MemoryStore(_, _, _):
				throw "IR interpreter cannot execute unmanaged native memory operations";
			case ConstBool(_, value): value;
			case ConstNull(output): switch output.type {
					case EnumTag(_): 0;
					default: null;
				};
			case TypeValue(_, type): new InterpTypeRef(type);
			case ToDyn(_, input): value(values, input);
			case IntToInt64(_, input): haxe.Int64.ofInt(value(values, input));
			case Int64ToInt(_, input): haxe.Int64.toInt(value(values, input));
			case Int64ToFloat(_, input):
				// The high word times 2^32 is exact, so adding the unsigned low word rounds once, as the targets' conversion does.
				var wide:haxe.Int64 = value(values, input);
				wide.high * 4294967296.0 + (wide.low < 0 ? wide.low + 4294967296.0 : wide.low);
			case SafeCast(output, input):
				var actual:Dynamic = value(values, input);
				switch output.type {
					case Function(_, _) if (actual != null):
						actual = closureView(actual, output.type);
					case Array(element) if (actual != null):
						checkArrayCast(actual, element);
					case Obj(target) if (actual != null && !objectIsOfType(actual, target)):
						throw 'Cannot cast to "$target"';
					case TypeRef if (actual != null && !Std.isOfType(actual, InterpTypeRef)):
						throw "Cannot cast to a type handle";
					case I32 if (input.type == Dyn && actual != null):
						if (!numericValue(actual))
							throw "Cannot cast to Int";
						actual = Std.int(actual);
					default:
				}
				actual;
			case Add(output, left, right), Sub(output, left, right), Mul(output, left, right), Div(output, left, right),
				Mod(output, left, right),
				BitAnd(output, left, right), BitXor(output, left, right),
				BitOr(output, left, right) if (output.type == I64):
				var a:haxe.Int64 = cast value(values, left),
					b:haxe.Int64 = cast value(values, right);
				switch instruction {
					case Add(_, _, _): a + b;
					case Sub(_, _, _): a - b;
					case Mul(_, _, _): a * b;
					case Div(_, _, _): a / b;
					case Mod(_, _, _): a % b;
					case BitAnd(_, _, _): a & b;
					case BitXor(_, _, _): a ^ b;
					case BitOr(_, _, _): a | b;
					default: throw "Invalid Int64 binary operation";
				}
			case ShiftLeft(output, left, right), ShiftRight(output, left, right),
				UnsignedShiftRight(output, left, right) if (output.type == I64):
				var a:haxe.Int64 = cast value(values, left),
					shift:Int = value(values, right);
				switch instruction {
					case ShiftLeft(_, _, _): a << shift;
					case ShiftRight(_, _, _): a >> shift;
					case UnsignedShiftRight(_, _, _): a >>> shift;
					default: throw "Invalid Int64 shift operation";
				}
			case Less(_, left, right) if (left.type == I64): haxe.Int64.compare(cast value(values, left),
				cast value(values, right)) < 0;
			case LessEqual(_, left, right) if (left.type == I64): haxe.Int64.compare(cast value(values, left),
				cast value(values, right)) <= 0;
			case Equal(_, left, right) if (left.type == I64 && right.type == I64):
				haxe.Int64.compare(cast value(values, left), cast value(values, right)) == 0;
			case UnsignedLess(_, left, right), UnsignedLessEqual(_, left, right):
				var order = haxe.Int64.ucompare(unsignedWide(value(values, left), left.type),
					unsignedWide(value(values, right), right.type));
				instruction.match(UnsignedLess(_, _, _)) ? order < 0 : order <= 0;
			case UnsignedDiv(output, left, right), UnsignedMod(output, left, right):
				var division = unsignedDivision(unsignedWide(value(values, left), left.type),
					unsignedWide(value(values, right), right.type)),
					result = instruction.match(UnsignedDiv(_, _, _)) ? division.quotient : division.remainder;
				output.type == I32 ? haxe.Int64.toInt(result) : result;
			case UnsignedToFloat(_, input):
				var wide = unsignedWide(value(values, input), input.type);
				(wide.high < 0 ? wide.high + 4294967296.0 : wide.high) * 4294967296.0
					+ (wide.low < 0 ? wide.low + 4294967296.0 : wide.low);
			case Add(output, left, right), Sub(output, left, right), Mul(output, left, right) if (output.type == I32):
				var a:Int = value(values, left), b:Int = value(values, right);
				switch instruction {
					case Add(_, _, _): a + b;
					case Sub(_, _, _): a - b;
					case Mul(_, _, _): a * b;
					default: throw "Invalid Int32 arithmetic operation";
				}

			case Add(_, left, right): value(values, left) + value(values, right);
			case Sub(_, left, right): value(values, left) - value(values, right);
			case Mul(_, left, right): value(values, left) * value(values, right);
			case Div(_, left, right): value(values, left) / value(values, right);
			case Mod(_, left, right): Std.int(value(values, left)) % Std.int(value(values, right));
			case BitAnd(_, left, right): Std.int(value(values, left)) & Std.int(value(values, right));
			case BitXor(_, left, right): Std.int(value(values, left)) ^ Std.int(value(values, right));
			case BitOr(_, left, right): Std.int(value(values, left)) | Std.int(value(values, right));
			case ShiftLeft(_, left, right): Std.int(value(values, left)) << Std.int(value(values, right));
			case ShiftRight(_, left, right): Std.int(value(values, left)) >> Std.int(value(values, right));
			case UnsignedShiftRight(_, left, right): Std.int(value(values, left)) >>> Std.int(value(values, right));
			case Less(_, left, right): value(values, left) < value(values, right);
			case LessEqual(_, left, right): value(values, left) <= value(values, right);
			case Equal(_, left, right):
				switch [left.type, right.type] {
					case [F32 | F64, F32 | F64]:
						var leftFloat:Float = value(values, left),
							rightFloat:Float = value(values, right);
						leftFloat == rightFloat;
					default: value(values, left) == value(values, right);
				}
			case IntToFloat(_, input): value(values, input);
			case FloatToInt(_, input): Std.int(value(values, input));
			case FloatToFloat(output, input):
				var floatValue:Float = value(values, input);
				output.type == F32 ? haxe.io.FPHelper.i32ToFloat(haxe.io.FPHelper.floatToI32(floatValue)) : floatValue;
			case GlobalGet(_, name): globals.get(name);
			case TypeDescriptor(_,
				declaration): globals.get(compiler.ir.passes.objects.IrTypeDescriptors.global(declaration));
			case GlobalSet(name, input):
				globals.set(name, value(values, input));
				null;
			case NewObject(_, typeName): newObject(typeName);
			case ValueInit(out): newObject(compiler.ir.model.IrTypeTools.valueObjectName(out.type));
			case FieldGet(_, object, fieldName): objectField(value(values, object), fieldName);
			case FieldSet(object, fieldName, input):
				setObjectField(value(values, object), fieldName, value(values, input));
				null;
			case ArrayGet(_, array, index): arrayGet(value(values, array), Std.int(value(values, index)));
			case ArraySet(array, index, input):
				var element = switch array.type {
					case Array(element): element;
					default: Dyn;
				};
				arraySet(value(values, array), Std.int(value(values, index)), stored(element, value(values, input)),
					defaultValue(element));
				null;
			case ArraySize(_, array): interpArray(value(values, array)).values.length;
			case IteratorNew(_, array): new InterpIterator(interpArray(value(values, array)));
			case IteratorHasNext(_, iterator):
				var cursor = interpIterator(value(values, iterator));
				cursor.position < cursor.values.values.length;
			case IteratorNext(_, iterator):
				var cursor = interpIterator(value(values, iterator));
				if (cursor.position >= cursor.values.values.length)
					throw "Iterator has no next value";
				cursor.values.values[cursor.position++];
			case Call(_, name, _) if (name.name == IrHlFrameStorage.RESULT_AREA):
				new Map<Int, Dynamic>();
			case Call(_, name, arguments) if (name.name == IrHlFrameStorage.AREA_STORE):
				var area:Map<Int, Dynamic> = cast value(values, arguments[0]);
				area.set(value(values, arguments[1]), value(values, arguments[2]));
				null;
			case Call(_, name, arguments) if (name.name == IrHlFrameStorage.AREA_LOAD):
				var area:Map<Int, Dynamic> = cast value(values, arguments[0]);
				area.get(value(values, arguments[1]));
			case Call(_, name, arguments) if (name.name == IrReferenceIdentity.NAME):
				value(values, arguments[0]) == value(values, arguments[1]);
			case Call(_, name, arguments) if (name.name == IrReceiverCheck.NAME):
				switch arguments[0].type {
					case EnumTag(_):
						var tag:Int = value(values, arguments[0]);
						if (tag == 0) throw "Null access";
					default:
						if (value(values, arguments[0]) == null) throw "Null access";
				}
				null;
			case Call(output, name, arguments)
				if (IrScalarWordBits.matches(name.name)
				&& arguments.length == 1
				&& IrScalarWordBits.valid(name.name, arguments[0].type, output.type)):
				switch [arguments[0].type, output.type] {
					case [EnumTag(_), I32] | [I32, EnumTag(_)]: value(values, arguments[0]);
					default: throw "IR interpreter cannot execute native scalar word transport";
				};
			case Call(_, name,
				arguments) if (name.name == IrValueLaneReference.PACK || name.name == IrValueLaneReference.UNPACK):
				value(values, arguments[0]);
			case Call(output, callTarget, arguments) if (callTarget.name == IrArrayFactory.NAME):
				var element = switch output.type {
					case Array(element): element;
					default: throw "Invalid array factory result";
				}, length = Std.int(value(values, arguments[0]));
				new InterpArray([for (_ in 0...length) defaultValue(element)], length + 8, element);
			case Intrinsic(_, EnumDynamicBox(_), [input]) | Intrinsic(_, EnumDynamicView(_), [input]):
				value(values, input);
			case Intrinsic(_, EnumTagBox(EnumTag(name)), [input]):
				var tag:Int = value(values, input),
					declaration = Lambda.find(program.enums, entry -> entry.name == name);
				if (tag == 0) null;
				else if (declaration == null || tag < 0 || tag > declaration.cases.length) throw "Invalid enum tag";
				else
					new InterpEnum(name, tag
						- 1, []);
			case Intrinsic(_, EnumTagUnbox(EnumTag(name)), [input]):
				var actual = value(values, input);
				if (actual == null) 0;
				else if (!Std.isOfType(actual,
					InterpEnum) || cast(actual, InterpEnum).type != name) throw 'Invalid cast to $name';
				else cast(actual, InterpEnum).constructor + 1;
			case Call(output, name, arguments):
				var args = [for (argument in arguments) value(values, argument)];
				if (functions.exists(name.name)) execute(functions.get(name.name), args);
				else {
					var result = executeNative(name.name, args);
					if (StringTools.startsWith(name.name, "__array_alloc_")
						&& name.name != "__array_alloc_typed_ref"
						&& Std.isOfType(result, InterpArray))
						switch output.type {
							case Array(element):
								var array:InterpArray = cast result;
								array.elementType = element;
								for (index in 0...array.values.length)
									array.values[index] = defaultValue(element);
							default:
						}
					if (arguments.length > 0
						&& (StringTools.startsWith(name.name, "__array_copy_")
						|| StringTools.startsWith(name.name, "__array_slice_")
						|| StringTools.startsWith(name.name, "__array_concat_")))
						switch arguments[0].type {
							case Array(element): copyArrayRangeValues(interpArray(result), element);
							default:
						}
					result;
				}
			case CNativeCall(_, name, _):
				throw 'IR interpreter cannot execute ordinary C native "$name" without a host binding';
			case StaticClosure(out, name): new InterpClosure(functions.get(name.name), null, out.type, null,
				functions.exists(name.name) ? null : name.name);
			case InstanceClosure(out, name, receiver): new InterpClosure(functions.get(name.name),
				value(values, receiver),
				out.type);
			case CallClosure(_, closure, arguments):
				var callable:InterpClosure = cast value(values, closure),
					args = [for (argument in arguments) value(values, argument)];
				invokeClosure(callable, args);
			case MethodCall(_, object, methodName, arguments, _):
				var receiver = value(values, object),
					functionName = methodFunction(interpObject(receiver).type, methodName),
					target = functions.get(functionName),
					args = [receiver];
				if (target == null)
					throw 'IR interpreter has no method "$functionName"';
				for (index in 0...arguments.length) {
					var argument = arguments[index],
						item = value(values, argument);
					// The interpreter has no non-null native pointer values; a Dynamic value cannot
					// satisfy a pointer parameter merely because its host representation is an Int.
					if (item != null && Type.enumEq(argument.type, Dyn)
						&& Type.enumEq(target.arguments[index + 1].type, RawPtr))
						throw "Invalid cast to hl.Bytes";
					args.push(item);
				}
				execute(target, args);
			case ToVirtual(_, input), Upcast(_, input): value(values, input);
			case ClassId(_, input): classIdOf(value(values, input));
			case MakeEnum(output, typeName, constructor, arguments):
				switch output.type {
					case EnumTag(_): constructor + 1;
					default: new InterpEnum(typeName, constructor,
						[for (argument in arguments) value(values, argument)]);
				};
			case EnumIndex(_, input):
				switch input.type {
					case EnumTag(_):
						var tag:Int = value(values, input);
						if (tag == 0)
							throw "Null access";
						tag - 1;
					default: cast(value(values, input), InterpEnum).constructor;
				};
			case EnumField(_, input, _, field): cast(value(values, input), InterpEnum).fields[field];
			default: throw 'IR interpreter does not yet execute ${Std.string(instruction)}';
		};
	}

	/** Logical String-map model; native targets choose their own hash tables and value carriers. */
	function executeStringMap(name:String, arguments:Array<Dynamic>):Dynamic {
		var parts = name.substr("__map_string_".length).split("_");
		if (parts.length != 2)
			throw 'Unsupported String map native "$name"';
		var element:IrType = switch parts[0] {
			case "i32": I32;
			case "i64": I64;
			case "bool": Bool;
			case "f64": F64;
			case "bytes": Bytes;
			case "ref": Dyn;
			default: throw 'Unsupported String map value kind "${parts[0]}"';
		};
		if (parts[1] == "alloc")
			return new InterpStringMap(element);
		var map:InterpStringMap = cast arguments[0];
		return switch parts[1] {
			case "get":
				var at = map.find(arguments[1]);
				at < 0 ? null : map.entries[at].value;
			case "exists": map.find(arguments[1]) >= 0;
			case "index": map.find(arguments[1]);
			case "value": map.entries[arguments[1]].value;
			case "set":
				var at = map.find(arguments[1]);
				if (at < 0)
					map.entries.push({key: arguments[1], value: arguments[2]});
				else
					map.entries[at].value = arguments[2];
				null;
			case "remove":
				var at = map.find(arguments[1]);
				if (at < 0) false;
				else {
					map.entries.splice(at, 1);
					true;
				}
			case "size": map.entries.length;
			case "clear":
				map.entries.resize(0);
				null;
			case "copy":
				var result = new InterpStringMap(map.elementType);
				for (entry in map.entries)
					result.entries.push({key: entry.key, value: entry.value});
				result;
			case "keys": new InterpArray([for (entry in map.entries) entry.key], map.entries.length, Bytes);
			case "values", "handles": new InterpArray([for (entry in map.entries) entry.value], map.entries.length,
				map.elementType);
			default: throw 'Unsupported String map operation "${parts[1]}"';
		};
	}

	function executeNative(declared:String, arguments:Array<Dynamic>):Dynamic {
		// A closure's receiver query is declared once per closure signature, all under the one symbol it shares.
		if (StringTools.startsWith(declared, "$scalar-closure:receiver:")
			|| StringTools.startsWith(declared, "$wasm:closure-receiver:")) {
			var value = arguments[0], probe = arguments[1];
			if (!Std.isOfType(value, InterpClosure) || !Std.isOfType(probe, InterpClosure))
				return null;
			var closure:InterpClosure = cast value,
				expected:InterpClosure = cast probe;
			return closure.target == expected.target
				&& closure.nativeName == expected.nativeName ? closure.receiver : null;
		}
		var name = runtimeSymbols.get(declared) ?? declared;
		var typed = IrArrayNatives.parse(name);
		if (typed != null)
			return typedArrayNative(typed.operation, typed.element, arguments);
		if (StringTools.startsWith(name, "__map_string_"))
			return executeStringMap(name, arguments);

		if (enumKindQueries.exists(name))
			return Std.isOfType(arguments[0], InterpEnum);
		return switch name {
			case "__exit": null;
			case "__dynamic_object_type_id":
				Std.isOfType(arguments[0], InterpObject)
					? IrTypeIdentity.id(Obj(cast(arguments[0], InterpObject).type)) : 0;
			case IrExactTypeFacts.TEST:
				var reference:InterpTypeRef = cast arguments[1],
					input:Dynamic = arguments[0];
				switch reference.type {
					case Obj(target): Std.isOfType(input, InterpObject) && cast(input, InterpObject).type == target;
					default: false;
				};
			case "__std_is_exact_type":
				var reference:InterpTypeRef = cast arguments[1],
					input:Dynamic = arguments[0];
				switch reference.type {
					case Obj(target): Std.isOfType(input, InterpObject) && cast(input, InterpObject).type == target;
					case Enum(target): Std.isOfType(input, InterpEnum) && cast(input, InterpEnum).type == target;
					// A boxed scalar is exactly its kind.
					case I32: input is Int;
					case F64: input is Float && !(input is Int);
					case Bool: input is Bool;
					case I64: isInt64(input);
					default: false;
				};
			case "__std_is_of_type":
				var reference:InterpTypeRef = cast arguments[1],
					input = arguments[0];
				switch reference.type {
					case Obj(target): objectIsOfType(input, target);
					case Enum(target): Std.isOfType(input, InterpEnum) && cast(input, InterpEnum).type == target;
					case Virtual(target): objectImplements(input, target);
					case I32: input is Int;
					// As in Haxe, an Int is a Float.
					case F64: input is Float;
					case Bool: input is Bool;
					case I64: isInt64(input);
					case TypeRef: Std.isOfType(input, InterpTypeRef);
					case Bytes: Std.isOfType(input, String);
					case ManagedBytes: isBytes(input);
					case Array(_): Std.isOfType(input, InterpArray);
					case Iterator(element): Std.isOfType(input, InterpIterator)
						&& IrVerifier.sameType(cast(input, InterpIterator).values.elementType, element);
					default: false;
				};
			case "__closure_is_of_type": Std.isOfType(arguments[0],
				InterpClosure)
				&& IrVerifier.sameType(cast(arguments[0], InterpClosure).type, cast(arguments[1], InterpTypeRef).type);
			case "__array_alloc_typed_ref":
				new InterpArray([for (_ in 0...Std.int(arguments[0])) null], Std.int(arguments[0]) + 8,
					cast(arguments[1], InterpTypeRef).type);
			case "__array_check_cast":
				checkArrayCast(arguments[0], cast(arguments[1], InterpTypeRef).type);
			case "__array_join_bytes":
				interpArray(arguments[0]).values.join(Std.string(arguments[1]));
			case "__array_copy_any", "__array_slice_any", "__array_concat_any":
				typedArrayNative(name.substring("__array_".length, name.lastIndexOf("_")), Dyn, arguments);
			case "__string_length":
				if (arguments[0] == null)
					throw "Null access .length";
				Std.string(arguments[0]).length;
			case "__string_concat": Std.string(arguments[0]) + Std.string(arguments[1]);
			case "__string_concat3": Std.string(arguments[0]) + Std.string(arguments[1]) + Std.string(arguments[2]);
			case "__string_equal": arguments[0] == null || arguments[1] == null ? arguments[0]
				== arguments[1] : Std.string(arguments[0]) == Std.string(arguments[1]);
			case "__string_char_code_at": Std.string(arguments[0]).charCodeAt(Std.int(arguments[1]));
			case "__string_to_lower_case": Std.string(arguments[0]).toLowerCase();
			case "__string_to_upper_case": Std.string(arguments[0]).toUpperCase();
			case "__f32_to_i32_bits", "__float_to_f32_bits": haxe.io.FPHelper.floatToI32(arguments[0]);
			case "__i32_to_f32_bits", "__f32_bits_to_float": haxe.io.FPHelper.i32ToFloat(arguments[0]);
			case "__f64_to_i64_bits": haxe.io.FPHelper.doubleToI64(arguments[0]);
			case "__i64_to_f64_bits":
				var bits:haxe.Int64 = cast arguments[0];
				haxe.io.FPHelper.i64ToDouble(bits.low, bits.high);
			case "__int64_make": haxe.Int64.make(arguments[0], arguments[1]);
			case "__int64_of_int": haxe.Int64.ofInt(arguments[0]);
			case "__int64_ushr": haxe.Int64.ushr(cast arguments[0], Std.int(arguments[1]));
			case "__int64_xor": haxe.Int64.xor(cast arguments[0], cast arguments[1]);
			case "__int64_mul": haxe.Int64.mul(cast arguments[0], cast arguments[1]);
			case "__int64_div": haxe.Int64.div(cast arguments[0], cast arguments[1]);
			case "__int64_mod": haxe.Int64.mod(cast arguments[0], cast arguments[1]);
			case "__int64_and": haxe.Int64.and(cast arguments[0], cast arguments[1]);
			case "__int64_compare": haxe.Int64.compare(cast arguments[0], cast arguments[1]);
			case "__int64_to_int":
				var bits:haxe.Int64 = cast arguments[0];
				haxe.Int64.toInt(haxe.Int64.shr(haxe.Int64.shl(bits, 32), 32));
			case "__std_int_f64": Std.int(arguments[0]);
			case "__std_int_dynamic": Std.int(arguments[0]);
			case "__math_ceil": Std.int(Math.ceil(arguments[0]));
			case "__math_floor": Std.int(Math.floor(arguments[0]));
			case "__std_string": Std.string(arguments[0]);
			case "__dynamic_equal": dynamicEqual(arguments[0], arguments[1]);
			case "__reactive_hash":
				var source:InterpObject = cast arguments[0];
				if (reactiveHashes.exists(source)) reactiveHashes.get(source) else {
					var hash = reactiveHashState;
					hash ^= hash << 13;
					hash ^= hash >>> 17;
					hash ^= hash << 5;
					reactiveHashState = hash;
					reactiveHashes.set(source, hash);
					hash;
				}
			case "__reflect_is_object":
				arguments[0] != null
					&& !Std.isOfType(arguments[0], Bool)
					&& !Std.isOfType(arguments[0], Int)
					&& !Std.isOfType(arguments[0], Float)
					&& !Std.isOfType(arguments[0], String)
					&& !Reflect.isFunction(arguments[0]);
			default: throw 'IR interpreter cannot execute native "$name"';
		};
	}

	function dynamicEqual(left:Dynamic, right:Dynamic):Bool {
		if (isInt64(left) && isInt64(right))
			return haxe.Int64.compare(cast left, cast right) == 0;
		if (left == right)
			return true;
		if (Std.isOfType(left, InterpEnum) && Std.isOfType(right, InterpEnum)) {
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
			case Obj(name): var declaration = objectDeclaration(name);
				declaration != null && declaration.isValue;
			default: false;
		};

	function copyInlineValue(input:Dynamic, type:IrType):Dynamic {
		if (input == null)
			return null;
		return switch type {
			case Nullable(element): copyInlineValue(input, element);
			case Obj(name):
				var declaration = objectDeclaration(name);
				if (declaration == null || !declaration.isValue) input;
				else {
					var original = interpObject(input), copy = newObject(name);
					for (field in declaration.fields)
						copy.fields.set(field.name, copyInlineValue(original.fields.get(field.name), field.type));
					copy;
				}
			default: input;
		};
	}

	function initializeObjectFields(object:InterpObject, declaration:Null<compiler.ir.model.Ir.IrObject>):Void {
		if (declaration == null)
			return;
		if (declaration.base != null)
			initializeObjectFields(object, objectDeclaration(declaration.base));
		for (field in declaration.fields)
			object.fields.set(field.name, switch field.type {
				case Obj(name): var nested = objectDeclaration(name);
					nested != null && nested.isValue ? newObject(name) : null;
				default: defaultValue(field.type);
			});
	}

	function objectDeclaration(typeName:String):Null<compiler.ir.model.Ir.IrObject> {
		for (object in program.objects)
			if (object.name == typeName)
				return object;
		return null;
	}

	function objectIsOfType(input:Dynamic, target:String):Bool {
		if (!Std.isOfType(input, InterpObject))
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
		if (!Std.isOfType(input, InterpObject))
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

	/** Whether `input` is a 64-bit integer, which stock Haxe tests through the abstract's own function. */
	static function isInt64(input:Dynamic):Bool
		return #if haxeon input is haxe.Int64 #else haxe.Int64.isInt64(input) #end;

	/** Whether `input` is a Bytes object: haxe.io.Bytes is std.bytes.Bytes under Haxeon, a typedef that is not a runtime type. */
	static function isBytes(input:Dynamic):Bool
		return #if haxeon input is std.bytes.Bytes #else Std.isOfType(input, haxe.io.Bytes) #end;

	/** An `I32` read as unsigned, zero-extended, or an `I64` as it is. */
	static function unsignedWide(input:Dynamic, type:IrType):haxe.Int64
		return type == I32 ? haxe.Int64.make(0, (input:Int)) : (cast input:haxe.Int64);

	/** Unsigned 64-bit division from the signed one; a zero divisor gives 0, as the targets do. */
	static function unsignedDivision(a:haxe.Int64, b:haxe.Int64):{quotient:haxe.Int64, remainder:haxe.Int64} {
		if (b == 0)
			return {quotient: 0, remainder: 0};
		var quotient:haxe.Int64 = if (b < 0)(haxe.Int64.ucompare(a, b) >= 0 ? 1 : 0) else ((a >>> 1) / b) << 1;
		var remainder = a - quotient * b;
		if (haxe.Int64.ucompare(remainder, b) >= 0) {
			quotient += 1;
			remainder -= b;
		}
		return {quotient: quotient, remainder: remainder};
	}

	static function numericValue(input:Dynamic):Bool
		return input is Int || input is Float;

	function closureView(input:Dynamic, type:IrType):InterpClosure {
		if (!Std.isOfType(input, InterpClosure))
			throw "Cannot cast to a function";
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
			throw "Cannot cast function with a different arity";
		return new InterpClosure(source.target, source.receiver, type, source, source.nativeName);
	}

	function invokeClosure(closure:InterpClosure, args:Array<Dynamic>):Dynamic {
		if (closure.source == null) {
			if (closure.receiver != null)
				args.unshift(closure.receiver);
			if (closure.target == null)
				return executeNative(closure.nativeName, args);
			return execute(closure.target, args);
		}
		var source = closure.source;
		var sourceSignature = switch source.type {
			case Function(arguments, result): {arguments: arguments, result: result};
			default: throw "Invalid function type";
		};
		var targetSignature = switch closure.type {
			case Function(arguments, result): {arguments: arguments, result: result};
			default: throw "Invalid function type";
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
			case [Void, I64]: haxe.Int64.ofInt(0);
			case [Void, Bool]: false;
			case [Void, F32 | F64]: 0.0;
			case [Void, _]: null;
			case [I32, Bool]: input != 0;
			case [_, Dyn]: input;
			case [_, Array(element)]: checkArrayCast(input, element);
			case [_, Function(_, _)] if (input != null): closureView(input, to);
			case [_, I32] if (input != null && numericValue(input)): Std.int(input);
			case [_, F32] if (input != null
				&& numericValue(input)): haxe.io.FPHelper.i32ToFloat(haxe.io.FPHelper.floatToI32(input));
			case [_, F64] if (input != null && numericValue(input)): (input:Float);
			case [_, _] if (matchesArrayElement(input, to)): input;
			default: throw 'Cannot convert closure value from ${Std.string(from)} to ${Std.string(to)}';
		};
	}

	function checkArrayCast(input:Dynamic, element:IrType):Dynamic {
		if (input == null)
			return null;
		if (!Std.isOfType(input, InterpArray))
			throw "Cannot cast to Array";
		var array:InterpArray = cast input;
		if (Type.enumEq(element, Dyn) || IrVerifier.sameType(element, array.elementType))
			return array;
		if (!Type.enumEq(array.elementType, Dyn))
			throw "Array element type mismatch";
		for (item in array.values)
			if (!matchesArrayElement(item, element))
				throw "Array element type mismatch";
		array.elementType = element;
		return array;
	}

	function matchesArrayElement(input:Dynamic, type:IrType):Bool {
		if (input == null)
			return switch type {
				case Nullable(_) | Bytes | Array(_) | Enum(_) | Virtual(_) | Function(_, _) | Dyn: true;
				case Obj(name): var object = objectDeclaration(name);
					object == null || !object.isValue;
				default: false;
			};
		return switch type {
			case Nullable(element): matchesArrayElement(input, element);
			case Dyn: true;
			case I32: input is Int;
			case F64: (input is Float && !(input is Int));
			case Bool: input is Bool;
			case I64: isInt64(input);
			case Bytes: Std.isOfType(input, String);
			case ManagedBytes: isBytes(input);
			case Obj(name): objectIsOfType(input, name);
			case Virtual(name): objectImplements(input, name);
			case Enum(name): Std.isOfType(input, InterpEnum) && cast(input, InterpEnum).type == name;
			case Array(_): Std.isOfType(input, InterpArray);
			case Function(_, _): Std.isOfType(input, InterpClosure)
				&& IrVerifier.sameType(cast(input, InterpClosure).type, type);
			default: false;
		};
	}

	function classIdOf(object:Dynamic):Int {
		if (object == null)
			throw "IR interpreter: class id of null";
		var id = program.classIds.get((cast object:InterpObject).type);
		if (id == null)
			throw 'IR interpreter: class ${(cast object : InterpObject).type} has no class id';
		return id;
	}

	function objectField(object:Dynamic, name:String):Dynamic {
		var value:InterpObject = cast object;
		if (value == null)
			throw "IR interpreter field access on null";
		if (value.fields.exists(name))
			return value.fields.get(name);
		throw 'IR interpreter unknown field "$name"';
	}

	function setObjectField(object:Dynamic, name:String, input:Dynamic):Void {
		var value:InterpObject = cast object;
		if (value == null)
			throw "IR interpreter field write on null";
		var declaration = objectDeclaration(value.type);
		while (declaration != null) {
			var found = false;
			for (field in declaration.fields)
				if (field.name == name) {
					found = true;
					var scalar = IrFieldStorage.scalar(field),
						narrowInteger = switch field.type {
							case I32: true;
							case Nullable(I32) if (input != null):
								scalar = field.nullableScalarStorage;
								true;
							default: false;
						};
					if (narrowInteger && scalar != null && scalar.size > 0 && scalar.size < 4) {
						var shift = 32 - scalar.size * 8,
							truncated = Std.int(input) << shift;
						input = scalar.signed ? truncated >> shift : truncated >>> shift;
					} else if (field.type == F32)
						input = haxe.io.FPHelper.i32ToFloat(haxe.io.FPHelper.floatToI32(input));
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
				new InterpArray([for (_ in 0...Std.int(arguments[0])) null], Std.int(arguments[0]) + 8);
			case "index_of":
				interpArray(arguments[0]).values.indexOf(arguments[1]);
			case "copy":
				var source = interpArray(arguments[0]);
				new InterpArray(source.values.copy(), source.capacity, source.elementType);
			case "slice":
				var source = interpArray(arguments[0]),
					sliced = source.values.slice(Std.int(arguments[1]), Std.int(arguments[2]));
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
			default: throw 'IR interpreter cannot execute array operation "$operation"';
		};

	/** `value` as an array that keeps `element` holds it: an 8- or 16-bit integer wraps to its width and sign. */
	static function stored(element:IrType, value:Dynamic):Dynamic
		return switch element {
			case I8: (Std.int(value) << 24) >> 24;
			case U8: Std.int(value) & 0xFF;
			case I16: (Std.int(value) << 16) >> 16;
			case U16: Std.int(value) & 0xFFFF;
			default: value;
		};

	function arrayGet(array:Dynamic, index:Int):Dynamic {
		var value = interpArray(array);
		if (index < 0 || index >= value.values.length)
			throw 'IR interpreter array index $index is out of bounds';
		return value.values[index];
	}

	function arraySet(array:Dynamic, index:Int, input:Dynamic, initial:Dynamic):Void {
		var value = interpArray(array);
		if (index < 0)
			throw 'IR interpreter array index $index is out of bounds';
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
			throw "IR interpreter array access on null";
		return array;
	}

	function interpIterator(value:Dynamic):InterpIterator {
		var iterator:InterpIterator = cast value;
		if (iterator == null)
			throw "IR interpreter iterator access on null";
		return iterator;
	}

	function interpObject(value:Dynamic):InterpObject {
		var object:InterpObject = cast value;
		if (object == null)
			throw "IR interpreter object access on null";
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
		throw 'IR interpreter unknown method "$typeName.$name"';
	}

	static function defaultValue(type:compiler.ir.model.Ir.IrType):Dynamic
		return switch type {
			case I32, EnumTag(_), I8, U8, I16, U16, U32: 0;
			case I64, U64: haxe.Int64.ofInt(0);
			case Bool: false;
			case F32, F64: 0.0;
			default: null;
		};

	static function value(values:Map<Int, Dynamic>, value:IrValue):Dynamic {
		if (!values.exists(value.id))
			throw 'IR interpreter read of undefined value ${value.id}';
		return values.get(value.id);
	}

	static function outputOf(instruction:IrInstruction):Null<IrValue>
		return switch instruction {
			case Phi(output, _), ConstVoid(output), ConstInt(output, _), ConstFloat(output, _), ConstString(output, _),
				StaticDataAddress(output, _),
				PointerOffset(output, _, _), MemoryLoad(output, _, _, _), ConstBool(output, _), ConstNull(output),
				TypeValue(output, _), ToDyn(output, _),
				IntToFloat(output, _), IntToInt64(output, _), Int64ToInt(output, _), Int64ToFloat(output, _),
				FloatToInt(output, _), FloatToFloat(output, _),
				SafeCast(output, _), Catch(output),
				GlobalGet(output, _), TypeDescriptor(output, _), Add(output, _, _), Sub(output, _, _),
				Mul(output, _, _), Div(output, _, _),
				Mod(output, _, _), BitAnd(output, _, _),
				BitXor(output, _, _), BitOr(output, _, _), ShiftLeft(output, _, _), ShiftRight(output, _, _),
				UnsignedShiftRight(output, _, _),
				Less(output, _, _), LessEqual(output, _, _), Equal(output, _, _), Call(output, _, _),
				UnsignedLess(output, _, _), UnsignedLessEqual(output, _, _), UnsignedDiv(output, _, _),
				UnsignedMod(output, _, _), UnsignedToFloat(output, _),
				Intrinsic(output, _, _), CNativeCall(output, _, _),
				StaticClosure(output, _), InstanceClosure(output, _, _), CallClosure(output, _, _),
				ToVirtual(output, _), Upcast(output, _),
				ClassId(output, _), MethodCall(output, _, _, _, _), NewObject(output, _), ValueInit(output),
				FieldGet(output, _, _),
				ArrayGet(output, _, _), ArraySize(output, _), IteratorNew(output, _), IteratorHasNext(output, _),
				IteratorNext(output, _),
				MakeEnum(output, _, _, _), EnumIndex(output, _), EnumField(output, _, _, _): output;
			case BeginTry(_, _, _), EndTry(_, _), GlobalSet(_, _), FieldSet(_, _, _), ArraySet(_, _, _),
				MemoryStore(_, _, _): null;
		};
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

private class InterpScalarRef {
	public final values:Map<Int, Dynamic>;
	public final id:Int;

	public function new(values:Map<Int, Dynamic>, id:Int) {
		this.values = values;
		this.id = id;
	}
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
	public final type:compiler.ir.model.Ir.IrType;

	public function new(type:compiler.ir.model.Ir.IrType)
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

private class InterpStringMap {
	public final entries:Array<{key:Dynamic, value:Dynamic}> = [];
	public final elementType:IrType;

	public function new(elementType:IrType)
		this.elementType = elementType;

	public function find(key:Dynamic):Int {
		for (index in 0...entries.length)
			if (entries[index].key == key)
				return index;
		return -1;
	}
}

/** The interpreter reached an `Unreachable` terminator: a trap, as on the backends. */
class IrInterpreterTrap {
	public final message:String;

	public function new(message:String)
		this.message = message;

	public function toString():String
		return message;
}
