package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;

/**
 * Expand bounded value constructors so newly constructed places can remain scalar. On IR bodies (docs/design/IR_CORE_COLUMNS.md,
 * migration): a straight-line constructor's rows are copied in place of its call, a branching one is expanded as the inliner
 * expands a call (`IrBodyCallExpansion`). Per function (`IrFunctionPass`): a function's summary says whether it calls a function
 * named as a constructor (`.new`) or calls a method; its rewrite reads, for each constructor or accessor it calls, the form a call
 * of it expands to (`CONSTRUCTOR`): 0 when it is not expanded, else the version of the callee, whose body is the form, or never
 * stated when the form expands other constructors too.
 *
 * Accessors are expanded first, everywhere, constructors included: a struct's `inline` methods of one short block that call
 * nothing, such as the setters of a style that records what was assigned. The inliner would copy them in too, but only after the
 * value passes have decided, so until then a setter call is a use of the whole value through its reference, and the value, built
 * or returned, stays on the heap. Copied in, it is the field reads and writes it is made of, which those passes see through.
 */
class IrValueConstructors extends IrFunctionPass {
	static inline final CONSTRUCTOR = 0;

	/** The summary of a function that calls a function named as a constructor, or a method, which may be an accessor. */
	static inline final CALLS_CONSTRUCTOR = 1;

	static inline final SUFFIX = ".new";

	final program:IrProgram;
	final scratch:IrPassScratch;
	final stageMemos:Null<IrStageMemos>;

	/** By callee value id, its value in the body a straight-line constructor is copied into. */
	final calleeValues:Array<Int> = [];

	var prepared:SymbolMap<IrBody> = new SymbolMap();
	var branches:SymbolMap<IrBody> = new SymbolMap();

	/** By name (`Type.method`), the struct methods a call of is replaced by their rows. */
	var accessors:SymbolMap<IrBody> = new SymbolMap();

	/** By name, the struct objects of the program, for resolving a method call on one. */
	var valueObjects:IrObjectTable = IrObjectTable.of([]);

	/**
	 * By constructor or accessor, the fact of its form (`CONSTRUCTOR`): the function it was made from, or null when its form is a
	 * composite body that expanded an accessor or nested constructor (whose interned canonical digest is in `compositeForms`).
	 */
	var forms:SymbolMap<Null<IrFunction>> = new SymbolMap();

	/**
	 * By composite constructor, the interned canonical digest of its expanded form (`IrStageFacts.internBytes`), so callers keep
	 * their memos across edits that do not change the expanded constructor and across query-store restarts.
	 */
	var compositeForms:SymbolMap<Int> = new SymbolMap();

	/**
	 * Expands `program`'s value constructor calls, on bodies, without a memo. A function that changes becomes its edited body,
	 * owned by the next stage: edited in place, or a copy when a cache holds the body.
	 */
	public static function rewrite(program:IrProgram, ?scratch:IrPassScratch):Void {
		program.functions = IrFunctionStages.apply("value-constructors",
			new IrValueConstructors(program, scratch == null ? new IrPassScratch() : scratch, null),
			program.functions);
	}

