package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ir.gen.IrIteratorReplacement.IrIteratorStore;
import compiler.ir.gen.IrSsaVariables;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrDebugBinding;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrInstructionBuilder;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.types.TypedAst.TypedLocal;
import haxe.ds.ReadOnlyArray;

/** Source-level identity and lexical range of a local the debugger shows. */
private typedef IrDebugLocal = {
	final identity:String;
	final name:String;
	final span:SourceSpan;
	final scopeEnd:Int;
}

/**
 * Builds a function's SSA blocks from code that reads and writes locals, while tracking lexical trap scopes. A local is
 * read and written by its `TypedLocal` (`load`, `store`), the one object that stands for it in the function, and never
 * becomes an instruction: `IrSsaVariables` gives each read the value that reaches it (`DIRECT_SSA.md`). A block
 * is sealed when it is selected, so every edge into it must exist by then; a block that gets edges later, such as a loop
 * header, is made with `createOpenBlock` and sealed by `seal` or when the function is finished.
 */
class IrLocalsBuilder implements IrInstructionBuilder {
	/** Expressions and statements share the lexical loop targets of this function. */
	@:allow(compiler.ir.gen)
	final loopContexts:Array<IrLoopContext>;

	/** The declared type of each local of the function, which the generator fills as it declares them. */
	public final localTypes:IrLocalTypes;

	/** The function's rows, written as they are emitted (`IrBuilderScratch.rows`); blocks are numbered in the order they are made. */
	final rows:IrBodyBuilder;

	var blockCount = 0;

	final variables:IrSsaVariables;
	final scratch:IrBuilderScratch;

	var current:IrBlockId;

	var internalNames = 0;

	/**
	 * A fresh local the generator adds, spelt `$kind:n`, numbered within the function: a name made from a source offset
	 * would change the function's IR whenever text above it moved.
	 */
	public function internalLocal(kind:String):TypedLocal
		return new TypedLocal('$' + kind + ':' + internalNames++);
	/**
	 * The position of what is emitted next (`here`) once `entered` is interned: a syntax node entered records its span, and its
	 * position is interned when a row is emitted under it, so a node that emits none costs nothing.
	 */
	var position:IrPosition;

	var entered:Null<SourceSpan> = null;
	var enteredFile:Null<compiler.core.Source.SourceFile> = null;
	var enteredStart = 0;
	var enteredEnd = 0;

	/** The program's objects: a nullable scalar field they store split is read and written as its flag and payload. */
	final objects:Null<Map<String, IrObject>>;

