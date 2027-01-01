package compiler.ir;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction.IrDebugBinding;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrFunction.IrRetention;
import compiler.ir.IrSsaVariables;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.types.TypedAst.TypedLocal;
import std.collections.ReadonlyArray;

/**
 * Builds one well-formed SSA function, writing its rows into the function's body as they are made (`finish` makes the
 * function): no instructions are kept as objects. The IR generator and the passes build with it.
 *
 * A value is defined once. Where control flow joins, a value is merged by an explicit `phi`, or, for a builder made with
 * locals (an `IrBuilderScratch`), by reading and writing mutable locals: a local is read and written by its `TypedLocal`
 * (`load`, `store`), the one object that stands for it in the function, and never becomes an instruction; `IrSsaVariables`
 * gives each read the value that reaches it and places the phis where values of a local meet (`DIRECT_SSA.md`). With
 * locals, a block is sealed when it is selected, so every edge into it must exist by then; a block that gets edges later,
 * such as a loop header, is made with `createOpenBlock` and sealed by `seal` or when the function is finished. A builder
 * made without locals has none of their state, and its terminators record no edges.
 */
class IrBuilder {
	/** The function's rows: a builder's own, or with locals the scratch's (`IrBuilderScratch.rows`). */
	final rows:IrBodyBuilder;

	/** The locals of the function, or null for a builder made without them. */
	final variables:Null<IrSsaVariables>;

	/** The working storage of building with locals, null without them. */
	final scratch:Null<IrBuilderScratch>;

	/** The program's objects: a nullable scalar field they store split is read and written as its flag and payload. */
	final objects:Null<IrObjectTable>;

	/**
	 * Whether a `Dyn` boxed as a `Dyn` is itself (`toDyn`), as values lowered from typed source are, where an erased type
	 * parameter is already one. Otherwise a box is the row asked for, as a pass's are.
	 */
	final sourceBoxing:Bool;

	/** The explicit phi rows made (`phi`), and their inputs, written at `finish`. */
	var phiRows:Null<Array<Int>> = null;

	var phiInputs:Null<Array<Array<IrPhiInput>>> = null;

	/** Where `finish` lays the body out without locals, kept so that the builder's own columns stay as built. */
	var layout:Null<IrBodyBuilder> = null;

	var current:IrBlockId;
	var blockCount = 0;
	var nextValue = 0;
	var internalNames = 0;

	/**
	 * The position of what is emitted next (`here`) once `entered` is interned: a syntax node entered records its span, and its
	 * position is interned when a row is emitted under it, so a node that emits none costs nothing.
	 */
	var position:IrPosition;

	var entered:Null<SourceSpan> = null;
	var enteredFile:Null<compiler.core.Source.SourceFile> = null;
	var enteredStart = 0;
	var enteredEnd = 0;

	/** Where the rows of a builder without locals come from until another position is selected, interned on first use. */
	@:processWide("an id in the process-wide position table, which only fills: every thread interns the same one")
	static var builderPosition = -1;

	static function defaultPosition():IrPosition {
		if (builderPosition < 0)
			builderPosition = IrPosition.generated("ir-builder").toInt();
		return IrPosition.ofInt(builderPosition);
	}

	/**
	 * A builder of one function. With `locals`, values can be held in mutable locals (`load`, `store`); the scratch is emptied,
	 * and holds the function's rows until `finish`. `objects` are the program's, for fields stored split (`fieldGet`), and
	 * `sourceBoxing` boxes as typed source does (`toDyn`).
	 */
	public function new(?locals:IrBuilderScratch, ?objects:IrObjectTable, sourceBoxing = false) {
		this.objects = objects;
		this.sourceBoxing = sourceBoxing;
		scratch = locals;
		current = IrBlockId.of(0);
		if (locals == null) {
			rows = new IrBodyBuilder();
			position = defaultPosition();
			variables = null;
		} else {
			rows = locals.rows;
			position = locals.defaultPosition;
			variables = new IrSsaVariables(locals, this);
			rows.reset();
			rows.undefinedOperands = true;
		}
		select(createBlock());
	}

	/** A value of the function being built, which a later row defines (`setArraySize`). */
	public inline function freshValue(name:String, type:IrType):IrValue
		return new IrValue(nextValue++, name, type);

	/** A function input named `name`. Arguments are declared before anything is emitted. */
	public function argument(name:String, type:IrType):IrValue {
		var value = freshValue(name, type);
		rows.addArgument(IrValueId.of(rows.value(value)));
		return value;
	}

