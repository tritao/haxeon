package compiler.ir.gen;

import compiler.ir.model.IrInstructionBuilder;
import compiler.ir.model.IrSymbol;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrDebugBinding;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrValueId;
import compiler.ir.gen.IrSsaVariables;
import compiler.ir.gen.IrIteratorReplacement.IrIteratorStore;
import compiler.core.Source.SourceSpan;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.SourceOrigin;

/** Source-level identity and lexical range of a local the debugger shows. */
private typedef IrDebugLocal = {
	final identity:String;
	final name:String;
	final span:SourceSpan;
	final scopeEnd:Int;
}

/**
 * Builds a function's SSA blocks from code that reads and writes named locals, while tracking lexical trap scopes. Locals are read and written by name (`load`, `store`)
 * and never become instructions: `IrSsaVariables` gives each read the value that reaches it (`DIRECT_SSA.md`). A block
 * is sealed when it is selected, so every edge into it must exist by then; a block that gets edges later, such as a loop
 * header, is made with `createOpenBlock` and sealed by `seal` or when the function is finished.
 */
class IrLocalsBuilder implements IrInstructionBuilder {
	/** Expressions and statements share the lexical loop targets of this function. */
	@:allow(compiler.ir.gen.IrGenerator)
	final loopContexts:Array<IrLoopContext> = [];

	/** The function's rows, written as they are emitted (`IrSsaScratch.rows`); blocks are numbered in the order they are made. */
	final rows:IrBodyBuilder;

	var blockCount = 0;

	final debugLocals:Map<String, IrDebugLocal> = [];
	final variables:IrSsaVariables;
	final scratch:IrSsaScratch;

	/** Values stored to locals the debugger may show, by variable, bound when the function is finished. */
	final storedVariables:Array<Int> = [];
	final storedValues:Array<IrValue> = [];

	/** Stores of iterators, for `IrIteratorReplacement`. */
	final iteratorStores:Array<IrIteratorStore> = [];

	final argumentVariables:Map<Int, Bool> = [];

	var current:IrBlockId;


	var activeTraps:Array<{id:Int, preserveExceptionStack:Bool}> = [];

	var internalNames = 0;

	/**
	 * A fresh name for a local the generator adds, `$kind:n`, numbered within the function: a name made from a source offset
	 * would change the function's IR whenever text above it moved.
	 */
	public function internalName(kind:String):String
		return '$' + kind + ':' + internalNames++;
	var provenance:SourceProvenance = SourceProvenance.generated("cfg-builder");

	/** The program's objects: a nullable scalar field they store split is read and written as its flag and payload. */
	final objects:Null<Map<String, IrObject>>;

	public function new(scratch:IrSsaScratch, ?localTypes:Map<String, IrType>, ?objects:Map<String, IrObject>) {
		this.scratch = scratch;
		this.objects = objects;
		variables = new IrSsaVariables(scratch, localTypes);
		rows = scratch.rows;
		rows.reset();
		rows.undefinedOperands = true;
		current = createBlock();
		select(current);
	}

	/** A block whose predecessors all exist by the time it is selected. */
	public function createBlock():IrBlockId
		return addBlock(true);

	/**
	 * A block that can get predecessors after it is selected: a loop header, a continue target, a do-while body, a case
	 * body shared by several arms. Any block whose predecessors are not all known when it is selected must be made here
	 * and passed to `seal` once its last edge is in; a missed one is an internal error when the late edge is added.
	 */
	public function createOpenBlock():IrBlockId
		return addBlock(false);

	function addBlock(sealed:Bool):IrBlockId {
		var id = blockCount++;
		rows.addBlock(id);
		variables.addBlock(id, sealed);
		return IrBlockId.of(id);
	}

	/** Every edge into `block`, made by `createOpenBlock`, now exists; no edge into it may be added after this. */
	public function seal(block:IrBlockId):Void
		variables.seal(block.id);