	public function new(scratch:IrBuilderScratch, ?objects:Map<String, IrObject>) {
		this.scratch = scratch;
		this.objects = objects;
		this.position = scratch.defaultPosition;
		loopContexts = scratch.loopContexts;
		localTypes = scratch.localTypes;
		variables = new IrSsaVariables(scratch);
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
	public function argument(local:TypedLocal, type:IrType):IrValue {
		var value = new IrValue(variables.nextValue++, local.text, type), variable = variables.variable(local, type);
		rows.addArgument(IrValueId.of(rows.value(value)));
		variables.write(variable, 0, value);
		var isArgument = scratch.argumentVariables;
		while (isArgument.length <= variable)
			isArgument.push(false);
		isArgument[variable] = true;
		noteStore(variable, value);
		return value;
	}

	/** Records `local` for the debugger, named as the source names it, from `span` to `scopeEnd`; a generated local is not. */
	public function debugLocal(local:TypedLocal, span:SourceSpan, scopeEnd:Int):Void {
		var identity = local.text;
		if (scratch.debugLocals.exists(identity))
			return;
		var name = local.sourceName ?? compiler.ir.gen.DebugNames.sourceLocal(identity);
		if (name == null)
			return;
		scratch.debugLocals.set(identity, {
			identity: identity,
			name: name,
			span: span,
			scopeEnd: scopeEnd
		});
	}

	/** Same as `debugLocal`, avoiding `SourceSpan` allocation when `local` is already recorded or generated. */
	public function debugLocalCoords(local:TypedLocal, file:compiler.core.Source.SourceFile, start:Int, end:Int,
			scopeEnd:Int):Void {
		var identity = local.text;
		if (scratch.debugLocals.exists(identity))
			return;
		var name = local.sourceName ?? compiler.ir.gen.DebugNames.sourceLocal(identity);
		if (name == null)
			return;
		scratch.debugLocals.set(identity, {
			identity: identity,
			name: name,
			span: new SourceSpan(file, start, end),
			scopeEnd: scopeEnd
		});
	}

	/** Select the source context inherited by subsequently emitted operations. */
	public function at(span:SourceSpan):Void {
		entered = span;
		enteredFile = null;
	}

	/** Same as `at`, without allocating a `SourceSpan`. */
	public function atCoords(file:compiler.core.Source.SourceFile, start:Int, end:Int):Void {
		entered = null;
		enteredFile = file;
		enteredStart = start;
		enteredEnd = end;
	}

	/** Select an explicit compiler-generated context, optionally anchored in source. */
	public function generated(reason:String, ?anchor:SourceSpan):Void {
		entered = null;
		enteredFile = null;
		position = IrPosition.generatedAt(reason, anchor);
	}

	/** Mark what is emitted until `restoreSource` as generated for `reason`, keeping the current source location. */
	public function beginGenerated(reason:String):IrPosition {
		var previous = here();
		position = previous.asGenerated(reason);
		return previous;
	}

	/** Enter a nested source context and return the token needed to restore it. */
	public function enterSource(span:SourceSpan):IrPosition {
		var previous = here();
		entered = span;
		enteredFile = null;
		return previous;
	}

	/** Same as `enterSource`, without allocating a `SourceSpan`. */
	public function enterSourceCoords(file:compiler.core.Source.SourceFile, start:Int, end:Int):IrPosition {
		var previous = here();
		entered = null;
		enteredFile = file;
		enteredStart = start;
		enteredEnd = end;
		return previous;
	}

	/** Restore a context returned by {@link enterSource}. */
	public function restoreSource(previous:IrPosition):Void {
		entered = null;
		enteredFile = null;
		position = previous;
	}

	public function isTerminated():Bool
		return rows.selectedTerminated();

	public function jump(target:IrBlockId):Void {
		terminating().jump(target.id, here());
		variables.addEdge(current.id, target.id);
	}

	/** Attach a forward edge after both branch bodies have been lowered. */
	public function jumpFrom(source:IrBlockId, target:IrBlockId):Void {
		if (rows.terminated(source.id))
			throw new InternalError('IR block ${source.id} already has a terminator');
		// Anchored where the source block's last row is, or here when it has none.
		var last = rows.lastRow(source.id);
		rows.selectBlock(source.id);
		rows.jump(target.id, (last < 0 ? here() : rows.rowPosition(last)).asGenerated("structured-join"));
		rows.selectBlock(current.id);
		variables.addEdge(source.id, target.id);
	}

	public function branch(condition:IrValue, yes:IrBlockId, no:IrBlockId):Void {
		terminating().branch(condition, yes.id, no.id, here());
		variables.addEdge(current.id, yes.id);
		variables.addEdge(current.id, no.id);
	}

	/** A dense multiway branch on the Int `value`: to `targets[value]`, or to `otherwise` for any other value. */
	public function switchOn(value:IrValue, targets:Array<IrBlockId>, otherwise:IrBlockId):Void {
		terminating().switchOn(value, [for (target in targets) target.id], otherwise.id, here());
		for (target in targets)
			variables.addEdge(current.id, target.id);
		variables.addEdge(current.id, otherwise.id);
	}

	public function returnValue(value:IrValue):Void
		terminating().store(IrOpcode.Return, [value], 0, here());

	public function returnVoid():Void {
		var out = temporary(Void);
		writable().plain(IrOpcode.ConstVoid, out, 0, here());
		terminating().store(IrOpcode.Return, [out], 0, here());
	}

	public function constVoid():IrValue {
		var out = temporary(Void);
		writable().plain(IrOpcode.ConstVoid, out, 0, here());
		return out;
	}

	public function throwValue(value:IrValue):Void
		terminating().store(IrOpcode.Throw, [value], 0, here());

	public function rethrowValue(value:IrValue):Void
		terminating().store(IrOpcode.Rethrow, [value], 0, here());

	/** Seal a block that is unreachable from the function entry. */
	public function markUnreachable():Void {
		if (isTerminated())
			return;
		generated("unreachable-block");
		throwValue(toDyn(constString("Reached compiler-generated unreachable block")));
	}

	public function beginTry(catchBlock:IrBlockId, afterBlock:IrBlockId, preserveExceptionStack:Bool = false):Void {
		writable().beginTry(catchBlock.id, afterBlock.id, preserveExceptionStack, here());
		// The handler sees the locals as they are here: the protected body starts a block of its own.
		variables.addEdge(current.id, catchBlock.id);
		scratch.trapBlocks.push(catchBlock.id);
		scratch.trapPreserves.push(preserveExceptionStack);
		// Handler state belongs to trap entry, never to definitions after a call
		// that can throw. Keep the protected body in a separate basic block.
		var protectedBody = createBlock();
		jump(protectedBody);
		select(protectedBody);
	}

	public function endTry():Void {
		var top = scratch.trapBlocks.length - 1;
		if (top < 0)
			throw new InternalError("No active try block");
		writable().endTry(scratch.trapBlocks[top], scratch.trapPreserves[top], here());
		scratch.trapBlocks.truncate(top);
		scratch.trapPreserves.truncate(top);
	}

	/** Forget a trap after all paths in the current block have terminated. */
	public function discardTry():Void {
		if (scratch.trapBlocks.length == 0)
			throw new InternalError("No active try block");
		scratch.trapBlocks.pop();
		scratch.trapPreserves.pop();
	}

	/** Close traps on a terminating path without changing the lexical stack. */
	public function closeTrapsForExit():Void
		closeTrapsToDepth(0);

	public function trapDepth():Int
		return scratch.trapBlocks.length;

	/** Close traps opened inside a destination scope without mutating lexical state. */
	public function closeTrapsToDepth(depth:Int):Void {
		closeTrapsBetween(scratch.trapBlocks.length, depth);
	}

	/** Close a portion of the lexical trap stack on a single exit edge. */
	public function closeTrapsBetween(from:Int, depth:Int):Void {
		if (depth < 0 || depth > from || from > scratch.trapBlocks.length)
			throw new InternalError('Invalid trap depth $depth');
		var index = from;
		while (index > depth) {
			index--;
			writable().endTry(scratch.trapBlocks[index], scratch.trapPreserves[index], here());
		}
	}

	public function catchValue():IrValue {
		var out = temporary(Dyn);
		writable().plain(IrOpcode.Catch, out, 0, here());
		return out;
	}

	/** A `SafeCast` the typer proved, as `IrBuilder.provenCast` makes it. */
	public function provenCast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.SafeCast, out, value, compiler.ir.model.IrBuilder.PROVEN_CAST, here());
		return out;
	}

	public function safeCast(value:IrValue, type:IrType):IrValue {
		// `Void` is the unit type: a value read as one, such as an erased `T` at `Void`, is the unit value.
		if (type.match(Void))
			return constVoid();
		var out = temporary(type);
		writable().unary(IrOpcode.SafeCast, out, value, here());
		return out;
	}

	public function intToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		writable().unary(IrOpcode.IntToFloat, out, value, here());
		return out;
	}

	public function intToInt64(value:IrValue):IrValue {
		var out = temporary(I64);
		writable().unary(IrOpcode.IntToInt64, out, value, here());
		return out;
	}

	public function int64ToInt(value:IrValue):IrValue {
		var out = temporary(I32);
		writable().unary(IrOpcode.Int64ToInt, out, value, here());
		return out;
	}

	public function unsignedToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		writable().unary(IrOpcode.UnsignedToFloat, out, value, here());
		return out;
	}

	public function int64ToFloat(value:IrValue):IrValue {
		var out = temporary(F64);
		writable().unary(IrOpcode.Int64ToFloat, out, value, here());
		return out;
	}

	public function floatToInt(value:IrValue):IrValue {
		var out = temporary(I32);
		writable().unary(IrOpcode.FloatToInt, out, value, here());
		return out;
	}

	public function floatToFloat(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unary(IrOpcode.FloatToFloat, out, value, here());
		return out;
	}

	public function typeValue(type:IrType):IrValue {
		var out = temporary(TypeRef);
		writable().plain(IrOpcode.TypeValue, out, rows.typeId(type), here());
		return out;
	}

	/** The value of `local` here. */
	public function load(local:TypedLocal, type:IrType):IrValue {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		return variables.read(variables.variable(local, type), current.id);
	}

	/** Makes `value` the value of `local` from here on. */
	public function store(local:TypedLocal, value:IrValue):Void {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		var variable = variables.variable(local, value.type);
		variables.write(variable, current.id, value);
		noteStore(variable, value);
		switch value.type {
			case Iterator(_):
				scratch.iteratorStores.push({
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
		var shown = scratch.shown;
		while (shown.length <= variable)
			shown.push(0);
		var known = shown[variable];
		if (known == 0) {
			known = compiler.ir.gen.DebugNames.hasSourceLocal(variables.variableName(variable)) ? 1 : 2;
			shown[variable] = known;
		}
		if (known == 1) {
			scratch.storedVariables.push(variable);
			scratch.storedValues.push(value);
		}
	}

	/**
	 * The function: what is still open sealed, the phis placed, the rows of blocks no path reaches dropped, and its values the
	 * ones its rows name. The debug bindings are the stores and phis of the locals declared with `debugLocal`. The arguments are
	 * the ones `argument` made, in order.
	 */
	public function finish(name:String, result:IrType, kind:IrFunctionKind, inlineHint = false,
			retention:IrRetention = Reachable):IrFunction {
		variables.sealAll();
		// The draft is the rows' own storage, edited in place; compacting copies out what the function keeps.
		var body = rows.draft(name, kind, result, inlineHint, retention);
		var isArgument = scratch.argumentVariables;
		var replaced = IrIteratorReplacement.run(body, rows, variables, scratch.iteratorStores,
			variable -> variable < isArgument.length && isArgument[variable]);
		var bindings:Array<IrDebugBinding> = [],
			storedVariables = scratch.storedVariables,
			storedValues = scratch.storedValues;
		for (index in 0...storedVariables.length)
			if (replaced.indexOf(storedVariables[index]) < 0)
				bind(bindings, storedVariables[index], variables.find(storedValues[index]));
		variables.finish(body, (variable, value) -> bind(bindings, variable, value));
		return IrFunction.ofOwnedBody(IrBodyBuilder.compactReferenced(body, bindings, scratch.layout));
	}

	function bind(bindings:Array<IrDebugBinding>, variable:Int, value:IrValue):Void {
		var local = scratch.debugLocals.get(variables.variableName(variable));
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
		writable().plain(IrOpcode.GlobalGet, out, rows.symbolId(name), here());
		return out;
	}

	/** The runtime descriptor of `declaration` (`TypeDescriptor`). */
	public function typeDescriptor(declaration:String):IrValue {
		var out = temporary(Obj(compiler.core.StdlibNames.TYPE_DESCRIPTOR));
		writable().plain(IrOpcode.TypeDescriptor, out, rows.symbolId(declaration), here());
		return out;
	}

	public function globalSet(name:String, value:IrValue):Void
		writable().store(IrOpcode.GlobalSet, [value], rows.symbolId(name), here());

	public function constInt(value:Int, type:IrType = I32):IrValue {
		var out = temporary(type);
		writable().plain(IrOpcode.ConstInt, out, value, here());
		return out;
	}

	/** The 64-bit constant whose high and low 32 bits are `high` and `low`. */
	public function constInt64(high:Int, low:Int):IrValue {
		var out = temporary(I64);
		writable().constInt64(out, high, low, here());
		return out;
	}

	public function constFloat(value:Float, type:IrType = F64):IrValue {
		var out = temporary(type);
		writable().constFloat(out, value, here());
		return out;
	}

	public function constString(value:String):IrValue {
		var out = temporary(Bytes);
		writable().constString(out, value, here());
		return out;
	}

	public function staticDataAddress(bytes:Array<Int>):IrValue {
		var out = temporary(I32);
		writable().staticDataAddress(out, bytes, here());
		return out;
	}

	public function pointerOffset(pointer:IrValue, byteOffset:IrValue):IrValue {
		var out = temporary(RawPtr);
		writable().binary(IrOpcode.PointerOffset, out, pointer, byteOffset, here());
		return out;
	}

	public function memoryLoad(pointer:IrValue, type:IrType, size:Int, signed:Bool):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.MemoryLoad, out, pointer, (size) << 1 | ((signed) ? 1 : 0), here());
		return out;
	}

	/** Element `index`, of `size` bytes, of span `span` (`IrOpcode.SpanGet`). */
	public function spanGet(span:IrValue, index:IrValue, type:IrType, size:Int, signed:Bool):IrValue {
		var out = temporary(type);
		writable().operation(IrOpcode.SpanGet, out, [span, index], size << 1 | (signed ? 1 : 0), here());
		return out;
	}

	public function memoryStore(pointer:IrValue, value:IrValue, size:Int):Void
		writable().store(IrOpcode.MemoryStore, [pointer, value], size, here());

	public function constBool(value:Bool):IrValue {
		var out = temporary(Bool);
		writable().plain(IrOpcode.ConstBool, out, value ? 1 : 0, here());
		return out;
	}

	public function constNull(type:IrType):IrValue {
		var out = temporary(type);
		writable().plain(IrOpcode.ConstNull, out, 0, here());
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
		writable().unary(IrOpcode.ToDyn, out, value, here());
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

	public function bitAnd(a:IrValue, b:IrValue):IrValue
		return binary(a, b, 8);

	public function bitXor(a, b):IrValue
		return binary(a, b, 9);

	public function bitOr(a, b):IrValue
		return binary(a, b, 10);

	public function shiftLeft(a, b):IrValue
		return binary(a, b, 11);

	public function shiftRight(a, b):IrValue
		return binary(a, b, 12);

	public function unsignedShiftRight(a:IrValue, b:IrValue):IrValue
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

	/** As `IrBuilder.call`: a call's value is held in its result's compute type. */
	public function call(name:String, args:ReadOnlyArray<IrValue>, result:IrType):IrValue {
		return callSymbol(rows.symbolId(name), args, result);
	}

	/** `call` with a pre-interned `IrSymbol` id, avoiding string hashing and map lookup. */
	public function callSymbol(symbolId:Int, args:ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(compiler.ir.model.IrTypeTools.valueType(result));
		writable().call(IrOpcode.Call, out, null, withoutUnits(args), symbolId, here());
		return out;
	}

	/** A `Void` parameter takes no argument (`VoidArguments`), so the unit values passed for one are left out of a call. */
	static function withoutUnits(args:ReadOnlyArray<IrValue>):ReadOnlyArray<IrValue> {
		for (arg in args)
			if (arg.type.match(Void))
				return [for (kept in args) if (!kept.type.match(Void)) kept];
		return args;
	}

	public function cNativeCall(name:String, args:ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		writable().call(IrOpcode.CNativeCall, out, null, args, rows.symbolId(name), here());
		return out;
	}

	public function intrinsic(operation:IrIntrinsic, args:Array<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		writable().intrinsic(out, operation, args, here());
		return out;
	}

	public function staticClosure(name:String, type:IrType):IrValue {
		var out = temporary(type);
		writable().plain(IrOpcode.StaticClosure, out, rows.symbolId(name), here());
		return out;
	}

	public function callClosure(closure:IrValue, args:ReadOnlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(compiler.ir.model.IrTypeTools.valueType(result));
		writable().call(IrOpcode.CallClosure, out, closure, withoutUnits(args), 0, here());
		return out;
	}

	/** A method of a structure's record is called only on the record itself (its printer), never on a structure value. */
	function requireNotStructure(object:IrValue, what:String):Void
		switch object.type {
			case Structure(shape): throw new InternalError('$what on the structure value of shape $shape');
			default:
		}

	public function toVirtual(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unary(IrOpcode.ToVirtual, out, value, here());
		return out;
	}

	public function upcast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unary(IrOpcode.Upcast, out, value, here());
		return out;
	}

	public function methodCall(object:IrValue, methodName:String, args:ReadOnlyArray<IrValue>, result:IrType,
			terminalReceiver:Bool = false):IrValue {
		requireNotStructure(object, 'The method call $methodName');
		var out = temporary(compiler.ir.model.IrTypeTools.valueType(result));
		writable().methodCall(out, object, methodName, withoutUnits(args), terminalReceiver, here());
		return out;
	}

	public function instanceClosure(name:String, receiver:IrValue, type:IrType):IrValue {
		requireNotStructure(receiver, 'The method closure $name');
		var out = temporary(type);
		writable().unaryAux(IrOpcode.InstanceClosure, out, receiver, rows.symbolId(name), here());
		return out;
	}

	public function valueInit(typeName:String):IrValue {
		var out = temporary(Obj(typeName));
		writable().plain(IrOpcode.ValueInit, out, 0, here());
		return out;
	}

	public function newObject(typeName:String):IrValue {
		var out = temporary(Obj(typeName));
		writable().plain(IrOpcode.NewObject, out, rows.symbolId(typeName), here());
		return out;
	}

	/** A field of `object`; of a structure value, one `StructureGet` row (`IrStructureAccess`). */
	public function fieldGet(object:IrValue, fieldName:String, type:IrType):IrValue {
		var scalar = splitScalar(object, fieldName, type);
		if (scalar != null)
			return IrNullableScalarFlow.readSplit(this, object, fieldName, scalar);
		var out = temporary(type);
		if (isStructure(object)) {
			var rows = writable();
			rows.unaryAux(IrOpcode.StructureGet, out, object,
				rows.symbolIdPair(rows.symbolId(fieldName),
				rows.symbolId(IrStructureAccess.helperName(false, type))),
				here());
		} else
			writable().unaryAux(IrOpcode.FieldGet, out, object, rows.symbolId(fieldName), here());
		return out;
	}

	/** A store into a field of `object`; of a structure value, one `StructureSet` row, as `fieldGet`. */
	public function fieldSet(object:IrValue, fieldName:String, value:IrValue):Void {
		var scalar = splitScalar(object, fieldName, value.type);
		if (scalar != null)
			IrNullableScalarFlow.writeSplit(this, object, fieldName, scalar, value);
		else if (isStructure(object)) {
			var rows = writable();
			rows.store(IrOpcode.StructureSet, [object, value],
				rows.symbolIdPair(rows.symbolId(fieldName),
				rows.symbolId(IrStructureAccess.helperName(true, value.type))),
				here());
		} else
			writable().store(IrOpcode.FieldSet, [object, value], rows.symbolId(fieldName), here());
	}

	static inline function isStructure(value:IrValue):Bool
		return value.type.match(Structure(_));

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

	public function arrayGet(array:IrValue, index:IrValue, type:IrType, storageAux = 0):IrValue {
		var out = temporary(type);
		writable().binary(IrOpcode.ArrayGet, out, array, index, here(),
			storageAux != 0 && IrTypeTools.mayViewOtherStorage(array.type) ? storageAux : 0);
		return out;
	}

	/**
	 * Stores `value` at `index`; `ownStorage` for an array the function has just made, which the row records where an array
	 * of its type may be a view of other storage (`IrBody.OWN_STORAGE`), or `storageAux` for `IrBody.SHARED_REFERENCE_STORAGE`.
	 */
	public function arraySet(array:IrValue, index:IrValue, value:IrValue, ownStorage = false, storageAux = 0):Void {
		var aux = ownStorage ? IrBody.OWN_STORAGE : storageAux;
		writable().store(IrOpcode.ArraySet, [array, index, value],
			aux != 0 && IrTypeTools.mayViewOtherStorage(array.type) ? aux : 0, here());
	}

	public function arraySize(array:IrValue):IrValue {
		var out = temporary(I32);
		writable().unary(IrOpcode.ArraySize, out, array, here());
		return out;
	}

	public function iteratorNew(array:IrValue):IrValue {
		var element = switch array.type {
			case Array(element): element;
			default: throw new InternalError("Iterator creation requires an Array value");
		};
		var out = temporary(Iterator(element));
		writable().unary(IrOpcode.IteratorNew, out, array, here());
		return out;
	}

	public function iteratorHasNext(iterator:IrValue):IrValue {
		var out = temporary(Bool);
		writable().unary(IrOpcode.IteratorHasNext, out, iterator, here());
		return out;
	}

	public function iteratorNext(iterator:IrValue, elementType:IrType):IrValue {
		var out = temporary(elementType);
		writable().unary(IrOpcode.IteratorNext, out, iterator, here());
		return out;
	}

	public function makeEnum(typeName:String, constructor:Int, arguments:ReadOnlyArray<IrValue>):IrValue {
		var out = temporary(Enum(typeName));
		writable().makeEnum(out, typeName, constructor, arguments, here());
		return out;
	}

	public function enumIndex(value:IrValue):IrValue {
		var out = temporary(I32);
		writable().unary(IrOpcode.EnumIndex, out, value, here());
		return out;
	}

	public function enumField(value:IrValue, constructor:Int, field:Int, type:IrType):IrValue {
		var out = temporary(type);
		writable().enumField(out, value, constructor, field, here());
		return out;
	}

	function binary(a:IrValue, b:IrValue, kind:Int, ?type:IrType):IrValue {
		var out = temporary(type == null ? a.type : type);
		writable().binary(switch kind {
			case 0: IrOpcode.Add;
			case 1: IrOpcode.Sub;
			case 2: IrOpcode.Mul;
			case 3: IrOpcode.Div;
			case 7: IrOpcode.Mod;
			case 8: IrOpcode.BitAnd;
			case 9: IrOpcode.BitXor;
			case 10: IrOpcode.BitOr;
			case 11: IrOpcode.ShiftLeft;
			case 12: IrOpcode.ShiftRight;
			case 13: IrOpcode.UnsignedShiftRight;
			case 14: IrOpcode.UnsignedLess;
			case 15: IrOpcode.UnsignedLessEqual;
			case 16: IrOpcode.UnsignedDiv;
			case 17: IrOpcode.UnsignedMod;
			case 4: IrOpcode.Less;
			case 5: IrOpcode.LessEqual;
			default: IrOpcode.Equal;
		}, out, a, b, here());
		return out;
	}

	function temporary(type:IrType):IrValue {
		var id = variables.nextValue++;
		return new IrValue(id, "", type);
	}

	/**
	 * Where the rows being made come from: the entered node's position, or the last one's when the node shares its span (nested
	 * syntax often does).
	 */
	function here():IrPosition {
		var span = entered;
		if (span != null) {
			entered = null;
			var last = position;
			position = last.isAt(span) ? last : IrPosition.ofSpan(span);
		} else {
			var file = enteredFile;
			if (file != null) {
				enteredFile = null;
				var last = position;
				position = last.isAtCoords(file, enteredStart, enteredEnd) ? last : IrPosition.ofCoords(file,
					enteredStart, enteredEnd);
			}
		}
		return position;
	}

	/** The rows, for one more row of the current block, which must not be terminated yet. */
	function writable():IrBodyBuilder {
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		return rows;
	}

	/** The rows, for the current block's terminator. */
	function terminating():IrBodyBuilder {
		if (isTerminated())
			throw new InternalError('IR block ${current.id} already has a terminator');
		return rows;
	}
}

