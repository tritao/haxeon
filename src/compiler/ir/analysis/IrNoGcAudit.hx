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
import compiler.ir.inspect.IrInstrumentation;
import compiler.ir.passes.arrays.IrValueArrayPlaceMethods;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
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
 * What a target whose last layer rewrites the program for its own calls and places does with values (`IrNoGcAudit.auditFinal`):
 * a struct is kept in locals or returned in registers there where the program's IR still names it as an object.
 */
typedef NoGcTarget = {
	/** The body a function is emitted from. */
	final emitted:(IrFunction) -> IrFunction;

	/** The struct values of a body, by id, that are kept in locals. */
	final locals:(IrBody) -> Map<Int, Bool>;

	/** Whether the call of a method through a class or interface returns its result in registers. */
	final returnsInRegisters:(IrType, String) -> Bool;

	/** Whether another function is the copy of this one its callers were given. */
	final isCopied:(IrFunction) -> Bool;

	final isReached:(IrFunction) -> Bool;
}

/** The islands that still allocate before the last cleanup: those kept to be judged, and all by name (`IrNoGcAudit.unjudged`). */
typedef NoGcUnjudged = {
	final kept:Array<String>;
	final failing:Map<String, Bool>;
}

/**
 * The audit of `@:noGc` functions (docs/design/NO_GC_ISLANDS.md): after the last pass, no operation of such a function that
 * can run on a way to its end allocates on the collector's heap. The typed check (`NoGcIslands`) rejects what always allocates;
 * structs and enum values are kept out of the heap by the optimizer, and what it left in a box is found here, as an error
 * (`E1038`) at the source it came from.
 *
 * On HashLink it is the pipeline's last stage. A Wasm backend passes and returns structs in registers in a layer of its own, so
 * there the audit reads the bodies that layer made, just before they are lowered (`auditFinal`, `WasmNoGcAudit`).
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

	/** What the names of the Wasm scalar ABI's copies start with, before which of its two kinds a copy is. */
	static inline final WASM_COPY = "$wasm:";

	/** What the name of a Wasm copy of a method for a struct inside another object starts with, and what its own name follows. */
	static inline final WASM_PLACE_COPY = "$wasm-gc-place:";

	static inline final WASM_PLACE_METHOD = ":method:";

	static inline final CLEAN = 0;
	static inline final ALLOCATES = 1;
	static inline final BOXES_RESULT = 2;

	final program:IrProgram;
	final sources:SourceAnchors;
	final objects:IrObjectTable;

	/** The runtime symbol of each native, by the name its calls give; made when a call of one is first met. */
	var nativeSymbols:Null<Map<String, String>> = null;

	var names:Null<IrFunctionIndex> = null;

	/** What the target does with values when the program is what its last layer made, else null. */
	final target:Null<NoGcTarget>;

	/** The bodies functions are emitted from, by name, as they were met (`NoGcTarget.emitted`). */
	final emittedBodies:Map<String, IrBody> = [];

	public function new(program:IrProgram, sources:SourceAnchors, ?target:NoGcTarget) {
		this.program = program;
		this.sources = sources;
		this.target = target;
		objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
	}

	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrNoGcAudit(program, context.sources);

	/**
	 * Whether the build's islands are audited. A live build boxes at the calls a reload may redirect, and `--no-inline` keeps every
	 * call; every other build's are, in development and for release, on HashLink and on Wasm.
	 */
	public static function audits(program:IrProgram, context:IrPipelineContext):Bool {
		if (context.livePatching || !context.options.inlining)
			return false;
		for (fn in program.functions)
			if (fn.isNoGc())
				return true;
		return false;
	}

	/** Whether the pipeline's stage audits them. On Wasm structs leave their objects after it, so the backend does (`auditFinal`). */
	public static function auditsHere(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm() && audits(program, context);

	/**
	 * Audits the islands of `program` as the last layer of a target with its own form of calls made it, just before it is lowered.
	 * An island that nothing reaches was inlined into each of its callers: it is judged as it was written, by its last copy.
	 */
	public static function auditFinal(program:IrProgram, sources:SourceAnchors, target:NoGcTarget):Void {
		var islands = [for (fn in program.functions) if (fn.isNoGc()) fn];
		if (islands.length == 0)
			return;
		var audit = new IrNoGcAudit(program, sources, target), copies = deepestCopies(islands);
		audit.names = new IrFunctionIndex(STAGE, program.functions);
		for (fn in islands)
			if (!target.isCopied(fn)
				&& (target.isReached(fn) || copyDepth(fn.name) == (copies.get(originOf(fn.name)) ?? 0)))
				audit.check(fn, audit.bodyOf(fn), audit.isPlaceObject, name -> audit.calleeOf(name, []));
	}

	/** How many times the last copy of each island was copied, by the name of the function it is a copy of. */
	static function deepestCopies(islands:Array<IrFunction>):Map<String, Int> {
		var copies:Map<String, Int> = [];
		for (fn in islands) {
			var source = originOf(fn.name), depth = copyDepth(fn.name);
			if (depth > (copies.get(source) ?? 0))
				copies.set(source, depth);
		}
		return copies;
	}

	/** The body `fn` is audited as: the one it is emitted from. */
	function bodyOf(fn:IrFunction):IrBody {
		var known = target;
		if (known == null)
			return fn.encodedBody();
		var body = emittedBodies.get(fn.name);
		if (body == null)
			emittedBodies.set(fn.name, body = known.emitted(fn).encodedBody());
		return body;
	}

	/**
	 * The islands to keep through the prune after the inliner, though nothing may call them any more: one inlined into each of its
	 * callers is judged as it was written, and what it leaves in a box would else go unseen in callers without the mark. Only those
	 * with something to judge, so that the small ones of the standard library go as they always did. A function with copies in
	 * other ABIs is judged by the last of them, a copy of a copy, which is what its callers were given.
	 *
	 * `failing` are all with something to judge. No fold from what the whole program never writes (`IrWholeProgramNullFold`) runs in
	 * them: a development build makes none, and whether an island is one must not depend on the build, nor on a hook nobody sets.
	 */
	public static function unjudged(program:IrProgram, context:IrPipelineContext):NoGcUnjudged {
		var kept:Array<String> = [], failing:Map<String, Bool> = [];
		if (!audits(program, context))
			return {kept: kept, failing: failing};
		var islands = [for (fn in program.functions) if (fn.isNoGc()) fn],
			copies = deepestCopies(islands),
			audit = new IrNoGcAudit(program, context.sources);
		// The islands call little: a few lookups do not pay for an index of the whole program.
		audit.names = IrFunctionIndex.sparse(STAGE, program.functions);
		for (fn in islands)
			if (audit.failing(fn, fn.encodedBody(), audit.isPlaceObject, name -> audit.calleeOf(name, [])) != null) {
				failing.set(fn.name, true);
				if (copyDepth(fn.name) == (copies.get(originOf(fn.name)) ?? 0))
					kept.push(fn.name);
			}
		return {kept: kept, failing: failing};
	}

	/** The function `name` is a copy of, or `name`: each pass that copies a function puts a prefix of its own before its name. */
	static function originOf(name:String):String {
		while (true) {
			var copied = copiedName(name);
			if (copied == null)
				return name;
			name = copied;
		}
	}

	/** How many times the function `name` was copied. */
	static function copyDepth(name:String):Int {
		var depth = 0;
		while (true) {
			var copied = copiedName(name);
			if (copied == null)
				return depth;
			depth++;
			name = copied;
		}
	}

	/** What is after what a pass put before the name of the function it copied, or null. Wasm's scalar ABI adds that name's length. */
	static function copiedName(name:String):Null<String> {
		if (!name.startsWith("$"))
			return null;
		if (name.startsWith(WASM_COPY)) {
			var kind = name.removePrefix(WASM_COPY).splitOnce(":");
			var length = kind == null ? null : kind.after.splitOnce(":");
			return length == null ? null : length.after;
		}
		var prefix = name.splitOnce(":");
		return prefix == null ? null : prefix.after;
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
			// On Wasm it is the target's own copies that do, and what they still box is a `Null` every caller gets boxed.
			if (!found.returned || (target == null && IrFunction.isScalarAbiKind(fn.kind)))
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
		check(fn, fn.encodedBody(), name -> reader.read(FACT_PLACE, name) != 0,
			name -> reader.read(FACT_CALLEE, name));
		return fn;
	}

	/** Fails with the first operation of `fn`, whose body is `body`, that is an error. */
	function check(fn:IrFunction, body:IrBody, isPlace:(String) -> Bool, callee:(String) -> Int):Void {
		var found = failing(fn, body, isPlace, callee);
		if (found != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NO_GC_ALLOCATION,
				'"${declaredName(fn)}" is @:noGc but ${found.what}', spanOf(sources, body, found.row)));
	}

	/** The function an error of the audit is about, by its declaration's name, which `check` starts the message with. */
	public static function islandOf(error:Diagnostic):String {
		var quoted = error.message.removePrefix('"').splitOnce('"');
		return quoted == null ? error.message : quoted.before;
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
		var origin = name;
		if (name.contains(WASM_PLACE_COPY)) {
			var method = name.splitOnceLast(WASM_PLACE_METHOD);
			var length = method == null ? null : method.after.splitOnce(":");
			if (length != null)
				origin = length.after;
		}
		// Not in `copyPrefix`, which decides what is judged: a split copy may be clean where the function it was made of is not.
		if (origin.startsWith(IrNullableScalarFlow.SPLIT_PREFIX))
			origin = origin.removePrefix(IrNullableScalarFlow.SPLIT_PREFIX);
		return GeneratedNames.specializationOrigin(originOf(origin));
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
		for (found in allocations(bodyOf(callee), isPlaceObject, called -> calleeOf(called, above)))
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
		if (!name.startsWith("__"))
			return false;
		if (NoGcIslands.isRuntimeOperation(name) || isValueArrayAccess(name))
			return false;
		// The profiler's probes (`--profile=instrument`) record in the VM's own C memory, never on the collector's heap.
		if (IrInstrumentation.isProbe(name))
			return false;
		var symbols = nativeSymbols;
		if (symbols == null)
			nativeSymbols = symbols = [for (native in program.natives) native.name => native.symbol];
		var symbol = symbols.get(name),
			known = IrAllocationReport.classifyNative(symbol != null
				&& symbol.startsWith("__") ? symbol : name);
		return known != null;
	}

	static function isValueArrayAccess(name:String):Bool
		return VALUE_ARRAY_ACCESSES.contains(name) || name.startsWith("__value_array_read_")
			|| name.startsWith("__value_array_write_");

	/** The operations of `body` that allocate and can run on a way to its end, in block order. */
	function allocations(body:IrBody, isPlace:(String) -> Bool, callee:(String) -> Int):Array<NoGcAllocation> {
		var found:Array<NoGcAllocation> = [];
		if (body.blockCount() == 0)
			return found;
		var runs = blocksThatRun(body),
			places:Null<IrScalarValuePlaces> = null,
			known = target,
			locals = known == null ? null : known.locals(body);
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
						var kept = locals != null && locals.exists(body.output(row));
						if (locals == null) {
							var fields = places;
							if (fields == null)
								places = fields = new IrScalarValuePlaces(body,
									name -> isPlace(name) ? objects.get(name) : null);
							kept = fields.contains(body.output(row));
						}
						if (!kept)
							add(row,
								'keeps a ${sourceName(IrTypeTools.valueObjectName(body.valueType(body.output(row))))} in a box'
								+ " the optimizer could not remove: assign its fields, or pass its parts");
					case IrOpcode.NewObject:
						add(row, 'makes an object of ${sourceName(body.symbol(row).name)}', true);
					case IrOpcode.NewArray:
						add(row, "makes a new array", true);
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
					case IrOpcode.MethodCall if (known == null
						? boxesResult(body.valueType(body.output(row))) : boxesOnTarget(known, body, row, callee)):
						add(row, 'calls "${body.symbol(row).name}" through its class, which boxes its result');
					default:
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	/**
	 * Whether the method call `row` gets its result in an object made for it on `target`: a struct that is not returned in
	 * registers, or a number in a `Null`, whose type there is `Dynamic`, so that only the methods it may call tell.
	 */
	function boxesOnTarget(target:NoGcTarget, body:IrBody, row:Int, callee:(String) -> Int):Bool {
		var receiver = body.valueType(body.operand(row, 0)), method = body.symbol(row).name;
		if (target.returnsInRegisters(receiver, method))
			return false;
		var result = body.valueType(body.output(row));
		if (!result.match(Dyn))
			return boxesResult(result);
		var index = IrProgramIndex.of(program),
			owners:std.collections.ReadonlyArray<IrObject> = switch receiver {
				case Obj(name): index.subtypesOf(name.name());
				case Virtual(name): index.implementorsOf(name.name());
				default: [];
			};
		for (owner in owners) {
			var implementation = index.findMethod(owner.name, method);
			if (implementation != null && callee(implementation) == BOXES_RESULT)
				return true;
		}
		return false;
	}

	/** Whether a value of `type` becomes `Dynamic` in a new object; any other is one already, or a pointer. */
	function boxes(type:IrType):Bool
		return switch type {
			case I32, I64, F32, F64, Bool, EnumTag(_): true;
			// Wasm's object of a struct is its Dynamic, and making that object was the allocation.
			case Obj(name): target == null && isValueObject(name.name());
			case U32, RawPtr, TypeRef: target != null;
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
	public static function blocksThatRun(body:IrBody):Array<Bool> {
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
