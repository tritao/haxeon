package compiler.ir.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.inspect.IrAllocationReport;
import compiler.ir.passes.arrays.IrValueArrayPlaceMethods;
import compiler.ir.passes.scalars.IrScalarValuePlaces;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.semantic.GeneratedNames;
import compiler.types.analysis.NoGcIslands;

/** An operation that allocates on the collector's heap: its row, what it does, and whether it only boxes what is returned. */
private typedef NoGcAllocation = {
	final row:Int;
	final what:String;
	final returned:Bool;
}

/**
 * The audit of `@:noGc` functions (docs/design/NO_GC_ISLANDS.md): after the last pass, no operation of such a function that
 * can run on a way to its end allocates on the collector's heap. The typed check (`NoGcIslands`) rejects what always allocates;
 * structs and enum values are kept out of the heap by the optimizer, and what it left in a box is found here, as an error
 * (`E1038`) at the source it came from.
 *
 * It reads only functions with the mark (`IrFunction.isNoGc`), a build's few, and the generated helpers they call. In a session a
 * function's audit is a memo of the stage, as a rewrite is: it is read again when its optimized body or a fact it read changed.
 * A function that fails has no memo, so it fails again until it is changed.
 *
 * What a function returns to a caller that takes a struct whole, as a call through a function value does, is boxed for that
 * caller: it is that call which is an error, when a `@:noGc` function makes it. An enum value the optimizer keeps in an object
 * is no such box: every caller gets the object, so making it is the error.
 */
class IrNoGcAudit extends IrFunctionPass {
	public static inline final STAGE = "no-gc-audit";

	/** Whether the object of the fact's name is a value whose fields a place can keep in registers. */
	static inline final FACT_PLACE = 0;

	/** What a call of the function of the fact's name allocates: `CLEAN`, `ALLOCATES` or `BOXES_RESULT`. */
	static inline final FACT_CALLEE = 1;

	/**
	 * The runtime's operations on an array's structs in place, which lowering makes its own instructions of: they check, read, write
	 * or mark an element that exists.
	 */
	static final VALUE_ARRAY_ACCESSES = [
		"__value_array_validate",
		"__value_array_check_index",
		"__value_array_mark"
	];

	static inline final CLEAN = 0;
	static inline final ALLOCATES = 1;
	static inline final BOXES_RESULT = 2;

	final program:IrProgram;
	final sources:SourceAnchors;
	final objects:IrObjectTable;

	/** The runtime symbol of each native, by the name its calls give; made when a call of one is first met. */
	var nativeSymbols:Null<Map<String, String>> = null;

	var names:Null<IrFunctionIndex> = null;

	public function new(program:IrProgram, sources:SourceAnchors) {
		this.program = program;
		this.sources = sources;
		objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
	}

	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrNoGcAudit(program, context.sources);

	/**
	 * Whether the build's islands are audited. HashLink's are, in the VM and as native code. A live build boxes at the calls a
	 * reload may redirect, `--no-inline` keeps every call, and on Wasm the mark is for the rules and not for the count.
	 */
	public static function audits(program:IrProgram, context:IrPipelineContext):Bool {
		if (context.isWasm() || context.livePatching || !context.options.inlining)
			return false;
		for (fn in program.functions)
			if (fn.isNoGc())
				return true;
		return false;
	}

