package compiler.ir.model;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction.IrDebugBinding;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;

/**
 * Imperative helper for constructing a single well-formed SSA function, whose rows it writes into the function's body as they
 * are made (`finish` makes the function, laid out in block order): no instructions are kept as objects.
 */
@:nullSafety(Strict)
class IrBuilder implements IrInstructionBuilder {
	public final arguments:Array<IrValue> = [];

	final rows = new IrBodyBuilder();

	/** The phi rows made, and their inputs, written at `finish`. */
	final phiRows:Array<Int> = [];

	final phiInputs:Array<Array<IrPhiInput>> = [];

	/** Where `finish` lays the body out, kept so that the builder's own columns stay as built. */
	var layout:Null<IrBodyBuilder> = null;

	var current:IrBlockId;
	var blockCount = 0;
	var nextValue:Int = 0;

	/** Where the rows of a builder come from, interned on first use. */
	static var builderPosition = -1;

	static function position():IrPosition {
		if (builderPosition < 0)
			builderPosition = IrPosition.generated("ir-builder").toInt();
		return IrPosition.ofInt(builderPosition);
	}

	public function new() {
		current = createBlock();
		rows.selectBlock(current.id);
	}

	public function argument(name:String, type:IrType):IrValue {
		var value = new IrValue(nextValue++, name, type);
		arguments.push(value);
		rows.addArgument(IrValueId.of(rows.value(value)));
		return value;
	}

	/**
	 * The function built so far: its body, with `debugBindings`; the arguments are the ones `argument` made, in order. The
	 * builder may go on, and each call makes a function of its own.
	 */
	public function finish(name:String, result:IrType, kind:IrFunctionKind, ?debugBindings:Array<IrDebugBinding>,
			inlineHint = false, retention:IrRetention = Reachable):IrFunction {
		for (index in 0...phiRows.length)
			rows.setPhiInputs(phiRows[index], phiInputs[index]);
		if (debugBindings != null)
			for (binding in debugBindings)
				rows.binding(binding);
		// Blocks are filled in any order: the body is laid out in block order, as an encoding of objects is.
		var built = rows.finish(name, kind, result, inlineHint, retention), into = layout;
		rows.truncateBindings(0);
		if (into == null)
			layout = into = new IrBodyBuilder();
		return IrFunction.ofOwnedBody(IrBodyBuilder.compact(built, into));
	}

	/**
	 * Appends `located` to `block`, or to the selected block: for a row the builder has no method for. It goes with the object
	 * instructions (IR_CORE_COLUMNS step 6).
	 */
	public function append(located:Located<IrInstruction>, ?block:IrBlockId):Void {
		if (block != null)
			rows.selectBlock(block.id);
		rows.instruction(located);
		rows.selectBlock(current.id);
	}

	/** Makes `out`, a value from `freshValue`, the length of `array`, in a row the compiler generated for `reason`. */
	public function setArraySize(out:IrValue, array:IrValue, reason:String):Void {
		if (isTerminated())
			throw new InternalError("Cannot emit after terminator");
		rows.instructionAt(ArraySize(out, array), IrPosition.generated(reason));
	}

	public function constInt(value:Int, type:IrType = I32):IrValue {
		var out = temporary(type);
		emit(ConstInt(out, value));
		return out;
	}

	public function intToInt64(value:IrValue):IrValue {
		var out = temporary(I64);
		emit(IntToInt64(out, value));
		return out;
	}

	public function int64ToInt(value:IrValue):IrValue {
		var out = temporary(I32);
		emit(Int64ToInt(out, value));
		return out;
	}