	/** An argument that is the first value of `local`, named as the local is. */
	public function localArgument(local:TypedLocal, type:IrType):IrValue {
		var variables = locals(), scratch = localsScratch();
		var value = argument(local.text, type), variable = variables.variable(local, type);
		variables.write(variable, 0, value);
		var isArgument = scratch.argumentVariables;
		while (isArgument.length <= variable)
			isArgument.push(false);
		isArgument[variable] = true;
		noteStore(variable, value);
		return value;
	}

	/**
	 * A fresh local spelt `$kind:n`, numbered within the function: a name made from a source offset would change the function's
	 * IR whenever text above it moved.
	 */
	public function internalLocal(kind:String):TypedLocal
		return new TypedLocal('$' + kind + ':' + internalNames++);

	/** The declared type of each local of the function, which a phi of it takes; filled by the builder's user. */
	public inline function localTypes():IrLocalTypes
		return localsScratch().localTypes;

	/**
	 * The function built so far: its body, with `debugBindings`; the arguments are the ones `argument` made, in order. Without
	 * locals the builder may go on, and each call makes a function of its own. With locals it is finished once: what is still
	 * open is sealed, the phis placed, the rows of blocks no path reaches dropped, and its values the ones its rows name; the
	 * debug bindings are then also the stores and phis of the locals declared with `debugLocal`. An explicit phi's inputs must
	 * come from blocks a path reaches.
	 */
	public function finish(name:String, result:IrType, kind:IrFunctionKind, ?debugBindings:Array<IrDebugBinding>,
			inlineHint = false, retention:IrRetention = Reachable, nonNullMask:Int = 0):IrFunction {
		var phiRows = this.phiRows, phiInputs = this.phiInputs;
		if (phiRows != null && phiInputs != null)
			for (index in 0...phiRows.length)
				rows.setPhiInputs(phiRows[index], phiInputs[index]);
		var variables = this.variables, scratch = this.scratch;
		if (variables == null || scratch == null) {
			if (debugBindings != null)
				for (binding in debugBindings)
					rows.binding(binding);
			// Blocks are filled in any order: the body is laid out in block order, as an encoding of objects is.
			var built = rows.finish(name, kind, result, inlineHint, retention, nonNullMask), into = layout;
			rows.truncateBindings(0);
			if (into == null)
				layout = into = new IrBodyBuilder();
			return IrFunction.ofOwnedBody(IrBodyBuilder.compact(built, into));
		}
		variables.sealAll();
		// The draft is the rows' own storage, edited in place; compacting copies out what the function keeps.
		var body = rows.draft(name, kind, result, inlineHint, retention, nonNullMask);
		var isArgument = scratch.argumentVariables;
		var replaced = IrIteratorReplacement.run(body, rows, variables, scratch.iteratorStores,
			variable -> variable < isArgument.length && isArgument[variable]);
		// Resolve stores before finishing SSA, then append phi bindings in placement order.
		var storedVariables = scratch.storedVariables, storedValues = scratch.storedValues, kept = 0;
		for (index in 0...storedVariables.length)
			if (replaced.indexOf(storedVariables[index]) < 0) {
				storedVariables[kept] = storedVariables[index];
				storedValues[kept++] = variables.find(storedValues[index]);
			}
		storedVariables.truncate(kept);
		storedValues.truncate(kept);
		variables.finish(body);
		var into = scratch.layout;
		into.beginReferenced(body);
		if (debugBindings != null)
			for (binding in debugBindings)
				into.binding(binding);
		for (index in 0...storedVariables.length)
			bind(into, storedVariables[index], storedValues[index]);
		return IrFunction.ofOwnedBody(into.finishFrom(body));
	}

	/**
	 * The body's row writers, with block `block` selected: for a row the builder has no method for, or one a test makes on
	 * purpose (an output made beforehand, another position). The builder's own rows still go to its selected block.
	 */
	public function rowsIn(block:IrBlockId):IrBodyBuilder {
		rows.selectBlock(block.id);
		return rows;
	}

	// Blocks and control flow.

	/** A block; with locals, one whose predecessors all exist by the time it is selected. */
	public function createBlock():IrBlockId
		return addBlock(true);

	/**
	 * A block that can get predecessors after it is selected: a loop header, a continue target, a do-while body, a case
	 * body shared by several arms. With locals, any block whose predecessors are not all known when it is selected must be
	 * made here and passed to `seal` once its last edge is in; a missed one is an internal error when the late edge is added.
	 */
	public function createOpenBlock():IrBlockId
		return addBlock(false);

	function addBlock(sealed:Bool):IrBlockId {
		var id = blockCount++;
		rows.addBlock(id);
		var variables = this.variables;
		if (variables != null)
			variables.addBlock(id, sealed);
		return IrBlockId.of(id);
	}