/**
 * The working storage of building one function, `IrLocalsBuilder`'s and its `IrSsaVariables`', kept from one function to the
 * next so building a function allocates its output and little else. One function is built at a time per scratch: making a
 * builder empties it.
 */
class IrBuilderScratch {
	/** The declared type of each local, which a phi of it takes; a local not in it has the type it was first used with. */
	public final localTypes:IrLocalTypes = new IrLocalTypes();

	/** The lexical loop targets of the function, innermost last. */
	public final loopContexts:Array<IrLoopContext> = [];

	/** The open traps, innermost last: each one's handler block and whether it keeps the exception stack. */
	public final trapBlocks:Array<Int> = [];

	public final trapPreserves:Array<Bool> = [];

	/** The locals the debugger shows, by identity. */
	public final debugLocals:Map<String, IrDebugLocal> = [];

	/** Values stored to locals the debugger may show, by variable, bound when the function is finished. */
	public final storedVariables:Array<Int> = [];

	public final storedValues:Array<IrValue> = [];

	/** Per variable: 0 not asked yet, 1 a name the debugger may show, 2 one it never shows. */
	public final shown:Array<Int> = [];

	/** Stores of iterators, for `IrIteratorReplacement`. */
	public final iteratorStores:Array<IrIteratorStore> = [];