	public function new(program:IrProgram, scratch:IrPassScratch, stageMemos:Null<IrStageMemos>) {
		this.program = program;
		this.scratch = scratch;
		this.stageMemos = stageMemos;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		if (!fn.mayContain(IrOpcode.MethodCall) && !fn.mayContain(IrOpcode.Call))
			return 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.MethodCall
					|| (body.opcode(row) == IrOpcode.Call && body.symbol(row).name.endsWith(SUFFIX)))
					return CALLS_CONSTRUCTOR;
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		// Callees are frozen, or copies: the functions they were made from are edited in place below.
		var constructors = new SymbolMap<IrBody>(),
			straight = new SymbolMap<IrBody>(),
			made = new SymbolMap<IrFunction>(),
			rawBodies = new SymbolMap<IrBody>();
		valueObjects = objects;
		for (fn in functions) {
			if (!mayBeAccessor(fn))
				continue;
			var body = fn.encodedBody();
			if (isAccessor(body)) {
				var id = fn.symbol.symbolId();
				accessors.set(id, snapshot(body));
				made.set(id, fn);
			}
		}
		for (fn in functions) {
			var owner = switch fn.result {
				case Obj(nameSym): var name = nameSym.name();
					objects.get(name);
				default: null;
			};
			if (owner == null || !owner.isValue || fn.name != owner.name + SUFFIX)
				continue;
			var raw = fn.encodedBody();
			var body = expandAccessors(raw, true);
			if (body.blockCount() == 0 || body.blockCount() > 16)
				continue;
			var safe = true, count = 0;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.Phi if (body.blockCount() == 1):
							safe = false;
						case IrOpcode.BeginTry | IrOpcode.EndTry | IrOpcode.Catch:
							safe = false;
						default:
					}
					if (!body.opcode(row).isTerminator())
						count++;
					row = body.nextRow(row);
				}
			}
			if (safe && count <= 64) {
				var id = fn.symbol.symbolId();
				made.set(id, fn);
				rawBodies.set(id, raw);
				if (body.blockCount() == 1) {
					var terminator = body.terminatorRow(0);
					if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
						straight.set(id, snapshot(body));
				} else
					constructors.set(id, snapshot(body));
			}
		}
		// Prepare nested straight-line bodies first. Expanding only the caller once leaves constructor calls
		// introduced by an outer constructor boxed even when the complete value never escapes.
		prepared = prepareStraightLine(straight);
		for (id => body in constructors)
			branches.set(id, expandStraightLine(body, prepared, true));
		var known = stageMemos;
		if (known != null) {
			var facts = known.stageFacts;
			for (id => _ in accessors)
				forms.set(id, made.get(id));
			for (id => body in prepared)
				if (body == rawBodies.get(id))
					forms.set(id, made.get(id));
				else {
					forms.set(id, null);
					compositeForms.set(id,
						facts.internBytes("value-constructor:straight",
						compiler.ir.codec.IrBodyCodec.encode(IrFunction.ofOwnedBody(body))));
				}
			for (id => body in branches)
				if (body == rawBodies.get(id))
					forms.set(id, made.get(id));
				else {
					forms.set(id, null);
					compositeForms.set(id,
						facts.internBytes("value-constructor:branch",
						compiler.ir.codec.IrBodyCodec.encode(IrFunction.ofOwnedBody(body))));
				}
		}
	}

	override public function fact(kind:Int, key:String):Int {
		var id = SymbolTable.known(key);
		if (id.isNone() || !forms.exists(id))
			return 0;
		var fn = forms.get(id);
		if (fn != null)
			return functionValue(fn);
		var composite = compositeForms.get(id);
		return composite != null ? composite : IrStageFacts.UNKNOWN;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary != CALLS_CONSTRUCTOR)
			return fn;
		var source = fn.encodedBody();
		var body = expandBody(source, reader, CONSTRUCTOR);
		return body == source ? fn : IrFunction.ofOwnedBody(body);
	}

	/** Expands value accessors and constructors in `source`, returning `source` when nothing changes or an owned thawed body. */
	public function expandBody(source:IrBody, reader:IrFactReader, factKind:Int = CONSTRUCTOR):IrBody {
		if (stageMemos != null)
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					if (source.opcode(row) == IrOpcode.Call) {
						var name = source.symbol(row).name;
						if (name != source.name && name.endsWith(SUFFIX))
							reader.read(factKind, name);
					} else if (source.opcode(row) == IrOpcode.MethodCall) {
						var name = methodName(source, row);
						if (name != null && name != source.name)
							reader.read(factKind, name);
					}
					row = source.nextRow(row);
				}
			}
		var worker = stageMemos == null || reader.isRecording();
		var bodyBuilder = worker ? compiler.ir.IrBodyBuilder.worker() : scratch.bodyBuilder,
			valuesScratch = worker ? [] : calleeValues,
			expansion = worker ? null : scratch.callExpansion;
		return expand(expandStraightLine(expandAccessors(source, false, bodyBuilder, valuesScratch), prepared,
			false, bodyBuilder, valuesScratch),
			branches, bodyBuilder, expansion);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("The value constructor expansion asks for no helper");

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	/** `body`, or a copy of it when it is not frozen. */
	function snapshot(body:IrBody):IrBody
		return body.frozen ? body : IrBodyEdit.acquireBody(body, scratch.bodyBuilder, false, true);

	/** Expand acyclic nested constructor bodies once, with a size bound to avoid exponential code growth. */
	function prepareStraightLine(constructors:SymbolMap<IrBody>):SymbolMap<IrBody> {
		var prepared = new SymbolMap<IrBody>(),
			visiting = new SymbolMap<Bool>();
		function prepare(id:compiler.core.Symbol.SymbolId, name:String):Null<IrBody> {
			if (prepared.exists(id))
				return prepared.get(id);
			if (visiting.exists(id))
				return null;
			var body = constructors.get(id);
			if (body == null)
				return null;
			visiting.set(id, true);
			var children = new SymbolMap<IrBody>();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Call) {
						var sym = body.symbol(row), childId = sym.symbolId();
						if (childId != id && constructors.exists(childId)) {
							var nested = prepare(childId, sym.name);
							if (nested != null)
								children.set(childId, nested);
						}
					}
					row = body.nextRow(row);
				}
			}
			var result = expandStraightLine(body, children, true);
			if (result.instructionCount() > 256)
				result = body;
			visiting.remove(id);
			prepared.set(id, result);
			return result;
		}
		var names = [for (id in constructors.keys()) id.name()];
		std.Comparison.sort(names);
		for (name in names)
			prepare(SymbolTable.intern(name), name);
		return prepared;
	}

	/**
	 * Whether calls of `body` are replaced by its rows: an `inline` method of a struct (its receiver `this` a struct, its name
	 * `Type.method`) of one block ending in a return, within the budget the inliner gives an `inline` method, no row a call or a
	 * handler.
	 */
	inline function isValueStruct(name:String):Bool {
		var object = valueObjects.get(name);
		return object != null && object.isValue;
	}

	/** Whether `fn`'s signature lets it be an accessor (`isAccessor`): only then is its body read. */
	function mayBeAccessor(fn:IrFunction):Bool {
		if (!fn.inlineHint || fn.arguments.length == 0 || fn.arguments[0].name != "this")
			return false;
		return switch fn.arguments[0].type {
			case Obj(ownerSym) if (isValueStruct(ownerSym.name())): var owner = ownerSym.name();
				fn.name.startsWith(owner + ".") && fn.name != owner + SUFFIX;
			default: false;
		};
	}

	function isAccessor(body:IrBody):Bool {
		if (!body.inlineHint || body.argumentCount() == 0 || body.blockCount() != 1
			|| !body.isThisValue(body.argument(0)))
			return false;
		var owner = switch body.valueType(body.argument(0)) {
			case Obj(nameSym) if (isValueStruct(nameSym.name())): var name = nameSym.name();
				name;
			default: return false;
		};
		if (!body.name.startsWith(owner + ".") || body.name == owner + SUFFIX)
			return false;
		var terminator = body.terminatorRow(0);
		if (terminator < 0 || body.opcode(terminator) != IrOpcode.Return)
			return false;
		var rows = 0, row = body.firstRow(0);
		while (row >= 0) {
			if (row != terminator) {
				switch body.opcode(row) {
					case IrOpcode.Call | IrOpcode.CNativeCall | IrOpcode.MethodCall | IrOpcode.CallClosure
						| IrOpcode.Phi | IrOpcode.BeginTry
						| IrOpcode.EndTry | IrOpcode.Catch:
						return false;
					default:
				}
				if (++rows > compiler.ir.passes.IrInliner.HintBudget)
					return false;
			}
			row = body.nextRow(row);
		}
		return true;
	}

	/** The function a method call row of `body` reaches when its receiver is a struct, which no other type extends; or null. */
	function methodName(body:IrBody, row:Int):Null<String> {
		if (body.operandCount(row) == 0)
			return null;
		return switch body.valueType(body.operand(row, 0)) {
			case Obj(nameSym) if (isValueStruct(nameSym.name())): var name = nameSym.name();
				name + "." + body.symbol(row).name;
			default: null;
		};
	}

	/** The accessor a method call row of `body` reaches with its arguments, or null. */
	function accessorCall(body:IrBody, row:Int):Null<IrBody> {
		if (body.opcode(row) != IrOpcode.MethodCall)
			return null;
		var name = methodName(body, row);
		if (name == null || name == body.name)
			return null;
		var id = SymbolTable.known(name);
		var callee = id.isNone() ? null : accessors.get(id);
		return callee != null && callee.argumentCount() == body.operandCount(row) ? callee : null;
	}

	/**
	 * `body` with each accessor call replaced by the accessor's rows, the receiver its `this`: on a copy when `copy` or when a
	 * cache holds `body`, else on `body` itself; `body` when there is none.
	 */
	function expandAccessors(body:IrBody, copy:Bool, ?bodyBuilder:compiler.ir.IrBodyBuilder,
			?valuesScratch:Array<Int>):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (accessorCall(body, row) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			return body;
		var b = bodyBuilder ?? scratch.bodyBuilder,
			v = valuesScratch ?? calleeValues;
		var edited = IrBodyEdit.acquireBody(body, b, false, copy);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				var following = edited.nextRow(row), callee = accessorCall(edited, row);
				if (callee != null)
					copyAccessor(edited, block, row, callee, v);
				row = following;
			}
		}
		edited.sweepAliases();
		return edited;
	}

	/**
	 * Replaces the method call at `row` of block `block` (an index) by the rows of `callee`, an accessor: its arguments are the
	 * call's operands, and the call's output is what it returns, a value one of its rows defines or one of its arguments.
	 */
	function copyAccessor(body:IrBody, block:Int, row:Int, callee:IrBody, valuesScratch:Array<Int>):Void {
		var values = IrPassScratch.filledInts(valuesScratch, callee.valueLimit(), -1), out = body.output(row);
		for (index in 0...callee.argumentCount())
			values[callee.argument(index)] = body.resolve(body.operand(row, index));
		var terminator = callee.terminatorRow(0),
			source = callee.firstRow(0),
			returned = callee.operandCount(terminator) > 0 ? (callee.operand(terminator, 0):Int) : -1;
		while (source >= 0 && source != terminator) {
			var result = callee.output(source);
			if (result.exists())
				values[result] = (out.exists()
					&& (result:Int) == returned) ? out : body.newValue(callee.valueName(result),
					callee.valueTypeId(result));
			for (index in 0...callee.operandCount(source)) {
				var operand = callee.operand(source, index);
				if ((operand:Int) >= values.length || values[operand] < 0)
					throw new InternalError('Missing accessor operand $operand');
			}
			body.linkBefore(block, row, body.copyRow(callee, source, values));
			source = callee.nextRow(source);
		}
		// What an accessor returns without defining it, an argument, stands for the call's output.
		if (out.exists() && returned >= 0 && values[returned] >= 0 && values[returned] != (out:Int))
			body.alias(out, IrValueId.of(values[returned]));
		body.removeRow(block, row);
	}

	/** A call row of `body` to one of `constructors` other than itself: the constructor, or null. */
	static function constructorCall(body:IrBody, row:Int, constructors:SymbolMap<IrBody>):Null<IrBody> {
		if (body.opcode(row) != IrOpcode.Call)
			return null;
		var sym = body.symbol(row);
		return sym.name != body.name ? constructors.get(sym.symbolId()) : null;
	}

	/**
	 * `body` with each call of a branching constructor of `constructors` expanded, the continuation after each visited next: on
	 * `body` itself when no cache holds it, else on a copy; `body` when there is none.
	 */
	function expand(body:IrBody, constructors:SymbolMap<IrBody>, ?bodyBuilder:compiler.ir.IrBodyBuilder,
			?expansion:compiler.ir.passes.IrBodyCallExpansion):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (constructorCall(body, row, constructors) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			return body;
		var edit = IrBodyEdit.open(body, bodyBuilder ?? scratch.bodyBuilder),
			edited = edit.acquire(bodyBuilder ?? scratch.bodyBuilder),
			nextBlock = 0,
			expander = expansion ?? new compiler.ir.passes.IrBodyCallExpansion();
		for (block in 0...edited.blockCount())
			if (edited.blockId(block) >= nextBlock)
				nextBlock = edited.blockId(block) + 1;
		var index = 0, changes = 0;
		while (index < edited.blockCount()) {
			var call = -1, callee:Null<IrBody> = null, row = edited.firstRow(index);
			while (row >= 0) {
				var target = constructorCall(edited, row, constructors);
				if (target != null && edited.operandCount(row) == target.argumentCount()) {
					call = row;
					callee = target;
					break;
				}
				row = edited.nextRow(row);
			}
			if (callee == null) {
				index++;
				continue;
			}
			nextBlock = expander.expand(edited, index, call, callee, nextBlock, false, Unrecorded);
			changes++;
			// Visit the continuation, not the cloned callee: recursive constructors
			// stay calls, while every independent call site can be expanded.
			index += callee.blockCount() + 1;
		}
		if (changes == 0) {
			edit.discard();
			return body;
		}
		return edit.take();
	}

	/**
	 * `body` with each call of a straight-line constructor of `constructors` replaced by the constructor's rows: on a copy when
	 * `copy` or when a cache holds `body`, else on `body` itself; `body` when there is none.
	 */
	function expandStraightLine(body:IrBody, constructors:SymbolMap<IrBody>, copy:Bool,
			?bodyBuilder:compiler.ir.IrBodyBuilder, ?valuesScratch:Array<Int>):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				var callee = constructorCall(body, row, constructors);
				if (callee != null && straightLineResult(callee, body.operandCount(row)) >= 0)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			return body;
		var b = bodyBuilder ?? scratch.bodyBuilder,
			v = valuesScratch ?? calleeValues;
		var edited = IrBodyEdit.acquireBody(body, b, false, copy);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				var following = edited.nextRow(row), callee = constructorCall(edited, row, constructors);
				if (callee != null) {
					var returned = straightLineResult(callee, edited.operandCount(row));
					if (returned >= 0)
						copyStraightLine(edited, block, row, callee, returned, v);
				}
				row = following;
			}
		}
		return edited;
	}

	/**
	 * Replaces the call at `row` of block `block` (an index) by the rows of the straight-line `callee`: its arguments are the call's
	 * operands, the value it returns (`returned`) is the call's output, and its other values new ones.
	 */
	function copyStraightLine(body:IrBody, block:Int, row:Int, callee:IrBody, returned:Int,
			valuesScratch:Array<Int>):Void {
		var values = IrPassScratch.filledInts(valuesScratch, callee.valueLimit(), -1), out = body.output(row);
		for (index in 0...callee.argumentCount())
			values[callee.argument(index)] = body.operand(row, index);
		var terminator = callee.terminatorRow(0), source = callee.firstRow(0);
		while (source >= 0 && source != terminator) {
			var result = callee.output(source);
			if (result.exists())
				values[result] = (result:Int) == returned ? out : body.newValue(callee.valueName(result),
					callee.valueTypeId(result));
			for (index in 0...callee.operandCount(source)) {
				var operand = callee.operand(source, index);
				if ((operand:Int) >= values.length || values[operand] < 0)
					throw new InternalError('Missing value constructor operand $operand');
			}
			body.linkBefore(block, row, body.copyRow(callee, source, values));
			source = callee.nextRow(source);
		}
		body.removeRow(block, row);
	}

	/**
	 * The value a straight-line constructor called with `arguments` operands returns, when a row of its block defines it, else -1:
	 * it cannot be expanded.
	 */
	static function straightLineResult(callee:IrBody, arguments:Int):Int {
		if (arguments != callee.argumentCount())
			return -1;
		var terminator = callee.terminatorRow(0);
		if (terminator < 0 || callee.opcode(terminator) != IrOpcode.Return)
			return -1;
		var returned = callee.operand(terminator, 0), row = callee.firstRow(0);
		while (row >= 0) {
			if (row != terminator && (callee.output(row):Int) == (returned:Int))
				return returned;
			row = callee.nextRow(row);
		}
		return -1;
	}
}
