package compiler.ir.model;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction.IrDebugBinding;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;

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
	@:processWide("an id in the process-wide position table, which only fills: every thread interns the same one")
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
	 * The body's row writers, with block `block` selected: for a row the builder has no method for, or one a test makes on
	 * purpose (an output made beforehand, another position). The builder's own rows still go to its selected block.
	 */
	public function rowsIn(block:IrBlockId):IrBodyBuilder {
		rows.selectBlock(block.id);
		return rows;
	}

	/** Makes `out`, a value from `freshValue`, the length of `array`, in a row the compiler generated for `reason`. */
	public function setArraySize(out:IrValue, array:IrValue, reason:String):Void {
		writable().unary(IrOpcode.ArraySize, out, array, IrPosition.generated(reason));
	}

	public function constInt(value:Int, type:IrType = I32):IrValue
		return plain(IrOpcode.ConstInt, type, value);

	/** The 64-bit constant whose high and low 32 bits are `high` and `low`. */
	public function constInt64(high:Int, low:Int):IrValue {
		var out = temporary(I64);
		writable().constInt64(out, high, low, position());
		return out;
	}

	public function intToInt64(value:IrValue):IrValue
		return unary(IrOpcode.IntToInt64, I64, value);

	public function int64ToInt(value:IrValue):IrValue
		return unary(IrOpcode.Int64ToInt, I32, value);

	public function int64ToFloat(value:IrValue):IrValue
		return unary(IrOpcode.Int64ToFloat, F64, value);

	public function constFloat(value:Float, type:IrType = F64):IrValue {
		var out = temporary(type);
		writable().constFloat(out, value, position());
		return out;
	}

	public function constString(value:String):IrValue {
		var out = temporary(Bytes);
		writable().constString(out, value, position());
		return out;
	}

	/** A phi of `inputs`, which the caller may still add to (a loop's back edge) until `finish`. */
	public function phi(type:IrType, inputs:Array<IrPhiInput>):IrValue {
		var out = temporary(type);
		phiRows.push(writable().phiRow(out, position()));
		phiInputs.push(inputs);
		return out;
	}

	public function add(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Add, a.type, a, b);

	public function sub(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Sub, a.type, a, b);

	public function mul(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Mul, a.type, a, b);

	public function div(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Div, a.type, a, b);

	public function mod(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Mod, a.type, a, b);

	public function bitAnd(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.BitAnd, a.type, a, b);

	public function bitXor(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.BitXor, a.type, a, b);

	public function bitOr(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.BitOr, a.type, a, b);

	public function shiftLeft(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.ShiftLeft, a.type, a, b);

	public function shiftRight(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.ShiftRight, a.type, a, b);

	public function unsignedShiftRight(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.UnsignedShiftRight, a.type, a, b);

	public function less(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Less, Bool, a, b);

	public function lessEqual(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.LessEqual, Bool, a, b);

	public function equal(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Equal, Bool, a, b);

	/**
	 * A call of `name`, declared to return `result`. A call's value, as a method's and a closure's, is held in the result's
	 * compute type: a sized result names its width only where it is declared (ADR 0024 step 6).
	 */
	public function call(name:String, args:haxe.ds.ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var body = writable();
		return callSymbol(body.symbolId(name), args, result);
	}

	/** `call` with a pre-interned `IrSymbol` id, avoiding string hashing and map lookup. */
	public function callSymbol(symbolId:Int, args:haxe.ds.ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(IrTypeTools.valueType(result));
		writable().call(IrOpcode.Call, out, null, args, symbolId, position());
		return out;
	}

	public function intrinsic(operation:IrIntrinsic, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		writable().intrinsic(out, operation, args, position());
		return out;
	}

	/** A call of method `name` on `receiver`; a `terminal` one dispatches to no override. */
	public function methodCall(receiver:IrValue, name:String, args:haxe.ds.ReadOnlyArray<IrValue>, result:IrType,
			terminal = false):IrValue {
		receiver = recordOf(receiver);
		var out = temporary(IrTypeTools.valueType(result));
		writable().methodCall(out, receiver, name, args, terminal, position());
		return out;
	}

	/** `methodCall` with a pre-interned `IrSymbol` id. */
	public function methodCallSymbol(receiver:IrValue, symbolId:Int, args:haxe.ds.ReadOnlyArray<IrValue>,
			result:IrType, terminal = false):IrValue {
		receiver = recordOf(receiver);
		var out = temporary(IrTypeTools.valueType(result));
		writable().methodCallSymbol(out, receiver, symbolId, args, terminal, position());
		return out;
	}

	public function cNativeCall(name:String, args:haxe.ds.ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var body = writable();
		var out = temporary(result);
		body.call(IrOpcode.CNativeCall, out, null, args, body.symbolId(name), position());
		return out;
	}

	public function staticClosure(name:String, type:IrType):IrValue
		return plain(IrOpcode.StaticClosure, type, writable().symbolId(name));

	/** `staticClosure` with a pre-interned `IrSymbol` id. */
	public function staticClosureSymbol(symbolId:Int, type:IrType):IrValue
		return plain(IrOpcode.StaticClosure, type, symbolId);

	public function callClosure(closure:IrValue, args:haxe.ds.ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(IrTypeTools.valueType(result));
		writable().call(IrOpcode.CallClosure, out, closure, args, 0, position());
		return out;
	}

	public function instanceClosure(name:String, receiver:IrValue, type:IrType):IrValue {
		var body = writable();
		return instanceClosureSymbol(body.symbolId(name), receiver, type);
	}

	/** `instanceClosure` with a pre-interned `IrSymbol` id. */
	public function instanceClosureSymbol(symbolId:Int, receiver:IrValue, type:IrType):IrValue {
		receiver = recordOf(receiver);
		var out = temporary(type);
		writable().unaryAux(IrOpcode.InstanceClosure, out, receiver, symbolId, position());
		return out;
	}

	public function toVirtual(value:IrValue, type:IrType):IrValue
		return unary(IrOpcode.ToVirtual, type, value);

	public function upcast(value:IrValue, type:IrType):IrValue
		return unary(IrOpcode.Upcast, type, value);

	/** The dense class id of the object's class (`ClassId`), an I32. */
	public function classId(object:IrValue):IrValue
		return unary(IrOpcode.ClassId, I32, object);

	/** A class id typed as `type`, which the verifier must refuse unless it is an I32 (for tests). */
	public function classIdAs(object:IrValue, type:IrType):IrValue
		return unary(IrOpcode.ClassId, type, object);

	/** `value` as an object of exactly class `type` (`ExactCast`), where a dominating exact-class test proves it. */
	public function exactCast(value:IrValue, type:IrType):IrValue
		return unary(IrOpcode.ExactCast, type, value);

	/** Whether `object` is a plain object whose class is exactly `type` (`ExactTypeTest`). */
	public function exactTypeTest(object:IrValue, type:IrType):IrValue
		return binary(IrOpcode.ExactTypeTest, Bool, object, typeValue(type));

	public function constVoid():IrValue
		return plain(IrOpcode.ConstVoid, Void, 0);

	public function constBool(value:Bool):IrValue
		return plain(IrOpcode.ConstBool, Bool, value ? 1 : 0);

	public function constNull(type:IrType):IrValue
		return plain(IrOpcode.ConstNull, type, 0);

	public function typeValue(type:IrType):IrValue
		return plain(IrOpcode.TypeValue, TypeRef, IrTypeIds.id(type));

	public function safeCast(value:IrValue, type:IrType):IrValue
		return unary(IrOpcode.SafeCast, type, value);

	/**
	 * A `SafeCast` of a `Dyn` the typer proved to be of reference type `type` (`TypedParameterSource.proven`): its auxiliary field
	 * is `PROVEN_CAST`. A target whose reference casts change nothing at run time (HashLink) emits it unchecked; one whose casts
	 * the module's validity needs (a Wasm GC `ref.cast`) keeps the check.
	 */
	public function provenCast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.SafeCast, out, value, PROVEN_CAST, position());
		return out;
	}

	/** The auxiliary field of a `SafeCast` the typer proved (`provenCast`); 0 on any other. */
	public static inline final PROVEN_CAST = 1;

	public function toDyn(value:IrValue, ?target:IrType):IrValue
		return unary(IrOpcode.ToDyn, target == null ? Dyn : target, value);

	public function valueInit(typeName:String):IrValue
		return plain(IrOpcode.ValueInit, Obj(typeName), 0);

	public function newObject(typeName:String):IrValue
		return plain(IrOpcode.NewObject, Obj(typeName), writable().symbolId(typeName));

	public function fieldGet(object:IrValue, fieldName:String, type:IrType):IrValue {
		var body = writable();
		return fieldGetSymbol(object, body.symbolId(fieldName), type);
	}

	/** `fieldGet` with a pre-interned `IrSymbol` id. */
	public function fieldGetSymbol(object:IrValue, symbolId:Int, type:IrType):IrValue {
		object = recordOf(object);
		var out = temporary(type);
		writable().unaryAux(IrOpcode.FieldGet, out, object, symbolId, position());
		return out;
	}

	public function arrayGet(array:IrValue, index:IrValue, element:IrType):IrValue
		return binary(IrOpcode.ArrayGet, element, array, index);

	public function arraySize(array:IrValue):IrValue
		return unary(IrOpcode.ArraySize, I32, array);

	public function arraySet(array:IrValue, index:IrValue, value:IrValue):Void
		writable().store(IrOpcode.ArraySet, [array, index, value], 0, position());

	/** An iterator over `array`, of `type` (an `Iterator` of its element). */
	public function iteratorNew(array:IrValue, type:IrType):IrValue
		return unary(IrOpcode.IteratorNew, type, array);

	public function iteratorHasNext(iterator:IrValue):IrValue
		return unary(IrOpcode.IteratorHasNext, Bool, iterator);

	public function iteratorNext(iterator:IrValue, element:IrType):IrValue
		return unary(IrOpcode.IteratorNext, element, iterator);

	public function fieldSet(object:IrValue, fieldName:String, value:IrValue):Void {
		var body = writable();
		body.store(IrOpcode.FieldSet, [recordOf(object), value], body.symbolId(fieldName), position());
	}

	/** `fieldSet` with a pre-interned `IrSymbol` id. */
	public function fieldSetSymbol(object:IrValue, symbolId:Int, value:IrValue):Void
		writable().store(IrOpcode.FieldSet, [recordOf(object), value], symbolId, position());

	/**
	 * The object whose field or method an access names. A structure value's fields are accessed only by its own rows
	 * (`StructureGet`, `StructureSet`), which `IrStructureAccess` expands; a pass works on the records it reaches.
	 */
	function recordOf(object:IrValue):IrValue
		return switch object.type {
			case Structure(name): throw new InternalError('A pass accessed the structure value of shape $name directly');
			default: object;
		};

	public function globalGet(name:String, type:IrType):IrValue
		return plain(IrOpcode.GlobalGet, type, writable().symbolId(name));

	/** `globalGet` with a pre-interned `IrSymbol` id. */
	public function globalGetSymbol(symbolId:Int, type:IrType):IrValue
		return plain(IrOpcode.GlobalGet, type, symbolId);

	public function globalSet(name:String, value:IrValue):Void {
		var body = writable();
		body.store(IrOpcode.GlobalSet, [value], body.symbolId(name), position());
	}

	/** `globalSet` with a pre-interned `IrSymbol` id. */
	public function globalSetSymbol(symbolId:Int, value:IrValue):Void
		writable().store(IrOpcode.GlobalSet, [value], symbolId, position());

	/** The runtime descriptor of `declaration` (`TypeDescriptor`). */
	public function typeDescriptor(declaration:String):IrValue
		return plain(IrOpcode.TypeDescriptor, Obj(compiler.core.StdlibNames.TYPE_DESCRIPTOR),
			writable().symbolId(declaration));

	/** Case `constructor` of enum `name`, of `arguments`. */
	public function makeEnum(name:String, constructor:Int, arguments:haxe.ds.ReadOnlyArray<IrValue>):IrValue {
		var out = temporary(Enum(name));
		writable().makeEnum(out, name, constructor, arguments, position());
		return out;
	}

	/** The case index of `value`, an enum. */
	public function enumIndex(value:IrValue):IrValue
		return unary(IrOpcode.EnumIndex, I32, value);

	/** Argument `field` of `value`, which must be case `constructor`, of `type`. */
	public function enumField(value:IrValue, constructor:Int, field:Int, type:IrType):IrValue {
		var out = temporary(type);
		writable().enumField(out, value, constructor, field, position());
		return out;
	}

	/** Enters a try region whose handler is `handler`, continuing at `after`; `preserve` keeps the caught stack. */
	public function beginTry(handler:IrBlockId, after:IrBlockId, preserve = false):Void
		writable().beginTry(handler.id, after.id, preserve, position());

	public function endTry(handler:IrBlockId, preserve = false):Void
		writable().endTry(handler.id, preserve, position());

	/** The caught value, the first row of a handler. */
	public function caught(type:IrType = Dyn):IrValue
		return plain(IrOpcode.Catch, type, 0);

	public function createBlock():IrBlockId {
		var block = IrBlockId.of(blockCount++);
		rows.addBlock(block.id);
		return block;
	}

	public function select(block:IrBlockId):Void {
		current = block;
		rows.selectBlock(block.id);
	}

	/** How many rows the selected block has so far, its terminator left out. */
	public function instructionCount():Int {
		rows.selectBlock(current.id);
		return rows.selectedInstructionCount();
	}

	public function isTerminated():Bool {
		rows.selectBlock(current.id);
		return rows.selectedTerminated();
	}

	public function currentBlock():IrBlockId
		return current;

	public function returnValue(value:IrValue):Void
		terminating().store(IrOpcode.Return, [value], 0, position());

	public function throwValue(value:IrValue):Void
		terminating().store(IrOpcode.Throw, [value], 0, position());

	/** Throws `value` again, keeping the stack it was caught with. */
	public function rethrow(value:IrValue):Void
		terminating().store(IrOpcode.Rethrow, [value], 0, position());

	/** Ends the block where control cannot arrive by construction; it is not an exception, so no Haxe code can catch it. */
	public function unreachable():Void
		terminating().row(IrOpcode.Unreachable, -1, 0, position());

	public function jump(target:IrBlockId):Void
		terminating().jump(target.id, position());

	public function branch(condition:IrValue, yes:IrBlockId, no:IrBlockId):Void
		terminating().branch(condition, yes.id, no.id, position());

	/** Goes to `targets[value]`, or to `otherwise` for a value outside them. */
	public function switchOn(value:IrValue, targets:Array<IrBlockId>, otherwise:IrBlockId):Void
		terminating().switchOn(value, [for (target in targets) target.id], otherwise.id, position());

	/** A value of the function being built, which a later row defines (`setArraySize`). */
	public function freshValue(name:String, type:IrType):IrValue
		return new IrValue(nextValue++, name, type);

	function plain(opcode:IrOpcode, type:IrType, aux:Int):IrValue {
		var out = temporary(type);
		writable().plain(opcode, out, aux, position());
		return out;
	}

	function unary(opcode:IrOpcode, type:IrType, input:IrValue):IrValue {
		var out = temporary(type);
		writable().unary(opcode, out, input, position());
		return out;
	}

	function binary(opcode:IrOpcode, type:IrType, left:IrValue, right:IrValue):IrValue {
		var out = temporary(type);
		writable().binary(opcode, out, left, right, position());
		return out;
	}

	/** The rows, the builder's block selected, which must not be terminated yet. */
	function writable():IrBodyBuilder {
		rows.selectBlock(current.id);
		if (rows.selectedTerminated())
			throw new InternalError("Cannot emit after terminator");
		return rows;
	}

	function terminating():IrBodyBuilder {
		rows.selectBlock(current.id);
		if (rows.selectedTerminated())
			throw new InternalError('IR block ${current.id} already has a terminator');
		return rows;
	}

	function temporary(type:IrType):IrValue
		return new IrValue(nextValue++, "", type);
}