	public function int64ToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		emit(Int64ToFloat(out, value));
		return out;
	}

	public function constFloat(value:Float, type:IrType = F64):IrValue {
		var out = temporary(type);
		emit(ConstFloat(out, value));
		return out;
	}

	public function constString(value:String):IrValue {
		var out = temporary(Bytes);
		emit(ConstString(out, value));
		return out;
	}

	/** A phi of `inputs`, which the caller may still add to (a loop's back edge) until `finish`. */
	public function phi(type:IrType, inputs:Array<IrPhiInput>):IrValue {
		var out = temporary(type);
		if (isTerminated())
			throw new InternalError("Cannot emit after terminator");
		phiRows.push(rows.phiRow(out, position()));
		phiInputs.push(inputs);
		return out;
	}

	public function add(a:IrValue, b:IrValue):IrValue {
		var out = temporary(a.type);
		emit(Add(out, a, b));
		return out;
	}

	public function sub(a:IrValue, b:IrValue):IrValue {
		var out = temporary(a.type);
		emit(Sub(out, a, b));
		return out;
	}

	public function mul(a:IrValue, b:IrValue):IrValue {
		var out = temporary(a.type);
		emit(Mul(out, a, b));
		return out;
	}

	public function div(a:IrValue, b:IrValue):IrValue {
		var out = temporary(a.type);
		emit(Div(out, a, b));
		return out;
	}

	public function mod(a:IrValue, b:IrValue):IrValue {
		var out = temporary(a.type);
		emit(Mod(out, a, b));
		return out;
	}

	public function bitAnd(a:IrValue, b:IrValue):IrValue
		return bitwise(a, b, 0);

	public function bitXor(a:IrValue, b:IrValue):IrValue
		return bitwise(a, b, 1);

	public function bitOr(a:IrValue, b:IrValue):IrValue
		return bitwise(a, b, 2);

	public function shiftLeft(a:IrValue, b:IrValue):IrValue
		return shift(a, b, 0);

	public function shiftRight(a:IrValue, b:IrValue):IrValue
		return shift(a, b, 1);

	public function unsignedShiftRight(a:IrValue, b:IrValue):IrValue
		return shift(a, b, 2);

	function bitwise(a:IrValue, b:IrValue, operation:Int):IrValue {
		var out = temporary(a.type);
		emit(switch operation {
			case 0: BitAnd(out, a, b);
			case 1: BitXor(out, a, b);
			default: BitOr(out, a, b);
		});
		return out;
	}

	function shift(a:IrValue, b:IrValue, operation:Int):IrValue {
		var out = temporary(a.type);
		emit(switch operation {
			case 0: ShiftLeft(out, a, b);
			case 1: ShiftRight(out, a, b);
			default: UnsignedShiftRight(out, a, b);
		});
		return out;
	}

	public function less(a:IrValue, b:IrValue):IrValue
		return compare(a, b, 0);

	public function lessEqual(a:IrValue, b:IrValue):IrValue
		return compare(a, b, 1);

	public function equal(a:IrValue, b:IrValue):IrValue
		return compare(a, b, 2);

	function compare(a:IrValue, b:IrValue, op:Int):IrValue {
		var out = temporary(Bool);
		emit(switch op {
			case 0: Less(out, a, b);
			case 1: LessEqual(out, a, b);
			default: Equal(out, a, b);
		});
		return out;
	}

	public function call(name:String, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(Call(out, IrSymbol.of(name), args));
		return out;
	}

	public function intrinsic(operation:IrIntrinsic, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(Intrinsic(out, operation, args));
		return out;
	}

	public function methodCall(receiver:IrValue, name:String, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(MethodCall(out, receiver, name, args, false));
		return out;
	}

	public function cNativeCall(name:String, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(CNativeCall(out, name, args));
		return out;
	}

	public function staticClosure(name:String, type:IrType):IrValue {
		var out = temporary(type);
		emit(StaticClosure(out, IrSymbol.of(name)));
		return out;
	}

	public function callClosure(closure:IrValue, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(CallClosure(out, closure, args));
		return out;
	}

	public function instanceClosure(name:String, receiver:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(InstanceClosure(out, IrSymbol.of(name), receiver));
		return out;
	}

	public function toVirtual(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(ToVirtual(out, value));
		return out;
	}

	/** The dense class id of the object's class (`ClassId`), an I32. */
	public function classId(object:IrValue):IrValue {
		var out = temporary(I32);
		emit(ClassId(out, object));
		return out;
	}

	/** A class id typed as `type`, which the verifier must refuse unless it is an I32 (for tests). */
	public function classIdAs(object:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(ClassId(out, object));
		return out;
	}

	public function constVoid():IrValue {
		var out = temporary(Void);
		emit(ConstVoid(out));
		return out;
	}

	public function constBool(value:Bool):IrValue {
		var out = temporary(Bool);
		emit(ConstBool(out, value));
		return out;
	}

	public function constNull(type:IrType):IrValue {
		var out = temporary(type);
		emit(ConstNull(out));
		return out;
	}

	public function typeValue(type:IrType):IrValue {
		var out = temporary(TypeRef);
		emit(TypeValue(out, type));
		return out;
	}

	public function safeCast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(SafeCast(out, value));
		return out;
	}

	public function toDyn(value:IrValue, ?target:IrType):IrValue {
		var out = temporary(target == null ? Dyn : target);
		emit(ToDyn(out, value));
		return out;
	}

	public function valueInit(typeName:String):IrValue {
		var out = temporary(Obj(typeName));
		emit(ValueInit(out));
		return out;
	}

	public function newObject(typeName:String):IrValue {
		var out = temporary(Obj(typeName));
		emit(NewObject(out, typeName));
		return out;
	}

	public function fieldGet(object:IrValue, fieldName:String, type:IrType):IrValue {
		var out = temporary(type);
		emit(FieldGet(out, object, fieldName));
		return out;
	}

	public function arrayGet(array:IrValue, index:IrValue, element:IrType):IrValue {
		var out = temporary(element);
		emit(ArrayGet(out, array, index));
		return out;
	}

	public function fieldSet(object:IrValue, fieldName:String, value:IrValue):Void
		emit(FieldSet(object, fieldName, value));

	public function globalSet(name:String, value:IrValue):Void
		emit(GlobalSet(name, value));

	/** The runtime descriptor of `declaration` (`TypeDescriptor`). */
	public function typeDescriptor(declaration:String):IrValue {
		var out = temporary(Obj(compiler.core.StdlibNames.TYPE_DESCRIPTOR));
		emit(TypeDescriptor(out, declaration));
		return out;
	}

	public function createBlock():IrBlockId {
		var block = IrBlockId.of(blockCount++);
		rows.addBlock(block.id);
		return block;
	}

	public function select(block:IrBlockId):Void {
		current = block;
		rows.selectBlock(block.id);
	}

	public function terminate(value:IrTerminator):Void {
		if (isTerminated())
			throw new InternalError('IR block ${current.id} already has a terminator');
		rows.terminatorAt(value, position());
	}

	/** How many rows the selected block has so far, its terminator left out. */
	public function instructionCount():Int
		return rows.selectedInstructionCount();

	public function isTerminated():Bool
		return rows.selectedTerminated();

	public function currentBlock():IrBlockId
		return current;

	public function returnValue(value:IrValue):Void
		terminate(Return(value));

	public function throwValue(value:IrValue):Void
		terminate(Throw(value));

	/** Ends the block where control cannot arrive by construction; it is not an exception, so no Haxe code can catch it. */
	public function unreachable():Void
		terminate(Unreachable);

	public function jump(target:IrBlockId):Void
		terminate(Jump(target.id));

	public function branch(condition:IrValue, yes:IrBlockId, no:IrBlockId):Void
		terminate(Branch(condition, yes.id, no.id));

	/** A value of the function being built, which a later row defines (`setArraySize`). */
	public function freshValue(name:String, type:IrType):IrValue
		return new IrValue(nextValue++, name, type);

	function emit(instruction:IrInstruction):Void {
		if (isTerminated())
			throw new InternalError("Cannot emit after terminator");
		rows.instructionAt(instruction, position());
	}

	function temporary(type:IrType):IrValue
		return new IrValue(nextValue++, 'v$nextValue', type);
}
