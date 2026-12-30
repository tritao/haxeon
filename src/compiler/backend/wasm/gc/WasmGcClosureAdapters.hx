package compiler.backend.wasm.gc;

import compiler.core.InternalError;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;

import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.backend.wasm.WasmClosureAdapterSupport;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmClosureIdentity;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;

/**
 * Casts between function types for Wasm GC closures, as HashLink's dynamic cast wraps a closure.
 *
 * A closure calls its target with `call_indirect` at the call site's function type, which traps unless the target
 * was declared with exactly that type. Haxe converts closures between function types whose values are represented
 * differently (an `Int->Int` lambda stored in an `Int->T` field is called as `(i32)->anyref`), so every closure
 * records the source-language signature it was created with. A cast to a function type with another signature calls that
 * type's cast function, which wraps the closure in an adapter: an instance closure that converts the arguments,
 * calls the original at its own Wasm signature and converts the result. Two source signatures can share a Wasm
 * signature while requiring different Dynamic boxes for a varargs call or different closure-cast behavior.
 *
 * The code is linear in the signatures rather than in their pairs, as on Wasm32 (`WasmLinearClosureAdapters.generate`). A
 * target has ONE adapter, which boxes its arguments to Dynamic and calls the dispatcher of its arity; each dispatched
 * arity's signatures receive contiguous IDs and contiguous funcref table slots, so the dispatcher bounds-checks the
 * closure's signature and calls its invoker in O(1) via `call_indirect`, and `__haxeon_closure_arity` checks one range
 * per arity. Only a signature with a part that has no Dynamic form (`hasDynamicForm`) has an adapter for each pair it
 * is in.
 */
class WasmGcClosureAdapters {
	final plan:WasmGcTypePlan;
	final module:WasmModule;
	final types:Map<Int, IrType> = [];
	final targetTypes:Map<Int, IrType> = [];
	final targets:Array<Int> = [];
	final sources:Array<Int> = [];
	/** Contiguous `[first, first + count)` signature ID range for each dispatched arity. */
	final arityRanges:Map<Int, {first:Int, count:Int}> = [];
	/** Module function index of each dispatched source signature's boxed invoker. */
	final invokerFunctions:Map<Int, Int> = [];
	/** The signatures with a part that has no Dynamic form, which no invoker or dispatcher can carry. */
	final direct:Map<Int, Bool> = [];
	/** The payload-free enums whose tags convert to Dynamic and back. */
	final boxedTags:Map<String, Bool> = [];

	/** The generated function from a closure's signature to its arity, or -1 for a signature without an invoker. */
	static inline final ARITY_FUNCTION = "__haxeon_closure_arity";

	function new(module:WasmModule, plan:WasmGcTypePlan) {
		this.module = module;
		this.plan = plan;
	}

	public static inline function castName(signature:Int):String
		return WasmClosureAdapterSupport.castName(signature);

	static inline function adapterName(target:Int):String
		return WasmClosureAdapterSupport.adapterName(target);

	static inline function pairAdapterName(source:Int, target:Int):String
		return WasmClosureAdapterSupport.pairAdapterName(source, target);

	/** The Wasm function type a closure of this type is called with, which identifies its signature. */
	public static function signature(module:WasmModule, plan:WasmGcTypePlan, type:IrType):Int
		return switch type {
			case Function(_, _): module.typeIndex(plan.closureFunctionType(type));
			default: throw new InternalError('Wasm GC closure has a non-function type ${compiler.ir.IrTypeIdentity.text(type)}');
		};

	/** Semantic identity is separate from the Wasm function type: Bool and Int both lower to i32. */
	public static function signatureId(plan:WasmGcTypePlan, type:IrType):Int
		return switch type {
			case Function(_, _): plan.closureSignatureId(type);
			default: throw new InternalError('Wasm GC closure has a non-function type ${compiler.ir.IrTypeIdentity.text(type)}');
		};