	/** Every edge into `block`, made by `createOpenBlock`, now exists; no edge into it may be added after this. */
	public function seal(block:IrBlockId):Void {
		var variables = this.variables;
		if (variables != null)
			variables.seal(block.id);
	}

	public function select(block:IrBlockId):Void {
		current = block;
		rows.selectBlock(block.id);
		var variables = this.variables;
		if (variables != null)
			variables.select(block.id);
	}

	public function currentBlock():IrBlockId
		return current;

	/** How many rows the selected block has so far, its terminator left out. */
	public function instructionCount():Int {
		rows.selectBlock(current.id);
		return rows.selectedInstructionCount();
	}

	public function isTerminated():Bool
		return rows.terminated(current.id);

	/** Records the edge `from` to `to` for the locals; a builder without them needs none. */
	inline function edge(from:IrBlockId, to:IrBlockId):Void {
		var variables = this.variables;
		if (variables != null)
			variables.addEdge(from.id, to.id);
	}

	public function jump(target:IrBlockId):Void {
		terminating().jump(target.id, here());
		edge(current, target);
	}

	/** Attach a forward edge from `source`, a block made before, after both branch bodies have been lowered. */
	public function jumpFrom(source:IrBlockId, target:IrBlockId):Void {
		if (rows.terminated(source.id))
			throw new InternalError('IR block ${source.id} already has a terminator');
		// Anchored where the source block's last row is, or here when it has none.
		var last = rows.lastRow(source.id);
		rows.selectBlock(source.id);
		rows.jump(target.id, (last < 0 ? here() : rows.rowPosition(last)).asGenerated("structured-join"));
		rows.selectBlock(current.id);
		edge(source, target);
	}

	public function branch(condition:IrValue, yes:IrBlockId, no:IrBlockId):Void {
		terminating().branch(condition, yes.id, no.id, here());
		edge(current, yes);
		edge(current, no);
	}

	/** A dense multiway branch on the Int `value`: to `targets[value]`, or to `otherwise` for any other value. */
	public function switchOn(value:IrValue, targets:Array<IrBlockId>, otherwise:IrBlockId):Void {
		terminating().switchOn(value, [for (target in targets) target.id], otherwise.id, here());
		for (target in targets)
			edge(current, target);
		edge(current, otherwise);
	}

	public function returnValue(value:IrValue):Void
		terminating().store(IrOpcode.Return, [value], 0, here());

	public function returnVoid():Void {
		var out = constVoid();
		terminating().store(IrOpcode.Return, [out], 0, here());
	}

	public function throwValue(value:IrValue):Void
		terminating().store(IrOpcode.Throw, [value], 0, here());

	/** Throws `value` again, keeping the stack it was caught with. */
	public function rethrow(value:IrValue):Void
		terminating().store(IrOpcode.Rethrow, [value], 0, here());

	/** Ends the block where control cannot arrive by construction; it is not an exception, so no Haxe code can catch it. */
	public function unreachable():Void
		terminating().row(IrOpcode.Unreachable, -1, 0, here());

	/** Ends a block no path from the function entry reaches, unless it already ends, with `Unreachable`. */
	public function markUnreachable():Void {
		if (isTerminated())
			return;
		generated("unreachable-block");
		unreachable();
	}

	/**
	 * Enters a try region whose handler is `handler`, continuing at `after`; `preserve` keeps the caught stack. With locals, the
	 * handler's predecessor is the block that begins the try.
	 */
	public function beginTry(handler:IrBlockId, after:IrBlockId, preserve = false):Void {
		writable().beginTry(handler.id, after.id, preserve, here());
		edge(current, handler);
	}

	public function endTry(handler:IrBlockId, preserve = false):Void
		writable().endTry(handler.id, preserve, here());

	/**
	 * Enters a lexical try scope (with locals): `beginTry`, the scope's handler on the stack of open traps, and the protected
	 * body in a block of its own, so the handler sees the locals as they are here, never definitions after a call that can
	 * throw.
	 */
	public function enterTry(handler:IrBlockId, after:IrBlockId, preserve = false):Void {
		var scratch = localsScratch();
		beginTry(handler, after, preserve);
		scratch.trapBlocks.push(handler.id);
		scratch.trapPreserves.push(preserve);
		var protectedBody = createBlock();
		jump(protectedBody);
		select(protectedBody);
	}

	/** Leaves the innermost try scope (`enterTry`). */
	public function leaveTry():Void {
		var scratch = localsScratch(), top = scratch.trapBlocks.length - 1;
		if (top < 0)
			throw new InternalError("No active try block");
		writable().endTry(scratch.trapBlocks[top], scratch.trapPreserves[top], here());
		scratch.trapBlocks.truncate(top);
		scratch.trapPreserves.truncate(top);
	}

