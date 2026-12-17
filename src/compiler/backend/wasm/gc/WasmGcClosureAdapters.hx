package compiler.backend.wasm.gc;

import compiler.core.InternalError;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;

import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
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
		return '__haxeon_closure_cast_$signature';

	static inline function adapterName(source:Int, target:Int):String
		return '__haxeon_closure_adapter_${source}_$target';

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
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.InstanceClosure if (body.symbol(row).name == WasmDynamicCalls.VARARGS_TARGET):
							adapters.types.set(-1, body.valueType(body.output(row)));
							created.set(-1, true);
						case IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
							var type = body.valueType(body.output(row));
							// Scalar closures reach Dynamic through a generated erased wrapper, not this boxed adapter ABI.
							var typeId = compiler.core.Symbol.SymbolTable.known(IrTypeIdentity.text(type));
							if (typeId.isNone() || !plan.scalarClosures.exists(typeId))
								note(type, created);
						case IrOpcode.SafeCast:
							var type = body.valueType(body.output(row));
							if (type.match(Function(_, _)))
								noteTarget(type);
						default:
					}
			}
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
		return switch targetTypes.get(key) {
			case Function(arguments, _): arguments.length;
			default: -1;
		};

	function arity(key:Int):Int
		return switch types.get(key) {
			case Function(arguments, _): arguments.length;
			default: -1;
		};

	public function define(functions:Map<String, Int>, representation:WasmGcRepresentation,
			tableSlots:Map<String, Int>):Void
		for (target in targets) {
			defineCast(target, functions, tableSlots);
			for (source in adaptable(target))
				if (source != -1)
					defineAdapter(source, target, functions, representation);
		}

	/** Returns the closure unchanged when it already has the target signature, else wraps it in an adapter. */
	function defineCast(target:Int, functions:Map<String, Int>, tableSlots:Map<String, Int>):Void {
		var closureType = plan.closureTypeIndex,
			signatureLocal = 1,
			body:Array<WasmInstruction> = [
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
			body = adapterBody(lowering, allocateLocal, source, sourceArguments, sourceResult, targetArguments,
				targetResult);
		} catch (_:InternalError) {
			// A value with no Dynamic form (a borrowed native pointer) cannot cross; such a cast traps.
			locals = [];
			body = [Unreachable];
		}
		module.setFunction(WasmModuleSupport.requiredFunctionIndex(functions, name),
			new WasmFunction(name, type, locals, body));
	}

	function adapterBody(lowering:WasmGcRepresentation, allocateLocal:WasmValueType->Int, source:Int,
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
				convert(lowering, allocateLocal, body, targetArguments[index], sourceArguments[index], index + 1)
		];
		var result = (switch (sourceResult) {
			case Void: true;
			default: false;
		}) ? -1 : allocateLocal(plan.valueType(IrTypeTools.valueType(sourceResult)));
		var sourceType = requireType(source);
		body = body.concat(handled(lowering.callClosure(signature(module, plan, sourceType),
			instanceType(module, plan, sourceType),
			[for (argument in sourceArguments) value(argument)], closure, result, converted)));
		if ((switch (targetResult) {
			case Void: false;
			default: true;
		})) {
			if ((switch (sourceResult) {
				case Void: true;
				default: false;
			}))
				body = body.concat(lowering.zeroValue(targetResult));
			else
				body.push(LocalGet(convert(lowering, allocateLocal, body, sourceResult,
					IrTypeTools.valueType(targetResult),
					result)));
		}
		body.push(Return);
		return body;
	}

	/** Converts a value between closure parameter or result types, through Dynamic when their Wasm types differ. */
	function convert(lowering:WasmGcRepresentation, allocateLocal:WasmValueType->Int, body:Array<WasmInstruction>,
			from:IrType, to:IrType, local:Int):Int {
		// A sized number is held in its compute type, and boxes at its width (IrInstructions.toDynSized).
		var width = from;
		from = IrTypeTools.valueType(from);
		to = IrTypeTools.valueType(to);
		if ((switch (from) {
			case I32: true;
			default: false;
		}) && (switch (to) {
			case Bool: true;
			default: false;
		})) {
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