	/**
	 * The islands to keep through the prune after the inliner, though nothing may call them any more: one inlined into each of its
	 * callers is judged as it was written, and what it leaves in a box would else go unseen in callers without the mark. Only those
	 * with something to judge, so that the small ones of the standard library go as they always did. A function with copies in
	 * other ABIs is judged by the last of them, a copy of a copy, which is what its callers were given.
	 */
	public static function unjudged(program:IrProgram, context:IrPipelineContext):Array<String> {
		var kept:Array<String> = [];
		if (!audits(program, context))
			return kept;
		var copies:Map<String, Int> = [], audit = new IrNoGcAudit(program, context.sources);
		audit.names = new IrFunctionIndex(STAGE, program.functions);
		for (fn in program.functions)
			if (fn.isNoGc()) {
				var source = originOf(fn.name), depth = copyDepth(fn.name);
				if (depth > (copies.get(source) ?? 0))
					copies.set(source, depth);
			}
		for (fn in program.functions)
			if (fn.isNoGc() && copyDepth(fn.name) == (copies.get(originOf(fn.name)) ?? 0)
				&& audit.failing(fn, fn.encodedBody(), audit.isPlaceObject, name -> audit.calleeOf(name, [])) != null)
				kept.push(fn.name);
		return kept;
	}

	/** The function `name` is a copy of, or `name`: each pass that copies a function puts a prefix of its own before its name. */
	static function originOf(name:String):String {
		var colon = name.indexOf(":");
		while (StringTools.startsWith(name, "$") && colon > 0) {
			name = name.substr(colon + 1);
			colon = name.indexOf(":");
		}
		return name;
	}

	/** How many times the function `name` was copied. */
	static function copyDepth(name:String):Int {
		var depth = 0, colon = name.indexOf(":");
		while (StringTools.startsWith(name, "$") && colon > 0) {
			depth++;
			name = name.substr(colon + 1);
			colon = name.indexOf(":");
		}
		return depth;
	}