	/** Forget the innermost try scope after all paths in the current block have terminated. */
	public function discardTry():Void {
		var scratch = localsScratch();
		if (scratch.trapBlocks.length == 0)
			throw new InternalError("No active try block");
		scratch.trapBlocks.pop();
		scratch.trapPreserves.pop();
	}

	/** Close every try scope on a terminating path without changing the lexical stack. */
	public function closeTrapsForExit():Void
		closeTrapsToDepth(0);

	public function trapDepth():Int
		return localsScratch().trapBlocks.length;

	/** Close the try scopes opened inside a destination scope without mutating lexical state. */
	public function closeTrapsToDepth(depth:Int):Void
		closeTrapsBetween(trapDepth(), depth);

	/** Close a portion of the lexical trap stack on a single exit edge. */
	public function closeTrapsBetween(from:Int, depth:Int):Void {
		var scratch = localsScratch();
		if (depth < 0 || depth > from || from > scratch.trapBlocks.length)
			throw new InternalError('Invalid trap depth $depth');
		var index = from;
		while (index > depth) {
			index--;
			writable().endTry(scratch.trapBlocks[index], scratch.trapPreserves[index], here());
		}
	}

	/** The caught value, the first row of a handler. */
	public function caught(type:IrType = Dyn):IrValue
		return plain(IrOpcode.Catch, type, 0);

	// Locals.

	/** The value of `local` here. */
	public function load(local:TypedLocal, type:IrType):IrValue {
		var variables = locals();
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		return variables.read(variables.variable(local, type), current.id);
	}