	/** Per variable, whether it is an argument. */
	public final argumentVariables:Array<Bool> = [];

	public final slots = new haxe.ds.ObjectMap<TypedLocal, Int>();
	public final variableLocals:Array<TypedLocal> = [];
	public final variableNames:Array<String> = [];
	public final variableTypes:Array<IrType> = [];
	public final undefinedValues:Array<Null<IrValue>> = [];
	public final definitions = new IrBlockVariableTable();
	public final sealed:Array<Bool> = [];
	public final lookedThrough:Array<Bool> = [];
	public final selected:Array<Bool> = [];
	public final predecessorCounts:Array<Int> = [];
	public final firstPredecessors:Array<Int> = [];
	public final morePredecessors:Array<Null<Array<Int>>> = [];
	public final edgeFrom:Array<Int> = [];
	public final edgeTo:Array<Int> = [];
	public final edgeStarts:Array<Int> = [];
	public final edgeTargets:Array<Int> = [];
	public final reachable:Array<Bool> = [];
	public final reachWork:Array<Int> = [];
	public final reachFill:Array<Int> = [];
	public final replacements:Array<Null<IrValue>> = [];
	public final lookupBlocks:Array<Int> = [];
	public final lookupStates:Array<Int> = [];
	public final lookupIndices:Array<Int> = [];
	public final lookupPhis:Array<Null<IrPendingPhi>> = [];