	/**
	 * A live HashLink build's warnings (`W1012`), which has no audit (`audits`): the calls of the islands in `functions`, as
	 * generated, that box a nullable number there and in no other build. A call through an interface or of an overridden method goes
	 * through a dispatch entry that a reload may replace, which takes and returns such numbers in boxes (ADR 0023). A `Null<Bool>`
	 * makes no box, as the runtime shares its two, nor does an argument that is the constant null, as an omitted default is.
	 * `anchors` is asked for only when there is something to report.
	 */
	public static function liveBoxes(functions:Array<IrFunction>, objects:Array<IrObject>,
			anchors:() -> SourceAnchors):Array<Diagnostic> {
		var found:Array<Diagnostic> = [], sources:Null<SourceAnchors> = null, methods:Null<IrMethodResolution> = null;
		for (fn in functions) {
			if (!fn.isNoGc())
				continue;
			var body = fn.encodedBody(), runs:Null<Array<Bool>> = null;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var number = body.opcode(row) == IrOpcode.MethodCall ? boxedNumber(body, row) : null;
					if (number != null) {
						var receiver = body.valueType(body.operand(row, 0)),
							method = body.symbol(row).name,
							resolution = methods;
						if (resolution == null)
							methods = resolution = IrMethodResolution.of(IrProgramIndex.ofTables(objects));
						var owner = switch receiver {
							case Virtual(name): name.name();
							case Obj(name) if (isOverridden(resolution, name.name(), method)): name.name();
							default: null;
						};
						var ways = runs;
						if (ways == null)
							runs = ways = blocksThatRun(body);
						if (owner != null && ways[block]) {
							var places = sources;
							if (places == null)
								sources = places = anchors();
							found.push(new Diagnostic(DiagnosticCode.LIVE_NO_GC_BOX,
								'"${declaredName(fn)}" is @:noGc but its call of "${sourceName(owner)}.$method" boxes a Null<$number> in this live build,'
								+ " so that a reload may replace the method; a build that is not live makes no box here",
								spanOf(places, body, row), Warning));
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		return found;
	}

	static function isOverridden(methods:IrMethodResolution, owner:String, method:String):Bool {
		var object = methods.object(owner);
		return object != null && !object.isValue && methods.find(owner, method) != null
			&& methods.uniqueImplementationReadOnly(owner, method) == null;
	}

	/** The number, as the source names it, that the method call `row` returns or is given as a `Null` that needs a box, or null. */
	static function boxedNumber(body:IrBody, row:Int):Null<String> {
		var number = body.output(row).exists() ? numberName(body.valueType(body.output(row))) : null;
		for (index in 1...body.operandCount(row))
			if (number == null) {
				var passed = body.operand(row, index), made = body.definingRow(passed);
				if (made < 0 || body.opcode(made) != IrOpcode.ConstNull)
					number = numberName(body.valueType(passed));
			}
		return number;
	}

	static function numberName(type:IrType):Null<String>
		return switch type {
			case Nullable(I32): "Int";
			case Nullable(I64): "Int64";
			case Nullable(F32): "Float32";
			case Nullable(F64): "Float";
			default: null;
		};

	/** The first operation of `fn` that is an error. */
	function failing(fn:IrFunction, body:IrBody, isPlace:(String) -> Bool,
			callee:(String) -> Int):Null<NoGcAllocation> {
		for (found in allocations(body, isPlace, callee))
			// A copy in the scalar call ABI returns in registers: what it boxes to return, it boxes for nobody.
			if (!found.returned || IrFunction.isScalarAbiKind(fn.kind))
				return found;
		return null;
	}

	override public function summarize(fn:IrFunction):Int
		return fn.isNoGc() ? 1 : 0;

	override public function skipsEmptySummary():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	override public function keepsPlaces():Bool
		return true;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void
		this.names = names;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function fact(kind:Int, key:String):Int
		return kind == FACT_PLACE ? (isPlaceObject(key) ? 1 : 0) : calleeOf(key, []);

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		var body = fn.encodedBody(),
			found = failing(fn, body, name -> reader.read(FACT_PLACE, name) != 0,
				name -> reader.read(FACT_CALLEE, name));
		if (found != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NO_GC_ALLOCATION,
				'"${declaredName(fn)}" is @:noGc but ${found.what}', spanOf(sources, body, found.row)));
		return fn;
	}

	static function declaredName(fn:IrFunction):String
		return switch IrFunction.declarationOf(fn.kind) {
			case GenericSpecialization(generic): generic;
			default: sourceName(fn.name);
		};

	/** The declaration's name of a function: without what names its copies and specializations. */
	static function sourceName(name:String):String {
		var method = IrValueArrayPlaceMethods.methodOf(name);
		if (method != null)
			return method;
		return GeneratedNames.specializationOrigin(originOf(name));
	}

	/** The source of `row`, or of the nearest row that has one when a pass made it. */
	static function spanOf(sources:SourceAnchors, body:IrBody, row:Int):SourceSpan {
		var at = row;
		while (at >= 0) {
			var span = spanAt(sources, body, at);
			if (span != null)
				return span;
			at = body.previousRow(at);
		}
		at = body.nextRow(row);
		while (at >= 0) {
			var span = spanAt(sources, body, at);
			if (span != null)
				return span;
			at = body.nextRow(at);
		}
		for (block in 0...body.blockCount()) {
			at = body.firstRow(block);
			while (at >= 0) {
				var span = spanAt(sources, body, at);
				if (span != null)
					return span;
				at = body.nextRow(at);
			}
		}
		return SourceSpan.generated("no-gc-audit");
	}

	static function spanAt(sources:SourceAnchors, body:IrBody, row:Int):Null<SourceSpan> {
		var position = body.position(row);
		return position.located() ? sources.span(position.anchor(), position.start(), position.end()) : null;
	}

	function isPlaceObject(name:String):Bool {
		var object = objects.get(name);
		return object != null && IrScalarValuePlaces.scalarFields(object, name -> objects.get(name));
	}

	/** `FACT_CALLEE`: `above` are the helpers whose bodies the walk is in. */
	function calleeOf(name:String, above:Array<String>):Int {
		var functions = names, callee = functions == null ? null : functions.find(name);
		if (callee == null)
			return allocatesNative(name) ? ALLOCATES : CLEAN;
		if (above.contains(name))
			return CLEAN;
		above.push(name);
		var result = CLEAN;
		for (found in allocations(callee.encodedBody(), isPlaceObject, called -> calleeOf(called, above)))
			// The rest of what a `@:noGc` callee allocates is an error of its own.
			if (found.returned)
				result = result == CLEAN ? BOXES_RESULT : result;
			else if (!callee.isNoGc())
				result = ALLOCATES;
		above.pop();
		return result;
	}

	/**
	 * Whether the native a call names `name` may allocate. A program's own native was declared `@:noGc` where an island calls it
	 * (`NoGcIslands`); the runtime's are known by their symbols.
	 */
	function allocatesNative(name:String):Bool {
		if (!StringTools.startsWith(name, "__"))
			return false;
		if (NoGcIslands.isRuntimeOperation(name) || isValueArrayAccess(name))
			return false;
		var symbols = nativeSymbols;
		if (symbols == null)
			nativeSymbols = symbols = [for (native in program.natives) native.name => native.symbol];
		var symbol = symbols.get(name),
			known = IrAllocationReport.classifyNative(symbol != null
				&& StringTools.startsWith(symbol, "__") ? symbol : name);
		return known != null;
	}

	static function isValueArrayAccess(name:String):Bool
		return VALUE_ARRAY_ACCESSES.contains(name) || StringTools.startsWith(name, "__value_array_read_")
			|| StringTools.startsWith(name, "__value_array_write_");

	/** The operations of `body` that allocate and can run on a way to its end, in block order. */
	function allocations(body:IrBody, isPlace:(String) -> Bool, callee:(String) -> Int):Array<NoGcAllocation> {
		var found:Array<NoGcAllocation> = [];
		if (body.blockCount() == 0)
			return found;
		var runs = blocksThatRun(body), places:Null<IrScalarValuePlaces> = null;
		// `made` is an object however it is returned, and not the box of a value.
		function add(row:Int, what:String, made:Bool = false):Void
			found.push({row: row, what: what, returned: !made && isReturned(body, row)});
		for (block in 0...body.blockCount()) {
			if (!runs[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ValueInit:
						var known = places;
						if (known == null)
							places = known = new IrScalarValuePlaces(body,
								name -> isPlace(name) ? objects.get(name) : null);
						if (!known.contains(body.output(row)))
							add(row,
								'keeps a ${sourceName(IrTypeTools.valueObjectName(body.valueType(body.output(row))))} in a box'
								+ " the optimizer could not remove: assign its fields, or pass its parts");
					case IrOpcode.NewObject:
						add(row, 'makes an object of ${sourceName(body.symbol(row).name)}', true);
					case IrOpcode.MakeEnum if (!body.valueType(body.output(row)).match(EnumTag(_))):
						add(row, body.operandCount(row) > 0
							? 'keeps a ${sourceName(body.symbol(row).name)} in an object the optimizer could not remove:'
							+ " take it apart where it is made, or return a code"
							: 'uses a case of ${sourceName(body.symbol(row).name)} whose first use makes an object',
							true);
					case IrOpcode.ToDyn | IrOpcode.ToVirtual if (boxes(body.valueType(body.operand(row, 0)))):
						add(row, "boxes a value as Dynamic");
					case IrOpcode.InstanceClosure:
						add(row, "makes a closure");
					case IrOpcode.IteratorNew:
						add(row, "makes an iterator");
					case IrOpcode.Call if (body.symbol(row).intrinsic() == IrIntrinsic.NotIntrinsic):
						var name = body.symbol(row).name;
						switch callee(name) {
							case ALLOCATES: add(row, 'calls "${sourceName(name)}", which allocates');
							case BOXES_RESULT: add(row,
								'calls "${sourceName(name)}", whose result is boxed at this call');
							default:
						}
					case IrOpcode.MethodCall if (boxesResult(body.valueType(body.output(row)))):
						add(row, 'calls "${body.symbol(row).name}" through its class, which boxes its result');
					default:
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	/** Whether a value of `type` becomes `Dynamic` in a new object; any other is one already, or a pointer. */
	function boxes(type:IrType):Bool
		return switch type {
			case I32, I64, F32, F64, Bool, EnumTag(_): true;
			case Obj(name): isValueObject(name.name());
			default: false;
		};

	/** Whether a method, called through its class, returns a value of `type` in an object it makes. */
	function boxesResult(type:IrType):Bool
		return switch type {
			case Nullable(I32), Nullable(I64), Nullable(F32), Nullable(F64), Nullable(Bool): true;
			case Obj(name), Nullable(Obj(name)): isValueObject(name.name());
			default: false;
		};

	function isValueObject(name:String):Bool {
		var object = objects.get(name);
		return object != null && object.isValue;
	}

	/** Whether what `row` makes is only returned: itself, as the `Null` of itself, or joined with other values that are. */
	function isReturned(body:IrBody, row:Int):Bool {
		var work:Array<Int> = [body.output(row)], seen:Map<Int, Bool> = [], returned = false;
		if (work[0] < 0)
			return false;
		while (true) {
			var value = work.pop();
			if (value == null)
				return returned;
			if (seen.exists(value))
				continue;
			seen.set(value, true);
			for (block in 0...body.blockCount()) {
				var at = body.firstRow(block);
				while (at >= 0) {
					for (index in 0...body.operandCount(at))
						if ((body.operand(at, index):Int) == value)
							switch body.opcode(at) {
								case IrOpcode.Return: returned = true;
								case IrOpcode.Phi | IrOpcode.ToDyn: work.push(body.output(at));
								case IrOpcode.Call if (copiesOptional(body.symbol(at).name))
									: work.push(body.output(at));
								// A value made to be returned has its fields set first.
								case IrOpcode.FieldGet | IrOpcode.FieldSet if (index == 0):
								default: return false;
							}
					at = body.nextRow(at);
				}
			}
		}
	}

	/** Whether `name` is the helper that copies a `Null` of a struct where it changes hands. */
	function copiesOptional(name:String):Bool {
		var functions = names, callee = functions == null ? null : functions.find(name);
		return callee != null && callee.kind.match(Provider(_, OptionalCopy));
	}

	/**
	 * By block, whether it is entered and can go on to the function's end or round a loop. One that cannot leads only to a throw or
	 * to a call that does not return: the island has ended there, whatever it allocates to say so.
	 */
	static function blocksThatRun(body:IrBody):Array<Bool> {
		var count = body.blockCount(),
			entered = [for (_ in 0...count) false],
			ends = [for (_ in 0...count) false],
			work = [0],
			changed = true;
		entered[0] = true;
		while (true) {
			var block = work.pop();
			if (block == null)
				break;
			var visit = (id:Int) -> {
				var index = body.blockIndex(id);
				if (index >= 0 && !entered[index]) {
					entered[index] = true;
					work.push(index);
				}
			};
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					visit(body.auxInt(row, 0));
				row = body.nextRow(row);
			}
			eachSuccessor(body, block, visit);
		}
		// A block fails when all its ways do; a loop without an exit is on no such way.
		while (changed) {
			changed = false;
			for (block in 0...count) {
				if (ends[block] || !entered[block])
					continue;
				var fails = switch body.opcode(body.terminatorRow(block)) {
					case IrOpcode.Throw | IrOpcode.Rethrow | IrOpcode.Unreachable: true;
					case IrOpcode.Return: false;
					default:
						var all = true;
						eachSuccessor(body, block, id -> if (!ends[body.blockIndex(id)]) all = false);
						all;
				};
				if (fails) {
					ends[block] = true;
					changed = true;
				}
			}
		}
		return [for (block in 0...count) entered[block] && !ends[block]];
	}

	static function eachSuccessor(body:IrBody, block:Int, visit:(Int) -> Void):Void {
		var row = body.terminatorRow(block);
		switch body.opcode(row) {
			case IrOpcode.Jump | IrOpcode.Branch | IrOpcode.Switch:
				for (index in 0...body.successorCount(row))
					visit(body.successor(row, index));
			default:
		}
	}
}