	/** Makes `value` the value of `local` from here on. */
	public function store(local:TypedLocal, value:IrValue):Void {
		var variables = locals();
		if (isTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		var variable = variables.variable(local, value.type);
		variables.write(variable, current.id, value);
		noteStore(variable, value);
		switch value.type {
			case Iterator(_):
				localsScratch().iteratorStores.push({
					variable: variable,
					value: value,
					block: current.id,
					after: rows.lastRow(current.id)
				});
			default:
		}
	}

	/** The locals; building with them is chosen when the builder is made. */
	inline function locals():IrSsaVariables {
		var variables = this.variables;
		if (variables == null)
			throw new InternalError("This IR builder was made without locals");
		return variables;
	}

	inline function localsScratch():IrBuilderScratch {
		var scratch = this.scratch;
		if (scratch == null)
			throw new InternalError("This IR builder was made without locals");
		return scratch;
	}

	/** Stores to locals the debugger may show are bound once the function is finished, when all such locals are known. */
	function noteStore(variable:Int, value:IrValue):Void {
		var scratch = localsScratch(), shown = scratch.shown;
		while (shown.length <= variable)
			shown.push(0);
		var known = shown[variable];
		if (known == 0) {
			known = compiler.ir.gen.DebugNames.hasSourceLocal(locals().variableName(variable)) ? 1 : 2;
			shown[variable] = known;
		}
		if (known == 1) {
			scratch.storedVariables.push(variable);
			scratch.storedValues.push(value);
		}
	}

	/** Records `local` for the debugger, named as the source names it, from `span` to `scopeEnd`; a generated local is not. */
	public function debugLocal(local:TypedLocal, span:SourceSpan, scopeEnd:Int):Void
		recordDebugLocal(local, span.file, span.start, scopeEnd);

	/** Same as `debugLocal`, avoiding `SourceSpan` allocation when `local` is already recorded or generated. */
	public function debugLocalCoords(local:TypedLocal, file:compiler.core.Source.SourceFile, start:Int, end:Int,
			scopeEnd:Int):Void
		recordDebugLocal(local, file, start, scopeEnd);

	inline function recordDebugLocal(local:TypedLocal, file:compiler.core.Source.SourceFile, start:Int,
			scopeEnd:Int):Void {
		var identity = local.text, known = local.sourceName ?? compiler.ir.gen.DebugNames.sourceLocal(identity);
		if (known != null)
			localsScratch().debugLocals.record(identity, known, file, start, scopeEnd);
	}

	function bind(into:IrBodyBuilder, variable:Int, value:IrValue):Void {
		if (value.id < 0)
			return;
		var scratch = localsScratch(), debugLocals = scratch.debugLocals;
		if (debugLocals.count == 0)
			return;
		var slots = scratch.variableDebugSlots;
		while (slots.length <= variable)
			slots.push(-2);
		var slot = slots[variable];
		if (slot == -2) {
			slot = debugLocals.find(locals().variableName(variable));
			slots[variable] = slot;
		}
		if (slot >= 0) {
			var file = debugLocals.files[slot],
				start = debugLocals.starts[slot],
				anchor = file.anchorAt(start),
				offset = file.anchorOffset(anchor);
			into.bindValue(debugLocals.identities[slot], debugLocals.names[slot], file.anchorId(anchor),
				start - offset, debugLocals.scopeEnds[slot] - offset, value);
		}
	}

	// Source positions.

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

	// Instructions.

	/** Makes `out`, a value from `freshValue`, the length of `array`, in a row the compiler generated for `reason`. */
	public function setArraySize(out:IrValue, array:IrValue, reason:String):Void {
		writable().unary(IrOpcode.ArraySize, out, array, IrPosition.generated(reason));
	}

	/** A phi of `inputs`, which the caller may still add to (a loop's back edge) until `finish`. */
	public function phi(type:IrType, inputs:Array<IrPhiInput>):IrValue {
		var out = temporary(type), rowsMade = phiRows, inputsMade = phiInputs;
		if (rowsMade == null)
			phiRows = rowsMade = [];
		if (inputsMade == null)
			phiInputs = inputsMade = [];
		rowsMade.push(writable().phiRow(out, here()));
		inputsMade.push(inputs);
		return out;
	}

	public function constInt(value:Int, type:IrType = I32):IrValue
		return plain(IrOpcode.ConstInt, type, value);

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

	public function constVoid():IrValue
		return plain(IrOpcode.ConstVoid, Void, 0);

	public function constBool(value:Bool):IrValue
		return plain(IrOpcode.ConstBool, Bool, value ? 1 : 0);

	public function constNull(type:IrType):IrValue
		return plain(IrOpcode.ConstNull, type, 0);

	/**
	 * A type as a value. With locals the rows are the scratch's, kept from function to function, so their cache of type ids
	 * pays; a builder's own rows are new, and the process-wide table answers at once.
	 */
	public function typeValue(type:IrType):IrValue
		return plain(IrOpcode.TypeValue, TypeRef, scratch == null ? IrTypeIds.id(type) : rows.typeId(type));

	public function staticDataAddress(bytes:Array<Int>):IrValue {
		var out = temporary(I32);
		writable().staticDataAddress(out, bytes, here());
		return out;
	}

	public function intToFloat(value:IrValue):IrValue
		return unary(IrOpcode.IntToFloat, F64, value);

	public function intToInt64(value:IrValue):IrValue
		return unary(IrOpcode.IntToInt64, I64, value);

	public function int64ToInt(value:IrValue):IrValue
		return unary(IrOpcode.Int64ToInt, I32, value);

	public function unsignedToFloat(value:IrValue):IrValue
		return unary(IrOpcode.UnsignedToFloat, F64, value);

	public function int64ToFloat(value:IrValue):IrValue
		return unary(IrOpcode.Int64ToFloat, F64, value);

	public function floatToInt(value:IrValue):IrValue
		return unary(IrOpcode.FloatToInt, I32, value);

	public function floatToFloat(value:IrValue, type:IrType):IrValue
		return unary(IrOpcode.FloatToFloat, type, value);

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

	public function unsignedDiv(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.UnsignedDiv, a.type, a, b);

	public function unsignedMod(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.UnsignedMod, a.type, a, b);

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

	public function unsignedLess(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.UnsignedLess, Bool, a, b);

	public function unsignedLessEqual(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.UnsignedLessEqual, Bool, a, b);

	public function equal(a:IrValue, b:IrValue):IrValue
		return binary(IrOpcode.Equal, Bool, a, b);

	/**
	 * A call of `name`, declared to return `result`. A call's value, as a method's and a closure's, is held in the result's
	 * compute type: a sized result names its width only where it is declared (ADR 0024 step 6).
	 */
	public function call(name:String, args:ReadonlyArray<IrValue>, result:IrType):IrValue
		return callSymbol(rows.symbolId(name), args, result);

	/** `call` with a pre-interned `IrSymbol` id, avoiding string hashing and map lookup. */
	public function callSymbol(symbolId:Int, args:ReadonlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(IrTypeTools.valueType(result));
		writable().call(IrOpcode.Call, out, null, withoutUnits(args), symbolId, here());
		return out;
	}

	/** A `Void` parameter takes no argument (`VoidArguments`), so the unit values passed for one are left out of a call. */
	static function withoutUnits(args:ReadonlyArray<IrValue>):ReadonlyArray<IrValue> {
		for (arg in args)
			if (arg.type.match(Void))
				return [for (kept in args) if (!kept.type.match(Void)) kept];
		return args;
	}

	public function cNativeCall(name:String, args:ReadonlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(result);
		writable().call(IrOpcode.CNativeCall, out, null, args, rows.symbolId(name), here());
		return out;
	}

	/** A call of method `name` on `receiver`; a `terminal` one dispatches to no override. */
	public function methodCall(receiver:IrValue, name:String, args:ReadonlyArray<IrValue>, result:IrType,
			terminal = false):IrValue {
		requireRecord(receiver, 'The method call $name');
		var out = temporary(IrTypeTools.valueType(result));
		writable().methodCall(out, receiver, name, withoutUnits(args), terminal, here());
		return out;
	}

	/** `methodCall` with a pre-interned `IrSymbol` id. */
	public function methodCallSymbol(receiver:IrValue, symbolId:Int, args:ReadonlyArray<IrValue>, result:IrType,
			terminal = false):IrValue {
		requireRecord(receiver, 'The method call');
		var out = temporary(IrTypeTools.valueType(result));
		writable().methodCallSymbol(out, receiver, symbolId, withoutUnits(args), terminal, here());
		return out;
	}

	public function staticClosure(name:String, type:IrType):IrValue
		return plain(IrOpcode.StaticClosure, type, rows.symbolId(name));

	/** `staticClosure` with a pre-interned `IrSymbol` id. */
	public function staticClosureSymbol(symbolId:Int, type:IrType):IrValue
		return plain(IrOpcode.StaticClosure, type, symbolId);

	public function callClosure(closure:IrValue, args:ReadonlyArray<IrValue>, result:IrType):IrValue {
		var out = temporary(IrTypeTools.valueType(result));
		writable().call(IrOpcode.CallClosure, out, closure, withoutUnits(args), 0, here());
		return out;
	}

	public function instanceClosure(name:String, receiver:IrValue, type:IrType):IrValue
		return instanceClosureSymbol(rows.symbolId(name), receiver, type);

	/** `instanceClosure` with a pre-interned `IrSymbol` id. */
	public function instanceClosureSymbol(symbolId:Int, receiver:IrValue, type:IrType):IrValue {
		requireRecord(receiver, 'The method closure');
		var out = temporary(type);
		writable().unaryAux(IrOpcode.InstanceClosure, out, receiver, symbolId, here());
		return out;
	}

	/**
	 * A method of a structure's record is called only on the record itself (its printer), never on a structure value, whose
	 * fields only its own rows access (`StructureGet`, `StructureSet`).
	 */
	static function requireRecord(object:IrValue, what:String):Void
		switch object.type {
			case Structure(shapeSym): var shape = shapeSym.name();
				throw new InternalError('$what on the structure value of shape $shape');
			default:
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

	/** Traps with a null access if `value` is null; otherwise a no-op (`NullCheck`). */
	public function nullCheck(value:IrValue):Void
		writable().store(IrOpcode.NullCheck, [value], 0, here());

	/** Branchless selection of `whenTrue` or `whenFalse` based on `cond` (`Select`). */
	public function selectValue(cond:IrValue, whenTrue:IrValue, whenFalse:IrValue):IrValue {
		var out = temporary(whenTrue.type);
		writable().operation(IrOpcode.Select, out, [cond, whenTrue, whenFalse], 0, here());
		return out;
	}

	/** Pure IEEE-754 unary operation `op` on `value` (`FloatUnary`). */
	public function floatUnary(op:IrOpcode.IrFloatUnaryOp, value:IrValue):IrValue {
		var out = temporary(value.type);
		writable().unaryAux(IrOpcode.FloatUnary, out, value, (op:Int), here());
		return out;
	}

	/** Pointer/object identity equality (`RefEqual`). */
	public function refEqual(left:IrValue, right:IrValue):IrValue
		return binary(IrOpcode.RefEqual, Bool, left, right);

	/** Same-width bit-pattern reinterpretation of `value` to `targetType` (`BitCast`). */
	public function bitCast(value:IrValue, targetType:IrType):IrValue
		return unary(IrOpcode.BitCast, targetType, value);

	/** UTF-8 byte length of `str` (`StringLength`). */
	public function stringLength(str:IrValue):IrValue
		return unary(IrOpcode.StringLength, I32, str);

	/** UTF-8 byte at offset `index` in `str` (`StringByteAt`). */
	public function stringByteAt(str:IrValue, index:IrValue, unchecked:Bool = false):IrValue {
		var out = temporary(I32);
		writable().operation(IrOpcode.StringByteAt, out, [str, index],
			unchecked ? compiler.ir.passes.arrays.IrBoundsCheckElimination.UNCHECKED_AUX : 0, here());
		return out;
	}

	public function safeCast(value:IrValue, type:IrType):IrValue {
		// `Void` is the unit type: a value read as one, such as an erased `T` at `Void`, is the unit value.
		if (type.match(Void))
			return constVoid();
		return unary(IrOpcode.SafeCast, type, value);
	}

	/**
	 * A `SafeCast` of a `Dyn` the typer proved to be of reference type `type` (`TypedParameterSource.proven`): its auxiliary field
	 * is `PROVEN_CAST`. A target whose reference casts change nothing at run time (HashLink) emits it unchecked; one whose casts
	 * the module's validity needs (a Wasm GC `ref.cast`) keeps the check.
	 */
	public function provenCast(value:IrValue, type:IrType):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.SafeCast, out, value, PROVEN_CAST, here());
		return out;
	}