	/** Per lookup frame on a join that cannot be on a cycle, where its predecessors' values start in `collected`. */
	public final lookupBases:Array<Int> = [];

	public final collected:Array<IrValue> = [];

	/** Per block, one past the depth of the frame collecting its predecessors' values, or 0 when none is. */
	public final collecting:Array<Int> = [];

	public final placed:Array<IrPendingPhi> = [];
	public final phis:Array<IrPendingPhi> = [];
	public final incomplete:Array<IrPendingPhi> = [];
	final phiPool:Array<IrPendingPhi> = [];
	var phiPoolUsed = 0;

	/** Where the generator's builder writes a function's rows, and where finishing it lays them out. */
	public final rows = new IrBodyBuilder();

	public final layout = new IrBodyBuilder();

	/** Cached default and phi positions so each function does not acquire global interning locks for fixed reasons. */
	public final defaultPosition:IrPosition = IrPosition.generated("cfg-builder");

	public final ssaPhiReasonSymbol:Int = IrSymbol.of("ssa-phi").id;

	public final ssaPhiPosition:IrPosition = IrPosition.generated("ssa-phi");

	public function new() {}

	static inline final MAX_PHI_POOL = 128;

	public function acquirePhi(block:Int, variable:Int, output:IrValue):IrPendingPhi {
		if (phiPoolUsed < phiPool.length) {
			var phi = phiPool[phiPoolUsed++];
			phi.reset(block, variable, output);
			return phi;
		}
		var phi = new IrPendingPhi(block, variable, output);
		if (phiPool.length < MAX_PHI_POOL) {
			phiPool.push(phi);
			phiPoolUsed++;
		}
		return phi;
	}

	/** Empties the tables of the last function, keeping their storage: its variables and blocks are pushed again by id. */
	public function reset():Void {
		localTypes.clear();
		loopContexts.truncate(0);
		trapBlocks.truncate(0);
		trapPreserves.truncate(0);
		debugLocals.clear();
		storedVariables.truncate(0);
		storedValues.truncate(0);
		shown.truncate(0);
		iteratorStores.truncate(0);
		argumentVariables.truncate(0);
		slots.clear();
		definitions.clear();
		variableLocals.truncate(0);
		variableNames.truncate(0);
		variableTypes.truncate(0);
		undefinedValues.truncate(0);
		sealed.truncate(0);
		collecting.truncate(0);
		selected.truncate(0);
		lookedThrough.truncate(0);
		predecessorCounts.truncate(0);
		firstPredecessors.truncate(0);
		edgeFrom.truncate(0);
		edgeTo.truncate(0);
		replacements.truncate(0);
		undefinedReads.truncate(0);
		collected.truncate(0);
		phis.truncate(0);
		incomplete.truncate(0);
		for (index in 0...phiPoolUsed)
			phiPool[index].inputValues.truncate(0);
		phiPoolUsed = 0;
	}

	public final undefinedReads:Array<Int> = [];
}