	public function select(block:IrBlockId):Void {
		current = block;
		rows.selectBlock(block.id);
		variables.select(block.id);
	}

	public function currentBlock():IrBlockId
		return current;

	/** A function input, defined at entry. Arguments are declared before anything is emitted. */
	public function argument(name:String, type:IrType):IrValue {
		var value = new IrValue(variables.nextValue++, name, type), variable = variables.variable(name, type);
		rows.addArgument(IrValueId.of(rows.value(value)));
		variables.write(variable, 0, value);
		argumentVariables.set(variable, true);
		noteStore(variable, value);
		return value;
	}

	public function debugLocal(identity:String, span:SourceSpan, scopeEnd:Int):Void {
		if (debugLocals.exists(identity))
			return;
		var name = compiler.ir.gen.DebugNames.sourceLocal(identity);
		if (name == null)
			return;
		debugLocals.set(identity, {
			identity: identity,
			name: name,
			span: span,
			scopeEnd: scopeEnd
		});
	}

	/** Select the source context inherited by subsequently emitted operations. */
	public function at(span:SourceSpan):Void
		provenance = userProvenance(span);

	/** Select an explicit compiler-generated context, optionally anchored in source. */
	public function generated(reason:String, ?anchor:SourceSpan):Void
		provenance = SourceProvenance.generated(reason, anchor);

	/** Mark what is emitted until `restoreSource` as generated for `reason`, keeping the current source location. */
	public function beginGenerated(reason:String):SourceProvenance {
		var previous = provenance;
		provenance = new SourceProvenance(previous.location, CompilerGenerated(reason));
		return previous;
	}

	/** Enter a nested source context and return the token needed to restore it. */
	public function enterSource(span:SourceSpan):SourceProvenance {
		var previous = provenance;
		provenance = userProvenance(span);
		return previous;
	}

	/** `SourceProvenance.user(span)`, or the current provenance when it already names that place: nested syntax often shares a span. */
	function userProvenance(span:SourceSpan):SourceProvenance {
		var current = provenance, location = current.location;
		if (location != null && span.generatedReason == null && location.isAt(span))
			switch current.origin {
				case UserSource:
					return current;
				case CompilerGenerated(_):
			}
		return SourceProvenance.user(span);
	}

	/** Restore a context returned by {@link enterSource}. */
	public function restoreSource(previous:SourceProvenance):Void
		provenance = previous;

	public function isTerminated():Bool
		return rows.selectedTerminated();

	public function jump(target:IrBlockId):Void
		terminate(Jump(target.id));

	/** Attach a forward edge after both branch bodies have been lowered. */
	public function jumpFrom(source:IrBlockId, target:IrBlockId):Void {
		if (rows.terminated(source.id))
			throw new InternalError('IR block ${source.id} already has a terminator');
		// Anchored where the source block's last row is, or here when it has none.
		var last = rows.lastRow(source.id);
		rows.selectBlock(source.id);
		rows.terminatorAt(Jump(target.id),
			(last < 0 ? IrPosition.of(provenance) : rows.rowPosition(last)).asGenerated("structured-join"));
		rows.selectBlock(current.id);
		variables.addEdge(source.id, target.id);
	}

	public function branch(condition:IrValue, yes:IrBlockId, no:IrBlockId):Void
		terminate(Branch(condition, yes.id, no.id));

	/** A dense multiway branch on the Int `value`: to `targets[value]`, or to `otherwise` for any other value. */
	public function switchOn(value:IrValue, targets:Array<IrBlockId>, otherwise:IrBlockId):Void
		terminate(Switch(value, [for (target in targets) target.id], otherwise.id));

	public function returnValue(value:IrValue):Void
		terminate(Return(value));

	public function returnVoid():Void {
		var out = temporary(Void);
		emit(ConstVoid(out));
		terminate(Return(out));
	}

	public function constVoid():IrValue {
		var out = temporary(Void);
		emit(ConstVoid(out));
		return out;
	}

	public function throwValue(value:IrValue):Void
		terminate(Throw(value));