	/** The auxiliary field of a `SafeCast` the typer proved (`provenCast`); 0 on any other. */
	public static inline final PROVEN_CAST = 1;

	/**
	 * Boxes the value. `target` is `Dyn` by default, or `Nullable` of the value's own type to keep the primitive on record. With
	 * `sourceBoxing`, a `Dyn` boxed as one is itself.
	 */
	public function toDyn(value:IrValue, ?target:IrType):IrValue {
		if (sourceBoxing && target == null && value.type.match(Dyn))
			return value;
		// `Void` is the unit type, whose one value is null where a type parameter is erased to `Dynamic`.
		if (value.type.match(Void))
			return constNull(target == null ? Dyn : target);
		return unary(IrOpcode.ToDyn, target == null ? Dyn : target, value);
	}

	public function valueInit(typeName:String):IrValue
		return plain(IrOpcode.ValueInit, Obj(SymbolTable.intern(typeName)), 0);

	public function newObject(typeName:String):IrValue
		return plain(IrOpcode.NewObject, Obj(SymbolTable.intern(typeName)), rows.symbolId(typeName));

	/** Allocates a fresh non-null array of `arrayType` with `length` elements (`NewArray`). */
	public function newArray(length:IrValue, arrayType:IrType):IrValue
		return unary(IrOpcode.NewArray, arrayType, length);