	/** The function type of an instance closure's target, which takes the receiver first. */
	public static function instanceType(module:WasmModule, plan:WasmGcTypePlan, type:IrType):Int
		return switch type {
			case Function(_, _):
				var signature = plan.closureFunctionType(type);
				module.typeIndex({
					parameters: [Ref({nullable: true, heap: Any})].concat(signature.parameters),
					results: signature.results
				});
			default: throw new InternalError('Wasm GC closure has a non-function type ${compiler.ir.IrTypeIdentity.text(type)}');
		};

	/** The conversion of a Dynamic argument to a struct that implements interfaces (`argumentConversions`), by its name. */
	public static inline final ARGUMENT_CONVERSION_PREFIX = "$wasm-gc:closure-argument:";

	/**
	 * The conversions of a Dynamic argument to each struct that implements interfaces and that a closure the program makes
	 * takes. An interface view of such a struct reaches Dynamic in its box (`IrValueInterfaceBoxes`), so a Dynamic call of the
	 * closure unboxes it, which only the IR's box rewrite knows how to do: these go through it with the closure escapes'
	 * helpers (`WasmScalarClosureEscapes.rewrite`), as a Wasm32 adapter, made in IR, has its own conversions rewritten.
	 */
	public static function argumentConversions(program:IrProgram):Array<IrFunction> {
		var boxedValues:Map<String, Bool> = [];
		for (object in program.objects)
			if (object.isValue && object.interfaces.length > 0)
				boxedValues.set(object.name, true);
		var names:Array<String> = [], seen:Map<String, Bool> = [];
		if (boxedValues.size() > 0)
			for (fn in program.functions) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
							switch body.valueType(body.output(row)) {
								case Function(arguments, _):
									for (argument in arguments)
										switch IrTypeTools.valueType(argument) {
											case Obj(nameSym):
												var name = nameSym.name();
												if (boxedValues.exists(name) && !seen.exists(name)) {
													seen.set(name, true);
													names.push(name);
												}
											default:
										}
								default:
							}
						default:
					}
			}
		std.Comparison.sort(names);
		return [for (name in names) {
			var builder = new IrBuilder(), type:IrType = Obj(compiler.core.Symbol.SymbolTable.intern(name));
			builder.returnValue(builder.safeCast(builder.argument("value", Dyn), type));
			builder.finish(ARGUMENT_CONVERSION_PREFIX + name, type, GeneratedHelper, null, false, Keep);
		}];
	}

	/**
	 * Reserves the functions of every closure cast a reachable function makes: a cast function and an adapter for each
	 * function type cast to, an invoker for each signature a closure of its arity may have been created with, and what
	 * chooses among them. Adapters take table slots, so this runs before the table is built; `define` fills the bodies.
	 */
	public static function reserve(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>,
			program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):WasmGcClosureAdapters {
		var adapters = new WasmGcClosureAdapters(module, plan),
			createdById:Map<Int, IrType> = [],
			targetById:Map<Int, IrType> = [],
			varargsType:Null<IrType> = null;
		for (fn in program.functions)
			switch fn.kind {
				case EnumTagAdapter(EnumTag(tag), _): adapters.boxedTags.set(tag.name(), true);
				default:
			}
		WasmClosureAdapterSupport.scanProgramClosures(program, reachable, plan.scalarClosures,
			{onVarargs: type -> varargsType = type,
			onCreated: type -> {
				var id = compiler.ir.IrTypeIds.id(type);
				if (!createdById.exists(id))
					createdById.set(id, type);
			},
				onCastTarget: type -> targetById.set(compiler.ir.IrTypeIds.id(type), type)});
		// An adapted closure has its target's signature and may be cast again.
		for (id => type in targetById)
			if (!createdById.exists(id))
				createdById.set(id, type);
		var dispatchedArityList:Array<Int> = [],
			isDispatchedArity:Map<Int, Bool> = [];
		for (type in targetById)
			if (adapters.hasDynamicForm(type)) {
				var arity = WasmClosureAdapterSupport.closureArity(type);
				if (!isDispatchedArity.exists(arity)) {
					isDispatchedArity.set(arity, true);
					dispatchedArityList.push(arity);
				}
			}
		dispatchedArityList.sort((left, right) -> left - right);
		var byArity:Map<Int, Array<{text:String, type:IrType}>> = [],
			remaining:Array<{text:String, type:IrType}> = [];
		for (type in createdById) {
			var arity = WasmClosureAdapterSupport.closureArity(type),
				entry = {text: IrTypeIdentity.text(type), type: type};
			if (adapters.hasDynamicForm(type) && isDispatchedArity.exists(arity)) {
				var group = byArity.get(arity);
				if (group == null) {
					group = [];
					byArity.set(arity, group);
				}
				group.push(entry);
			} else
				remaining.push(entry);
		}
		// Assign contiguous closure signature IDs per dispatched arity so `__haxeon_closure_arity` is O(arities)
		// and `__haxeon_closure_invoke_<arity>` dispatches in O(1) via `call_indirect`.
		for (arity in dispatchedArityList) {
			var group = byArity.get(arity);
			if (group == null || group.length == 0)
				continue;
			group.sort((left, right) -> std.Comparison.compare(left.text, right.text));
			var first = -1;
			for (index in 0...group.length) {
				var sig = signatureId(plan, group[index].type);
				if (index == 0)
					first = sig;
				else if (sig != first + index)
					throw new InternalError('Wasm GC closure signatures for arity $arity are not contiguous');
				adapters.types.set(sig, group[index].type);
				adapters.sources.push(sig);
			}
			adapters.arityRanges.set(arity, {first: first, count: group.length});
		}
		remaining.sort((left, right) -> std.Comparison.compare(left.text, right.text));
		for (entry in remaining) {
			var sig = signatureId(plan, entry.type);
			adapters.types.set(sig, entry.type);
			adapters.sources.push(sig);
			if (!adapters.hasDynamicForm(entry.type))
				adapters.direct.set(sig, true);
		}
		for (type in targetById) {
			var sig = signatureId(plan, type);
			adapters.targetTypes.set(sig, type);
			adapters.targets.push(sig);
		}
		if (varargsType != null) {
			adapters.types.set(-1, varargsType);
			adapters.sources.push(-1);
		}
		adapters.targets.sort((left, right) -> left - right);
		adapters.sources.sort((left, right) -> left - right);
		function add(name:String, type:WasmFunctionType):Void
			functions.set(name, module.addFunction(new WasmFunction(name, type)));
		var closure = plan.valueType(Function([], Void)), any = plan.valueType(Dyn);
		if (adapters.targets.length > 0) {
			add(WasmClosureIdentity.FUNCTION, {parameters: [any], results: [any]});
			add(ARITY_FUNCTION, {parameters: [I32], results: [I32]});
		}
		for (arity in adapters.dispatchedArities()) {
			var boxed:WasmFunctionType = {parameters: [for (_ in 0...arity + 1) any], results: [any]};
			add(WasmClosureAdapterSupport.dispatcherName(arity), boxed);
			for (source in adapters.dispatched(arity)) {
				var fnIndex = module.addFunction(new WasmFunction(WasmClosureAdapterSupport.invokerName(source),
					boxed));
				adapters.invokerFunctions.set(source, fnIndex);
			}
		}
		for (target in adapters.targets) {
			var type = adapters.requireTargetType(target),
				instance = module.functionTypeAt(instanceType(module, plan, type));
			add(castName(target), {parameters: [closure], results: [closure]});
			if (adapters.sources.indexOf(-1) >= 0)
				WasmModuleSupport.requiredFunctionIndex(functions, WasmDynamicCalls.varargsAdapterName(type));
			if (!adapters.direct.exists(target))
				add(adapterName(target), instance);
			for (source in adapters.directSources(target))
				add(pairAdapterName(source, target), instance);
		}
		return adapters;
	}

	/** Whether a value of `type`, or each part of a closure of it, converts to Dynamic and back. */
	function hasDynamicForm(type:IrType):Bool
		return switch type {
			case Function(arguments, result): partHasDynamicForm(result)
				&& arguments.all(partHasDynamicForm);
			default: partHasDynamicForm(type);
		};

	function partHasDynamicForm(type:IrType):Bool
		return switch type {
			case EnumTag(tag): boxedTags.exists(tag.name());
			default: true;
		};

	/** The arities of the targets that have an adapter of their own, in order. */
	function dispatchedArities():Array<Int> {
		var found:Array<Int> = [];
		for (target in targets)
			if (!direct.exists(target) && found.indexOf(targetArity(target)) < 0)
				found.push(targetArity(target));
		found.sort((left, right) -> left - right);
		return found;
	}

	/** The signatures the dispatcher of `arity` finds an invoker for, in order. */
	function dispatched(arity:Int):Array<Int>
		return [for (source in sources) if (source != -1 && !direct.exists(source)
			&& this.arity(source) == arity) source];

	/** The signatures `target` has an adapter of the pair for: those of its arity when either has no Dynamic form. */
	function directSources(target:Int):Array<Int>
		return [
			for (source in sources)
				if (source != target && source != -1 && arity(source) == targetArity(target)
				&& (direct.exists(source) || direct.exists(target))) source
		];

	function requireType(key:Int):IrType {
		var type = types.get(key);
		if (type == null)
			throw new InternalError('Missing Wasm GC closure source type $key');
		return type;
	}

	function requireTargetType(key:Int):IrType {
		var type = targetTypes.get(key);
		if (type == null)
			throw new InternalError('Missing Wasm GC closure target type $key');
		return type;
	}

	function targetArity(key:Int):Int
		return WasmClosureAdapterSupport.closureArity(targetTypes.get(key));

	function arity(key:Int):Int
		return WasmClosureAdapterSupport.closureArity(types.get(key));

	public function define(functions:Map<String, Int>, representation:WasmGcRepresentation,
			tableSlots:Map<String, Int>):Void {
		if (targets.length > 0) {
			defineIdentity(functions, tableSlots);
			defineArity(functions);
		}
		for (arity in dispatchedArities()) {
			var range = arityRanges.get(arity);
			var first = range == null ? 0 : range.first,
				count = range == null ? 0 : range.count,
				tableBase = module.tableElements.length;
			for (source in first...first + count) {
				var fnIndex = invokerFunctions.get(source);
				if (fnIndex == null)
					throw new InternalError('Missing Wasm GC closure invoker for signature $source');
				module.tableElements.push(fnIndex);
				defineInvoker(source, fnIndex, functions, representation);
			}
			if (count > 0)
				module.tableMin = module.tableElements.length;
			defineDispatcher(arity, functions, first, count, tableBase);
		}
		for (target in targets) {
			defineCast(target, functions, representation, tableSlots);
			if (!direct.exists(target))
				defineAdapter(target, functions, representation);
			for (source in directSources(target))
				definePairAdapter(source, target, functions, representation);
		}
	}

	function setBody(name:String, functions:Map<String, Int>, locals:Array<WasmLocal>,
			body:Array<WasmInstruction>):Void {
		var index = WasmModuleSupport.requiredFunctionIndex(functions, name);
		module.setFunction(index, new WasmFunction(name, module.functionType(index), locals, body));
	}

	/** Maps a closure's signature ID to its arity via one unsigned range check per dispatched arity (O(arities)). */
	function defineArity(functions:Map<String, Int>):Void {
		var body:Array<WasmInstruction> = [];
		for (arity in dispatchedArities()) {
			var range = arityRanges.get(arity);
			if (range == null || range.count == 0)
				continue;
			body.push(LocalGet(0));
			if (range.first != 0) {
				body.push(I32Const(range.first));
				body.push(I32Sub);
			}
			body.push(I32Const(range.count));
			body.push(I32LtU);
			body.push(If(null));
			body.push(I32Const(arity));
			body.push(Return);
			body.push(End);
		}
		body.push(I32Const(-1));
		setBody(ARITY_FUNCTION, functions, [], body);
	}

	/** Calls a closure with boxed arguments through the invoker of its signature in O(1) via `call_indirect`. */
	function defineDispatcher(arity:Int, functions:Map<String, Int>, first:Int, count:Int, tableBase:Int):Void {
		var name = WasmClosureAdapterSupport.dispatcherName(arity);
		if (count == 0) {
			setBody(name, functions, [], [Unreachable]);
			return;
		}
		var dispatcherIndex = WasmModuleSupport.requiredFunctionIndex(functions, name),
			boxedType = module.typeIndex(module.functionType(dispatcherIndex)),
			offsetLocal = arity + 1,
			body:Array<WasmInstruction> = [
				LocalGet(0),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				StructGet(plan.closureTypeIndex, WasmGcTypePlan.CLOSURE_SIGNATURE_FIELD)
			];
		if (first != 0) {
			body.push(I32Const(first));
			body.push(I32Sub);
		}
		body.push(LocalTee(offsetLocal));
		body.push(I32Const(count));
		body.push(I32LtU);
		body.push(If(null));
		for (index in 0...arity + 1)
			body.push(LocalGet(index));
		body.push(LocalGet(offsetLocal));
		if (tableBase != 0) {
			body.push(I32Const(tableBase));
			body.push(I32Add);
		}
		body.push(CallIndirect(boxedType));
		body.push(Return);
		body.push(End);
		// A cast adapts only the signatures the arity function lists.
		body.push(Unreachable);
		setBody(name, functions, [{type: I32}], body);
	}

	/** Unboxes the arguments to the source signature, calls the closure at it and boxes the result (null for Void). */
	function defineInvoker(source:Int, functionIndex:Int, functions:Map<String, Int>,
			representation:WasmGcRepresentation):Void {
		var arguments = WasmClosureAdapterSupport.closureArguments(requireType(source)),
			locals:Array<WasmLocal> = [];
		function allocateLocal(valueType:WasmValueType):Int {
			locals.push({type: valueType});
			return arguments.length + locals.length;
		}
		var lowering = representation.forFunction({allocateLocal: allocateLocal, exceptionTag: null, body: null}),
			result = WasmClosureAdapterSupport.closureResult(requireType(source)),
			body:Array<WasmInstruction> = [],
			converted = [
				for (index in 0...arguments.length)
					unbox(lowering, functions, allocateLocal, body, arguments[index], index + 1)
			],
			called = callOriginal(lowering, allocateLocal, body, source, converted);
		body.push(called < 0 ? RefNull(Any) : LocalGet(convert(lowering, functions, allocateLocal, body, result, Dyn,
			called)));
		module.setFunction(functionIndex, new WasmFunction(WasmClosureAdapterSupport.invokerName(source),
			module.functionType(functionIndex), locals, body));
	}

	/** Receives the original closure and the target's arguments; calls it through the dispatcher with them boxed. */
	function defineAdapter(target:Int, functions:Map<String, Int>, representation:WasmGcRepresentation):Void {
		var type = requireTargetType(target),
			arguments = WasmClosureAdapterSupport.closureArguments(type),
			result = WasmClosureAdapterSupport.closureResult(type),
			locals:Array<WasmLocal> = [];
		function allocateLocal(valueType:WasmValueType):Int {
			locals.push({type: valueType});
			return arguments.length + locals.length;
		}
		var lowering = representation.forFunction({allocateLocal: allocateLocal, exceptionTag: null, body: null}),
			body:Array<WasmInstruction> = [],
			boxed = [
				for (index in 0...arguments.length)
					convert(lowering, functions, allocateLocal, body, arguments[index], Dyn, index + 1)
			];
		body.push(LocalGet(0));
		for (local in boxed)
			body.push(LocalGet(local));
		body.push(Call(WasmModuleSupport.requiredFunctionIndex(functions,
			WasmClosureAdapterSupport.dispatcherName(arguments.length))));
		if (WasmClosureAdapterSupport.isVoid(result))
			body.push(Drop);
		else {
			var called = allocateLocal(plan.valueType(Dyn));
			body.push(LocalSet(called));
			body.push(LocalGet(unbox(lowering, functions, allocateLocal, body, result, called)));
		}
		setBody(adapterName(target), functions, locals, body);
	}

	/** Converts a boxed value to `type`. A Bool goes through Int, as `convert` gives one from an Int. */
	function unbox(lowering:WasmGcRepresentation, functions:Map<String, Int>, allocateLocal:(WasmValueType) -> Int,
			body:Array<WasmInstruction>, type:IrType, local:Int):Int
		return switch type {
			case Bool: convert(lowering, functions, allocateLocal, body, I32, Bool,
				convert(lowering, functions, allocateLocal, body, Dyn, I32, local));
			default: convert(lowering, functions, allocateLocal, body, Dyn, type, local);
		};

	/** A value's identity (`WasmClosureIdentity`): while it is a closure in an adapter's slot, the closure it adapts. */
	function defineIdentity(functions:Map<String, Int>, tableSlots:Map<String, Int>):Void {
		var closure = plan.closureTypeIndex,
			runs = WasmClosureIdentity.adapterSlots(tableSlots),
			body:Array<WasmInstruction> = runs.length == 0 ? [] : [
				Loop(null),
				LocalGet(0),
				RefTest({nullable: false, heap: Type(closure)}),
				If(null)
			].concat(WasmClosureIdentity.isAdapterSlot(runs, [
				LocalGet(0),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 0)
			], 2)).concat([
				If(null),
				LocalGet(0),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 1),
				LocalSet(0),
				Br(2),
				End,
				End,
				End
			]);
		body.push(LocalGet(0));
		var index = WasmModuleSupport.requiredFunctionIndex(functions, WasmClosureIdentity.FUNCTION);
		module.setFunction(index, new WasmFunction(WasmClosureIdentity.FUNCTION, module.functionType(index), [], body));
	}

	/** Returns the closure unchanged when it already has the target signature, else wraps it in an adapter. */
	function defineCast(target:Int, functions:Map<String, Int>, representation:WasmGcRepresentation,
			tableSlots:Map<String, Int>):Void {
		var closureType = plan.closureTypeIndex,
			signatureLocal = 1,
			body:Array<WasmInstruction> = [
				// A view is cast as the closure it adapts, so adapters never nest.
				LocalGet(0),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, WasmClosureIdentity.FUNCTION)),
				RefCast({nullable: false, heap: Type(closureType)}),
				LocalSet(0),
				LocalGet(0),
				StructGet(closureType, WasmGcTypePlan.CLOSURE_SIGNATURE_FIELD),
				LocalTee(signatureLocal),
				I32Const(target),
				I32Eq,
				If(null),
				LocalGet(0),
				Return,
				End
			];
		/** When `condition` holds, returns the closure in the adapter `adapter`. */
		function wrapWhen(condition:Array<WasmInstruction>, adapter:String):Void {
			var slot = tableSlots.get(adapter);
			if (slot == null)
				throw new InternalError('Wasm GC closure adapter $adapter has no table slot');
			body = body.concat(condition).concat([
				If(null),
				I32Const(slot * 2),
				LocalGet(0),
				I32Const(target),
				StructNew(closureType),
				Return,
				End
			]);
		}
		if (sources.indexOf(-1) >= 0)
			wrapWhen([LocalGet(signatureLocal), I32Const(-1), I32Eq],
				WasmDynamicCalls.varargsAdapterName(requireTargetType(target)));
		for (source in directSources(target))
			wrapWhen([LocalGet(signatureLocal), I32Const(source), I32Eq], pairAdapterName(source, target));
		if (!direct.exists(target))
			wrapWhen([
				LocalGet(signatureLocal),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, ARITY_FUNCTION)),
				I32Const(targetArity(target)),
				I32Eq
			], adapterName(target));
		// No closure of this arity can be converted, so the cast throws, as on HashLink and Wasm32.
		body = body.concat(representation.raiseFailure(WasmRuntimeFailure.InvalidCast) ?? []).concat([Unreachable]);
		setBody(castName(target), functions, [{type: I32}], body);
	}

	/** Receives the original closure and the target's arguments; converts each way through Dynamic where they differ. */
	function definePairAdapter(source:Int, target:Int, functions:Map<String, Int>,
			representation:WasmGcRepresentation):Void {
		var name = pairAdapterName(source, target),
			type:WasmFunctionType = module.functionType(WasmModuleSupport.requiredFunctionIndex(functions, name)),
			sourceType = types.get(source),
			targetType = targetTypes.get(target);
		var sourceArguments:Array<IrType> = [],
			sourceResult:IrType = Void,
			targetArguments:Array<IrType> = [],
			targetResult:IrType = Void;
		switch [sourceType, targetType] {
			case [Function(sa, sr), Function(ta, tr)]:
				sourceArguments = sa;
				sourceResult = sr;
				targetArguments = ta;
				targetResult = tr;
			default:
		}
		var locals:Array<WasmLocal> = [], nextLocal = type.parameters.length;
		function allocateLocal(valueType:WasmValueType):Int {
			locals.push({type: valueType});
			return nextLocal++;
		}
		var lowering = representation.forFunction({allocateLocal: allocateLocal, exceptionTag: null, body: null}),
			body:Array<WasmInstruction>;
		try {
			body = adapterBody(lowering, functions, allocateLocal, source, sourceArguments, sourceResult,
				targetArguments,
				targetResult);
		} catch (_:InternalError) {
			// A part with no Dynamic form converts to nothing but itself; a call at such a pair traps.
			locals = [];
			body = [Unreachable];
		}
		module.setFunction(WasmModuleSupport.requiredFunctionIndex(functions, name),
			new WasmFunction(name, type, locals, body));
	}

	function adapterBody(lowering:WasmGcRepresentation, functions:Map<String, Int>,
			allocateLocal:(WasmValueType) -> Int,
			source:Int,
			sourceArguments:Array<IrType>, sourceResult:IrType,
			targetArguments:Array<IrType>, targetResult:IrType):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [],
			converted = [
				for (index in 0...sourceArguments.length)
					convert(lowering, functions, allocateLocal, body, targetArguments[index], sourceArguments[index],
					index + 1)
			],
			result = callOriginal(lowering, allocateLocal, body, source, converted);
		if (!WasmClosureAdapterSupport.isVoid(targetResult)) {
			if (WasmClosureAdapterSupport.isVoid(sourceResult))
				for (instruction in lowering.zeroValue(targetResult))
					body.push(instruction);
			else
				body.push(LocalGet(convert(lowering, functions, allocateLocal, body, sourceResult,
					IrTypeTools.valueType(targetResult),
					result)));
		}
		body.push(Return);
		return body;
	}

	/** Calls the closure in local 0 at its own signature `source`; the local that holds the result, or -1 for Void. */
	function callOriginal(lowering:WasmGcRepresentation, allocateLocal:(WasmValueType) -> Int,
			body:Array<WasmInstruction>, source:Int, arguments:Array<Int>):Int {
		var type = requireType(source),
			sourceResult = WasmClosureAdapterSupport.closureResult(type),
			closure = allocateLocal(plan.valueType(Function([], Void))),
			result = WasmClosureAdapterSupport.isVoid(sourceResult)
				? -1 : allocateLocal(plan.valueType(IrTypeTools.valueType(sourceResult)));
		body.push(LocalGet(0));
		body.push(RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}));
		body.push(LocalSet(closure));
		for (instruction in handled(lowering.callClosure(signature(module, plan, type),
			instanceType(module, plan, type),
			[for (argument in WasmClosureAdapterSupport.closureArguments(type)) value(argument)], closure, result,
			arguments)))
			body.push(instruction);
		return result;
	}

	/** Converts a value between closure parameter or result types, through Dynamic when their Wasm types differ. */
	function convert(lowering:WasmGcRepresentation, functions:Map<String, Int>, allocateLocal:(WasmValueType) -> Int,
			body:Array<WasmInstruction>, from:IrType, to:IrType, local:Int):Int {
		// A sized number is held in its compute type, and boxes at its width (IrInstructions.toDynSized).
		var width = from;
		from = IrTypeTools.valueType(from);
		to = IrTypeTools.valueType(to);
		if (WasmClosureAdapterSupport.isI32ToBool(from, to)) {
			var result = allocateLocal(plan.valueType(Bool));
			body.push(LocalGet(local));
			body.push(I32Eqz);
			body.push(I32Eqz);
			body.push(LocalSet(result));
			return result;
		}
		var tagBoundary = switch [from, to] {
			case [EnumTag(_), _] | [_, EnumTag(_)]: true;
			default: false;
		};
		if (compiler.ir.IrVerifier.sameType(from, to)
			|| (!tagBoundary && runtime.EnumOf.enumEq(plan.valueType(from), plan.valueType(to))))
			return local;
		var boxed = local;
		if ((switch (from) {
			case Dyn: false;
			default: true;
		})) {
			boxed = allocateLocal(plan.valueType(Dyn));
			for (instruction in handled(lowering.toDynamic(value(width), boxed, local)))
				body.push(instruction);
		}
		if ((switch (to) {
			case Dyn: true;
			default: false;
		}))
			return boxed;
		var conversion = switch to {
			case Obj(nameSym): functions.get(ARGUMENT_CONVERSION_PREFIX + nameSym.name());
			default: null;
		};
		if (conversion != null) {
			var output = allocateLocal(plan.valueType(to));
			body.push(LocalGet(boxed));
			body.push(Call(conversion));
			body.push(LocalSet(output));
			return output;
		}
		// A reference cast traps on a value of another type; an argument a Dynamic call gives fails catchably instead, as
		// the conversion of a Wasm32 adapter and HashLink's dynamic call do.
		switch [to, plan.valueType(to)] {
			case [Obj(_) | Enum(_) | Array(_) | Iterator(_) | Bytes | ManagedBytes, Ref(reference)]:
				body.push(LocalGet(boxed));
				body.push(RefTest({nullable: true, heap: reference.heap}));
				body.push(I32Eqz);
				body.push(If(null));
				for (instruction in (lowering.raiseFailure(WasmRuntimeFailure.InvalidCast) ?? []).concat([Unreachable]))
					body.push(instruction);
				body.push(End);
			default:
		}
		var output = allocateLocal(plan.valueType(to));
		for (instruction in handled(lowering.safeCast(value(to), value(Dyn), output, boxed)))
			body.push(instruction);
		return output;
	}

	static function value(type:IrType):IrValue
		return new IrValue(-1, "closure-adapter-operand", type);

	static function handled(result:WasmLoweringResult):Array<WasmInstruction>
		return switch result {
			case Handled(instructions): instructions;
			case UseDefault: throw new InternalError("Wasm GC closure adapter conversion has no lowering");
		};
}