	public function rethrowValue(value:IrValue):Void
		terminate(Rethrow(value));

	/** Seal a block that is unreachable from the function entry. */
	public function markUnreachable():Void {
		if (isTerminated())
			return;
		generated("unreachable-block");
		throwValue(toDyn(constString("Reached compiler-generated unreachable block")));
	}

	public function beginTry(catchBlock:IrBlockId, afterBlock:IrBlockId, preserveExceptionStack:Bool = false):Void {
		emit(BeginTry(catchBlock.id, afterBlock.id, preserveExceptionStack));
		// The handler sees the locals as they are here: the protected body starts a block of its own.
		variables.addEdge(current.id, catchBlock.id);
		activeTraps.push({id: catchBlock.id, preserveExceptionStack: preserveExceptionStack});
		// Handler state belongs to trap entry, never to definitions after a call
		// that can throw. Keep the protected body in a separate basic block.
		var protectedBody = createBlock();
		jump(protectedBody);
		select(protectedBody);
	}

	public function endTry():Void {
		var trap = activeTraps.pop();
		if (trap == null)
			throw new InternalError("No active try block");
		emit(EndTry(trap.id, trap.preserveExceptionStack));
	}

	/** Forget a trap after all paths in the current block have terminated. */
	public function discardTry():Void {
		if (activeTraps.length == 0)
			throw new InternalError("No active try block");
		activeTraps.pop();
	}

	/** Close traps on a terminating path without changing the lexical stack. */
	public function closeTrapsForExit():Void
		closeTrapsToDepth(0);

	public function trapDepth():Int
		return activeTraps.length;

	/** Close traps opened inside a destination scope without mutating lexical state. */
	public function closeTrapsToDepth(depth:Int):Void {
		closeTrapsBetween(activeTraps.length, depth);
	}

	/** Close a portion of the lexical trap stack on a single exit edge. */
	public function closeTrapsBetween(from:Int, depth:Int):Void {
		if (depth < 0 || depth > from || from > activeTraps.length)
			throw new InternalError('Invalid trap depth $depth');
		var index = from;
		while (index > depth) {
			index--;
			var trap = activeTraps[index];
			emit(EndTry(trap.id, trap.preserveExceptionStack));
		}
	}

	public function catchValue():IrValue {
		var out = temporary(Dyn);
		emit(Catch(out));
		return out;
	}

	public function safeCast(value:IrValue, type:IrType):IrValue {
		// `Void` is the unit type: a value read as one, such as an erased `T` at `Void`, is the unit value.
		if (type.match(Void))
			return constVoid();
		var out = temporary(type);
		emit(SafeCast(out, value));
		return out;
	}

	public function intToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		emit(IntToFloat(out, value));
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

