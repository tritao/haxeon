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
 */
class WasmGcClosureAdapters {
	final plan:WasmGcTypePlan;
	final module:WasmModule;
	final types:Map<Int, IrType> = [];
	final targetTypes:Map<Int, IrType> = [];
	final targets:Array<Int> = [];
	final sources:Array<Int> = [];

	function new(module:WasmModule, plan:WasmGcTypePlan) {
		this.module = module;
		this.plan = plan;
	}

	public static inline function castName(signature:Int):String
		return WasmClosureAdapterSupport.castName(signature);

	static inline function adapterName(source:Int, target:Int):String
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

	/**
	 * Reserves a cast function for every function type a reachable function casts to, and an adapter for every
	 * signature a closure of the same arity may have been created with. Adapters take table slots, so this runs
	 * before the table is built; `define` fills the bodies.
	 */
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
		if (Lambda.count(boxedValues) > 0)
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
		names.sort(Reflect.compare);
		return [for (name in names) {
			var builder = new IrBuilder(), type:IrType = Obj(compiler.core.Symbol.SymbolTable.intern(name));
			builder.returnValue(builder.safeCast(builder.argument("value", Dyn), type));
			builder.finish(ARGUMENT_CONVERSION_PREFIX + name, type, GeneratedHelper, null, false, Keep);
		}];
	}

	public static function reserve(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>,
			program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):WasmGcClosureAdapters {
		var adapters = new WasmGcClosureAdapters(module, plan),
			created:Map<Int, Bool> = [],
			castTo:Map<Int, Bool> = [];
		function note(type:IrType, into:Map<Int, Bool>):Void {
			var key = signatureId(plan, type);
			if (!adapters.types.exists(key))
				adapters.types.set(key, type);
			into.set(key, true);
		}
		function noteTarget(type:IrType):Void {
			var key = signatureId(plan, type);
			adapters.targetTypes.set(key, type);
			castTo.set(key, true);
		}
		WasmClosureAdapterSupport.scanProgramClosures(program, reachable, plan.scalarClosures, {onVarargs: type -> {
			adapters.types.set(-1, type);
			created.set(-1, true);
		},
			onCreated: type -> note(type, created),
			onCastTarget: noteTarget});
		// An adapted closure has its target's signature and may be cast again.
		for (key in castTo.keys())
			note(adapters.requireTargetType(key), created);
		for (key in castTo.keys())
			adapters.targets.push(key);
		for (key in created.keys())
			adapters.sources.push(key);
		adapters.targets.sort((left, right) -> left - right);
		adapters.sources.sort((left, right) -> left - right);
		var closure = plan.valueType(Function([], Void));
		if (adapters.targets.length > 0)
			functions.set(WasmClosureIdentity.FUNCTION,
				module.addFunction(new WasmFunction(WasmClosureIdentity.FUNCTION, {
					parameters: [Ref({nullable: true, heap: Any})],
					results: [Ref({nullable: true, heap: Any})]
				})));
		for (target in adapters.targets) {
			functions.set(castName(target), module.addFunction(new WasmFunction(castName(target), {
				parameters: [closure],
				results: [closure]
			})));
			for (source in adapters.adaptable(target)) {
				var name = adapterName(source, target);
				functions.set(name,
					source == -1 ? WasmModuleSupport.requiredFunctionIndex(functions,
					WasmDynamicCalls.varargsAdapterName(adapters.requireTargetType(target)))
					: module.addFunction(new WasmFunction(name,
					module.functionTypeAt(instanceType(module, plan, adapters.requireTargetType(target))))));
			}
		}
		return adapters;
	}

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

	/** Created signatures a closure cast to `target` may have and needs adapting from: other ones of the same arity. */
	function adaptable(target:Int):Array<Int>
		return [
			for (source in sources)
				if (source != target && (source == -1 || arity(source) == targetArity(target))) source
		];

	function targetArity(key:Int):Int
		return WasmClosureAdapterSupport.closureArity(targetTypes.get(key));

	function arity(key:Int):Int
		return WasmClosureAdapterSupport.closureArity(types.get(key));

	public function define(functions:Map<String, Int>, representation:WasmGcRepresentation,
			tableSlots:Map<String, Int>):Void {
		if (targets.length > 0)
			defineIdentity(functions, tableSlots);
		for (target in targets) {
			defineCast(target, functions, tableSlots);
			for (source in adaptable(target))
				if (source != -1)
					defineAdapter(source, target, functions, representation);
		}
	}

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
	function defineCast(target:Int, functions:Map<String, Int>, tableSlots:Map<String, Int>):Void {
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
		for (source in adaptable(target)) {
			var slot = tableSlots.get(source == -1
				? WasmDynamicCalls.varargsAdapterName(requireTargetType(target)) : adapterName(source, target));
			if (slot == null)
				throw new InternalError('Wasm GC closure adapter ${adapterName(source, target)} has no table slot');
			body = body.concat([
				LocalGet(signatureLocal),
				I32Const(source),
				I32Eq,
				If(null),
				I32Const(slot * 2),
				LocalGet(0),
				I32Const(target),
				StructNew(closureType),
				Return,
				End
			]);
		}
		// No closure of this arity can be converted, as a failed reference cast traps.
		body.push(Unreachable);
		var name = castName(target);
		module.setFunction(WasmModuleSupport.requiredFunctionIndex(functions, name),
			new WasmFunction(name, module.functionType(WasmModuleSupport.requiredFunctionIndex(functions, name)), [
				{
					type: I32
				}
			], body));
	}

	/** Receives the original closure and the target's arguments; converts each way through Dynamic where they differ. */
	function defineAdapter(source:Int, target:Int, functions:Map<String, Int>,
			representation:WasmGcRepresentation):Void {
		var name = adapterName(source, target),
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
			// A value with no Dynamic form (a borrowed native pointer) cannot cross; such a cast traps.
			locals = [];
			body = [Unreachable];
		}
		module.setFunction(WasmModuleSupport.requiredFunctionIndex(functions, name),
			new WasmFunction(name, type, locals, body));
	}

	function adapterBody(lowering:WasmGcRepresentation, functions:Map<String, Int>, allocateLocal:WasmValueType->Int,
			source:Int,
			sourceArguments:Array<IrType>, sourceResult:IrType,
			targetArguments:Array<IrType>, targetResult:IrType):Array<WasmInstruction> {
		var closure = allocateLocal(plan.valueType(Function([], Void))),
			body:Array<WasmInstruction> = [
				LocalGet(0),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				LocalSet(closure)
			];
		var converted = [
			for (index in 0...sourceArguments.length)
				convert(lowering, functions, allocateLocal, body, targetArguments[index], sourceArguments[index],
				index + 1)
		];
		var result = WasmClosureAdapterSupport.isVoid(sourceResult)
			? -1 : allocateLocal(plan.valueType(IrTypeTools.valueType(sourceResult)));
		var sourceType = requireType(source);
		body = body.concat(handled(lowering.callClosure(signature(module, plan, sourceType),
			instanceType(module, plan, sourceType),
			[for (argument in sourceArguments) value(argument)], closure, result, converted)));
		if (!WasmClosureAdapterSupport.isVoid(targetResult)) {
			if (WasmClosureAdapterSupport.isVoid(sourceResult))
				body = body.concat(lowering.zeroValue(targetResult));
			else
				body.push(LocalGet(convert(lowering, functions, allocateLocal, body, sourceResult,
					IrTypeTools.valueType(targetResult),
					result)));
		}
		body.push(Return);
		return body;
	}

	/** Converts a value between closure parameter or result types, through Dynamic when their Wasm types differ. */
	function convert(lowering:WasmGcRepresentation, functions:Map<String, Int>, allocateLocal:WasmValueType->Int,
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
			|| (!tagBoundary && Type.enumEq(plan.valueType(from), plan.valueType(to))))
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