	/** A field of `object`; of a structure value, one `StructureGet` row (`IrStructureAccess`). */
	public function fieldGet(object:IrValue, fieldName:String, type:IrType):IrValue {
		var scalar = splitScalar(object, fieldName, type);
		if (scalar != null)
			return IrNullableScalarFlow.readSplit(this, object, fieldName, scalar);
		if (isStructure(object)) {
			var out = temporary(type), rows = writable();
			rows.unaryAux(IrOpcode.StructureGet, out, object,
				rows.symbolIdPair(rows.symbolId(fieldName), rows.symbolId(IrStructureAccess.helperName(false, type))),
				here());
			return out;
		}
		return fieldGetSymbol(object, rows.symbolId(fieldName), type);
	}

	/** `fieldGet` of an object's field, with a pre-interned `IrSymbol` id. */
	public function fieldGetSymbol(object:IrValue, symbolId:Int, type:IrType):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.FieldGet, out, object, symbolId, here());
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
			fieldSetSymbol(object, rows.symbolId(fieldName), value);
	}

	/** `fieldSet` of an object's field, with a pre-interned `IrSymbol` id. */
	public function fieldSetSymbol(object:IrValue, symbolId:Int, value:IrValue):Void
		writable().store(IrOpcode.FieldSet, [object, value], symbolId, here());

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
			case Obj(ownerSym): var owner = ownerSym.name();
				IrNullableScalarFlow.splitScalar(known, owner, fieldName);
			default: null;
		};
	}

	public function globalGet(name:String, type:IrType):IrValue
		return plain(IrOpcode.GlobalGet, type, rows.symbolId(name));

	/** `globalGet` with a pre-interned `IrSymbol` id. */
	public function globalGetSymbol(symbolId:Int, type:IrType):IrValue
		return plain(IrOpcode.GlobalGet, type, symbolId);

	public function globalSet(name:String, value:IrValue):Void
		globalSetSymbol(rows.symbolId(name), value);

	/** `globalSet` with a pre-interned `IrSymbol` id. */
	public function globalSetSymbol(symbolId:Int, value:IrValue):Void
		writable().store(IrOpcode.GlobalSet, [value], symbolId, here());

	/** The runtime descriptor of `declaration` (`TypeDescriptor`). */
	public function typeDescriptor(declaration:String):IrValue
		return plain(IrOpcode.TypeDescriptor, Obj(SymbolTable.intern(compiler.core.StdlibNames.TYPE_DESCRIPTOR)),
			rows.symbolId(declaration));

	public function arrayGet(array:IrValue, index:IrValue, type:IrType, nonNull = false):IrValue {
		var out = temporary(type);
		writable().binary(IrOpcode.ArrayGet, out, array, index, here(), nonNull ? IrBody.NON_NULL_ELEMENT : 0);
		return out;
	}

	/**
	 * Stores `value` at `index`; `ownStorage` for an array the function has just made, which the row records where an array
	 * of its type may be a view of other storage (`IrBody.OWN_STORAGE`).
	 */
	public function arraySet(array:IrValue, index:IrValue, value:IrValue, ownStorage = false):Void
		writable().store(IrOpcode.ArraySet, [array, index, value],
			ownStorage && IrTypeTools.mayViewOtherStorage(array.type) ? IrBody.OWN_STORAGE : 0, here());

	public function arraySize(array:IrValue):IrValue
		return unary(IrOpcode.ArraySize, I32, array);

	/** An iterator over `array`, an `Array`. */
	public function iteratorNew(array:IrValue):IrValue {
		var element = switch array.type {
			case Array(element): element;
			default: throw new InternalError("Iterator creation requires an Array value");
		};
		return unary(IrOpcode.IteratorNew, Iterator(element), array);
	}

	public function iteratorHasNext(iterator:IrValue):IrValue
		return unary(IrOpcode.IteratorHasNext, Bool, iterator);

	public function iteratorNext(iterator:IrValue, element:IrType):IrValue
		return unary(IrOpcode.IteratorNext, element, iterator);

	public function pointerOffset(pointer:IrValue, byteOffset:IrValue):IrValue
		return binary(IrOpcode.PointerOffset, RawPtr, pointer, byteOffset);

	/** `pointer` moved by `count` elements of `size` bytes, a product that does not wrap (`IrBody.ELEMENT_OFFSET`). */
	public function elementOffset(pointer:IrValue, count:IrValue, size:Int):IrValue {
		var bytes = mul(count, constInt(size)), out = temporary(RawPtr);
		writable().binary(IrOpcode.PointerOffset, out, pointer, bytes, here(), IrBody.ELEMENT_OFFSET);
		return out;
	}

	public function memoryLoad(pointer:IrValue, type:IrType, size:Int, signed:Bool):IrValue {
		var out = temporary(type);
		writable().unaryAux(IrOpcode.MemoryLoad, out, pointer, size << 1 | (signed ? 1 : 0), here());
		return out;
	}

	public function memoryStore(pointer:IrValue, value:IrValue, size:Int):Void
		writable().store(IrOpcode.MemoryStore, [pointer, value], size, here());

	/** Element `index`, of `size` bytes, of span `span` (`IrOpcode.SpanGet`). */
	public function spanGet(span:IrValue, index:IrValue, type:IrType, size:Int, signed:Bool):IrValue {
		var out = temporary(type);
		writable().operation(IrOpcode.SpanGet, out, [span, index], size << 1 | (signed ? 1 : 0), here());
		return out;
	}

	/** Case `constructor` of enum `name`, of `arguments`. */
	public function makeEnum(name:String, constructor:Int, arguments:ReadonlyArray<IrValue>):IrValue {
		var out = temporary(Enum(SymbolTable.intern(name)));
		writable().makeEnum(out, name, constructor, arguments, here());
		return out;
	}

	/** The case index of `value`, an enum. */
	public function enumIndex(value:IrValue):IrValue
		return unary(IrOpcode.EnumIndex, I32, value);

	/** Argument `field` of `value`, which must be case `constructor`, of `type`. */
	public function enumField(value:IrValue, constructor:Int, field:Int, type:IrType):IrValue {
		var out = temporary(type);
		writable().enumField(out, value, constructor, field, here());
		return out;
	}

	function plain(opcode:IrOpcode, type:IrType, aux:Int):IrValue {
		var out = temporary(type);
		writable().plain(opcode, out, aux, here());
		return out;
	}

	function unary(opcode:IrOpcode, type:IrType, input:IrValue):IrValue {
		var out = temporary(type);
		writable().unary(opcode, out, input, here());
		return out;
	}

	function binary(opcode:IrOpcode, type:IrType, left:IrValue, right:IrValue):IrValue {
		var out = temporary(type);
		writable().binary(opcode, out, left, right, here());
		return out;
	}

	/** The rows, the builder's block selected, for one more row of it, which must not be terminated yet. */
	function writable():IrBodyBuilder {
		rows.selectBlock(current.id);
		if (rows.selectedTerminated())
			throw new InternalError("Cannot emit after IR terminator");
		return rows;
	}

	/** The rows, the builder's block selected, for its terminator. */
	function terminating():IrBodyBuilder {
		rows.selectBlock(current.id);
		if (rows.selectedTerminated())
			throw new InternalError('IR block ${current.id} already has a terminator');
		return rows;
	}

	inline function temporary(type:IrType):IrValue
		return freshValue("", type);
}