	public function unsignedToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		emit(UnsignedToFloat(out, value));
		return out;
	}

	public function int64ToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		emit(Int64ToFloat(out, value));
		return out;
	}

	public function floatToInt(value:IrValue):IrValue {
		var out = temporary(I32);
		emit(FloatToInt(out, value));
		return out;
	}

	public function floatToFloat(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(FloatToFloat(out, value));
		return out;
	}

	public function typeValue(type:IrType):IrValue {
		var out = temporary(TypeRef);
		emit(TypeValue(out, type));
		return out;
	}

	/** The value of local `name` here. */
	public function load(name:String, type:IrType):IrValue {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		return variables.read(variables.variable(name, type), current.id);
	}

	/** Makes `value` the value of local `name` from here on. */
	public function store(name:String, value:IrValue):Void {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		var variable = variables.variable(name, value.type);
		variables.write(variable, current.id, value);
		noteStore(variable, value);
		switch value.type {
			case Iterator(_):
				iteratorStores.push({
					variable: variable,
					value: value,
					block: current.id,
					after: rows.lastRow(current.id)
				});
			default:
		}
	}

	/** Stores to locals the debugger may show are bound once the function is finished, when all such locals are known. */
	function noteStore(variable:Int, value:IrValue):Void {
		while (shown.length <= variable)
			shown.push(0);
		var known = shown[variable];
		if (known == 0) {
			known = compiler.ir.gen.DebugNames.sourceLocal(variables.variableName(variable)) == null ? 2 : 1;
			shown[variable] = known;
		}
		if (known == 1) {
			storedVariables.push(variable);
			storedValues.push(value);
		}
	}

	/** Per variable: 0 not asked yet, 1 a name the debugger may show, 2 one it never shows. */
	final shown:Array<Int> = [];

	/**
	 * The function: what is still open sealed, the phis placed, the rows of blocks no path reaches dropped, and its values the
	 * ones its rows name. The debug bindings are the stores and phis of the locals declared with `debugLocal`. The arguments are
	 * the ones `argument` made, in order.
	 */
	public function finish(name:String, result:IrType, kind:IrFunctionKind, inlineHint = false,
			retention:IrRetention = Reachable):IrFunction {
		variables.sealAll();
		var body = rows.finish(name, kind, result, inlineHint, retention);
		var replaced = IrIteratorReplacement.run(body, rows, variables, iteratorStores,
			variable -> argumentVariables.exists(variable));
		var bindings:Array<IrDebugBinding> = [];
		for (index in 0...storedVariables.length)
			if (replaced.indexOf(storedVariables[index]) < 0)
				bind(bindings, storedVariables[index], variables.find(storedValues[index]));
		variables.finish(body, (variable, value) -> bind(bindings, variable, value));
		return IrFunction.ofOwnedBody(IrBodyBuilder.compactReferenced(body, bindings, scratch.layout));
	}

	function bind(bindings:Array<IrDebugBinding>, variable:Int, value:IrValue):Void {
		var local = debugLocals.get(variables.variableName(variable));
		if (local != null && value.id >= 0) {
			var file = local.span.file, anchor = file.anchorAt(local.span.start), offset = file.anchorOffset(anchor);
			bindings.push({
				identity: local.identity,
				name: local.name,
				value: value,
				anchor: file.anchorId(anchor),
				scopeStart: local.span.start - offset,
				scopeEnd: local.scopeEnd - offset
			});
		}
	}

	public function globalGet(name:String, type:IrType):IrValue {
		var out = temporary(type);
		emit(GlobalGet(out, name));
		return out;
	}

	/** The runtime descriptor of `declaration` (`TypeDescriptor`). */
	public function typeDescriptor(declaration:String):IrValue {
		var out = temporary(Obj(compiler.core.StdlibNames.TYPE_DESCRIPTOR));
		emit(TypeDescriptor(out, declaration));
		return out;
	}

	public function globalSet(name:String, value:IrValue):Void
		emit(GlobalSet(name, value));

	public function constInt(value:Int, type:IrType = I32):IrValue {
		var out = temporary(type);
		emit(ConstInt(out, value));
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

	public function staticDataAddress(bytes:Array<Int>):IrValue {
		var out = temporary(I32);
		emit(StaticDataAddress(out, bytes));
		return out;
	}

	public function pointerOffset(pointer:IrValue, byteOffset:IrValue):IrValue {
		var out = temporary(RawPtr);
		emit(PointerOffset(out, pointer, byteOffset));
		return out;
	}

	public function memoryLoad(pointer:IrValue, type:IrType, size:Int, signed:Bool):IrValue {
		var out = temporary(type);
		emit(MemoryLoad(out, pointer, size, signed));
		return out;
	}

	public function memoryStore(pointer:IrValue, value:IrValue, size:Int):Void
		emit(MemoryStore(pointer, value, size));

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

	/** Boxes the value. `target` is `Dyn` by default, or `Nullable` of the value's own type to keep the primitive on record. */
	public function toDyn(value:IrValue, ?target:IrType):IrValue {
		if ((switch (value.type) {
			case Dyn: true;
			default: false;
		}) && target == null)
			return value;
		// `Void` is the unit type, whose one value is null where a type parameter is erased to `Dynamic`.
		if (value.type.match(Void))
			return constNull(target == null ? Dyn : target);
		var out = temporary(target == null ? Dyn : target);
		emit(ToDyn(out, value));
		return out;
	}

	public function add(a, b):IrValue
		return binary(a, b, 0);

	public function sub(a, b):IrValue
		return binary(a, b, 1);

	public function mul(a, b):IrValue
		return binary(a, b, 2);

	public function div(a, b):IrValue
		return binary(a, b, 3);

	public function mod(a, b):IrValue
		return binary(a, b, 7);

	public function bitAnd(a, b):IrValue
		return binary(a, b, 8);

	public function bitXor(a, b):IrValue
		return binary(a, b, 9);

	public function bitOr(a, b):IrValue
		return binary(a, b, 10);

	public function shiftLeft(a, b):IrValue
		return binary(a, b, 11);

	public function shiftRight(a, b):IrValue
		return binary(a, b, 12);

	public function unsignedShiftRight(a, b):IrValue
		return binary(a, b, 13);

	public function less(a, b):IrValue
		return binary(a, b, 4, Bool);

	public function lessEqual(a, b):IrValue
		return binary(a, b, 5, Bool);

	public function equal(a:IrValue, b:IrValue):IrValue
		return binary(a, b, 6, Bool);

	public function unsignedLess(a, b):IrValue
		return binary(a, b, 14, Bool);

	public function unsignedLessEqual(a, b):IrValue
		return binary(a, b, 15, Bool);

	public function unsignedDiv(a, b):IrValue
		return binary(a, b, 16);

	public function unsignedMod(a, b):IrValue
		return binary(a, b, 17);

	public function call(name:String, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(Call(out, IrSymbol.of(name), withoutUnits(args)));
		return out;
	}

	/** A `Void` parameter takes no argument (`VoidArguments`), so the unit values passed for one are left out of a call. */
	static function withoutUnits(args:Array<IrValue>):Array<IrValue> {
		for (arg in args)
			if (arg.type.match(Void))
				return [for (kept in args) if (!kept.type.match(Void)) kept];
		return args;
	}

	public function cNativeCall(name:String, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(CNativeCall(out, name, args));
		return out;
	}

	public function intrinsic(operation:IrIntrinsic, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(Intrinsic(out, operation, args));
		return out;
	}

	public function staticClosure(name:String, type:IrType):IrValue {
		var out = temporary(type);
		emit(StaticClosure(out, IrSymbol.of(name)));
		return out;
	}

	public function callClosure(closure:IrValue, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		emit(CallClosure(out, closure, withoutUnits(args)));
		return out;
	}

	public function toVirtual(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(ToVirtual(out, value));
		return out;
	}

	public function upcast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(Upcast(out, value));
		return out;
	}

	public function methodCall(object:IrValue, methodName:String, args:Array<IrValue>, result:IrType,
			terminalReceiver:Bool = false):IrValue {
		var out = temporary(result);
		emit(MethodCall(out, object, methodName, withoutUnits(args), terminalReceiver));
		return out;
	}

	public function instanceClosure(name:String, receiver:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(InstanceClosure(out, IrSymbol.of(name), receiver));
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
		var scalar = splitScalar(object, fieldName, type);
		if (scalar != null)
			return IrNullableScalarFlow.readSplit(this, object, fieldName, scalar);
		var out = temporary(type);
		emit(FieldGet(out, object, fieldName));
		return out;
	}

	public function fieldSet(object:IrValue, fieldName:String, value:IrValue):Void {
		var scalar = splitScalar(object, fieldName, value.type);
		if (scalar == null)
			emit(FieldSet(object, fieldName, value));
		else
			IrNullableScalarFlow.writeSplit(this, object, fieldName, scalar, value);
	}

	/**
	 * The scalar of the field `fieldName` of `object` when its class stores it split (ADR 0023), or null. An access carries its
	 * field's declared type (the verifier holds it to it), so only one of a nullable scalar type is looked up.
	 */
	function splitScalar(object:IrValue, fieldName:String, type:IrType):Null<IrType> {
		var known = objects;
		if (known == null || IrNullableScalarFlow.inner(type) == null)
			return null;
		return switch object.type {
			case Obj(owner): IrNullableScalarFlow.splitScalar(known, owner, fieldName);
			default: null;
		};
	}

	public function arrayGet(array:IrValue, index:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		emit(ArrayGet(out, array, index));
		return out;
	}

	public function arraySet(array:IrValue, index:IrValue, value:IrValue):Void
		emit(ArraySet(array, index, value));

	public function arraySize(array:IrValue):IrValue {
		var out = temporary(I32);
		emit(ArraySize(out, array));
		return out;
	}

	public function iteratorNew(array:IrValue):IrValue {
		var element = switch array.type {
			case Array(element): element;
			default: throw new InternalError("Iterator creation requires an Array value");
		};
		var out = temporary(Iterator(element));
		emit(IteratorNew(out, array));
		return out;
	}

	public function iteratorHasNext(iterator:IrValue):IrValue {
		var out = temporary(Bool);
		emit(IteratorHasNext(out, iterator));
		return out;
	}

	public function iteratorNext(iterator:IrValue, elementType:IrType):IrValue {
		var out = temporary(elementType);
		emit(IteratorNext(out, iterator));
		return out;
	}

	public function makeEnum(typeName:String, constructor:Int, arguments:Array<IrValue>):IrValue {
		var out = temporary(Enum(typeName));
		emit(MakeEnum(out, typeName, constructor, arguments));
		return out;
	}

	public function enumIndex(value:IrValue):IrValue {
		var out = temporary(I32);
		emit(EnumIndex(out, value));
		return out;
	}

	public function enumField(value:IrValue, constructor:Int, field:Int, type:IrType):IrValue {
		var out = temporary(type);
		emit(EnumField(out, value, constructor, field));
		return out;
	}

	function binary(a:IrValue, b:IrValue, kind:Int, ?type:IrType):IrValue {
		var out = temporary(type == null ? a.type : type);
		emit(switch kind {
			case 0: Add(out, a, b);
			case 1: Sub(out, a, b);
			case 2: Mul(out, a, b);
			case 3: Div(out, a, b);
			case 7: Mod(out, a, b);
			case 8: BitAnd(out, a, b);
			case 9: BitXor(out, a, b);
			case 10: BitOr(out, a, b);
			case 11: ShiftLeft(out, a, b);
			case 12: ShiftRight(out, a, b);
			case 13: UnsignedShiftRight(out, a, b);
			case 14: UnsignedLess(out, a, b);
			case 15: UnsignedLessEqual(out, a, b);
			case 16: UnsignedDiv(out, a, b);
			case 17: UnsignedMod(out, a, b);
			case 4: Less(out, a, b);
			case 5: LessEqual(out, a, b);
			default: Equal(out, a, b);
		});
		return out;
	}

	function temporary(type:IrType):IrValue {
		var id = variables.nextValue++;
		return new IrValue(id, scratch.valueName(id), type);
	}

	function emit(value:IrInstruction):Void {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		rows.instructionAt(value, IrPosition.of(provenance));
	}

	function terminate(value:IrTerminator):Void {
		if (isTerminated())
			throw new InternalError('IR block ${current.id} already has a terminator');
		rows.terminatorAt(value, IrPosition.of(provenance));
		switch value {
			case Jump(target):
				variables.addEdge(current.id, target);
			case Branch(_, yes, no):
				variables.addEdge(current.id, yes);
				variables.addEdge(current.id, no);
			case Switch(_, targets, otherwise):
				for (target in targets)
					variables.addEdge(current.id, target);
				variables.addEdge(current.id, otherwise);
			case Return(_), Throw(_), Rethrow(_), Unreachable:
		}
	}
}
