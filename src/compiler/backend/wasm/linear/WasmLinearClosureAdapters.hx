package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.scalars.IrScalarArguments;

/**
 * Casts linear-memory closures by semantic signature. Static closures refer to immutable module
 * descriptors; bound closures keep their signature in the existing header. A Dynamic cast to a
 * different signature creates an adapter, as on the other runtimes (see `generate` for its shape).
 */
class WasmLinearClosureAdapters {
	public static inline final SIGNATURE_FUNCTION = "__haxeon_closure_signature";
	static inline final ARITY_FUNCTION = "__haxeon_closure_arity";

	public static function staticDescriptorKey(name:String, type:IrType):String
		return haxe.Json.stringify([name, IrTypeIdentity.text(type)]);

	final program:IrProgram;
	final signatureIds:Map<String, Int> = [];
	/** Signature ids run from 1 to this count. */
	var signatureCount = 0;
	final inlineEnums:Map<String, String> = [];

	/**
	 * The objects that hold an inline enum's packet: its storage, and each value object with a field that holds one. Only the
	 * storage itself has a Dynamic form, through its enum's escape providers (`toDynamic`, `fromDynamic`).
	 */
	final packetHolders:Map<String, Bool> = [];

	function new(program:IrProgram) {
		this.program = program;
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				inlineEnums.set(declaration.inlineStorage, declaration.name);
		for (object in program.objects)
			if (object.inlineEnum != null)
				packetHolders.set(object.name, true);
		var changed = true;
		while (changed) {
			changed = false;
			for (object in program.objects)
				if (object.isValue && !packetHolders.exists(object.name)
					&& Lambda.exists(object.fields, field -> holdsPacket(IrTypeTools.valueType(field.type)))) {
					packetHolders.set(object.name, true);
					changed = true;
				}
		}
	}

	public function signatureId(type:IrType):Int {
		var id = signatureIds.get(IrTypeIdentity.text(type));
		if (id == null)
			throw new InternalError('Unplanned Wasm32 closure signature ${compiler.ir.IrTypeIdentity.text(type)}');
		return id;
	}

	public function castName(type:IrType):String
		return '__haxeon_closure_cast_${signatureId(type)}';

	/** The one adapter of a target signature, whatever the source. */
	static function adapterName(target:Int):String
		return '__haxeon_closure_adapter_$target';

	static function invokerName(source:Int):String
		return '__haxeon_closure_invoker_$source';

	static function dispatcherName(arity:Int):String
		return '__haxeon_closure_invoke_$arity';

	/**
	 * Whether a closure of `type` can be boxed, and so reach a dispatcher: not a scalar closure, nor one that takes or gives
	 * one, nor one with a part that has no Dynamic form (a struct holding an inline enum's packet), which the verifier keeps
	 * from crossing a Dynamic or cast boundary. Such a signature has no invoker or adapter.
	 */
	function crossesDynamic(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				!IrScalarArguments.isPrivateClosureType(type) && crossesDynamic(result)
					&& !Lambda.exists(arguments, argument -> !crossesDynamic(argument));
			case Obj(nameSym) if (inlineEnums.exists(nameSym.name())): true;
			case _: !holdsPacket(type);
		};

	/** Whether a value of `type` holds an inline enum's packet, which only a value of the storage itself converts. */
	function holdsPacket(type:IrType):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				packetHolders.exists(name);
			case Nullable(inner), Array(inner), Iterator(inner): holdsPacket(inner);
			case Function(arguments, result): holdsPacket(result) || Lambda.exists(arguments, holdsPacket);
			default: false;
		};

	static function closureKey(type:IrType):String
		return IrTypeIdentity.text(type);

	static function arguments(type:IrType):Array<IrType>
		return switch type {
			case Function(arguments, _): arguments;
			default: [];
		};

	static function result(type:IrType):IrType
		return switch type {
			case Function(_, result): result;
			default: Void;
		};

	/**
	 * Plans the closure casts of a program, in code linear in its closure signatures rather than in their pairs.
	 *
	 * A cast to a target signature T returns a closure that already has T, wraps the varargs closure in T's varargs
	 * adapter, and wraps any other closure whose signature has T's arity in T's ONE adapter. That adapter boxes T's
	 * arguments to Dynamic and calls `__haxeon_closure_invoke_<arity>`, which switches on the closure's runtime
	 * signature to that source signature's invoker; the invoker unboxes the arguments to the source's types, calls the
	 * closure at its own signature and boxes the result, which the adapter converts to T's result. Each signature thus
	 * costs one cast, one adapter and one invoker, instead of one adapter per (source, target) pair of the same arity,
	 * which grew to over a million functions for ~2,000 signatures.
	 *
	 * Why every cast still finds its adapter: a closure's runtime signature is written only where the closure is made.
	 * That is a StaticClosure or InstanceClosure in a reachable function (collected below), an adapter made by a cast
	 * function here (its signature is that cast's target, and every target is planned as a source), or the varargs
	 * closure (-1, which the cast handles itself). Generated bodies that cast again (an invoker casting its receiver or
	 * a nested function argument, an adapter its result) add their targets, and the loop below runs until no body adds
	 * one. So every signature a cast can observe has an invoker and an arity entry, and every target has an adapter: the
	 * cast accepts exactly the (source, target) pairs of equal arity that the per-pair adapters accepted, without
	 * enumerating them. Any other signature (0 for a value that is not a closure) throws "Cannot cast" as before.
	 */
	public static function generate(program:IrProgram, scalarClosures:compiler.core.Symbol.SymbolMap<Bool>,
			entry:String,
			roots:Array<String>):WasmLinearClosureAdapters {
		var adapters = new WasmLinearClosureAdapters(program);
		if (Lambda.exists(program.functions, fn -> fn.name == SIGNATURE_FUNCTION))
			throw new InternalError("Linear Wasm closure adapters were generated twice for one program");
		// Every semantic signature a closure may have at runtime, which is also every signature cast to.
		var planned:Map<String, IrType> = [];
		var signatureTypes:Map<String, Bool> = [];
		function noteType(type:IrType):Void {
			switch type {
				case Function(args, result):
					var text = IrTypeIdentity.text(type);
					if (signatureTypes.exists(text))
						return;
					signatureTypes.set(text, true);
					for (arg in args)
						noteType(arg);
					noteType(result);
				case Array(element) | Iterator(element) | Nullable(element):
					noteType(element);
				default:
			}
		}
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, entry, roots);
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.InstanceClosure if (body.symbol(row).name == WasmDynamicCalls.VARARGS_TARGET):
					case IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
						var type = body.valueType(body.output(row));
						noteType(type);
						var typeId = compiler.core.Symbol.SymbolTable.known(IrTypeIdentity.text(type));
						if (reachable.exists(fn.symbol.symbolId())
							&& (typeId.isNone() || !scalarClosures.exists(typeId))
							&& adapters.crossesDynamic(type))
							planned.set(closureKey(type), type);
					case IrOpcode.SafeCast:
						var type = body.valueType(body.output(row));
						if (type.match(Function(_, _))) {
							noteType(type);
							if (reachable.exists(fn.symbol.symbolId()) && adapters.crossesDynamic(type))
								planned.set(closureKey(type), type);
						}
					case IrOpcode.TypeValue:
						var type = body.typeOperand(row);
						if (type.match(Function(_, _)))
							noteType(type);
					default:
				}
		}
		var orderedSignatures = [for (key in signatureTypes.keys()) key];
		orderedSignatures.sort(Reflect.compare);
		for (index in 0...orderedSignatures.length)
			adapters.signatureIds.set(orderedSignatures[index], index + 1);
		adapters.signatureCount = orderedSignatures.length;
		// Generated bodies cast nested function arguments and results, and an invoker casts its receiver: those
		// targets need their own cast, adapter and invoker. Each round builds only the signatures added since the last.
		var invokers = new SymbolMap<IrFunction>(), targetAdapters = new SymbolMap<IrFunction>();
		function noteCasts(fn:IrFunction):Bool {
			var added = false, body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.SafeCast) {
					var type = body.valueType(body.output(row));
					if (type.match(Function(_, _))) {
						var key = closureKey(type);
						if (!planned.exists(key) && adapters.crossesDynamic(type)) {
							planned.set(key, type);
							added = true;
						}
					}
				}
			return added;
		}
		var changed = true;
		while (changed) {
			changed = false;
			var keys = [for (key in planned.keys()) key];
			keys.sort(Reflect.compare);
			for (key in keys) {
				var type = planned.get(key);
				if (type == null)
					continue;
				var keyId = SymbolTable.intern(key);
				if (!invokers.exists(keyId)) {
					var fn = adapters.invoker(type);
					invokers.set(keyId, fn);
					if (noteCasts(fn))
						changed = true;
				}
				if (!targetAdapters.exists(keyId)) {
					var fn = adapters.adapter(type);
					targetAdapters.set(keyId, fn);
					if (noteCasts(fn))
						changed = true;
				}
			}
		}
		var keys = [for (key in planned.keys()) key];
		keys.sort(Reflect.compare);
		var varargs = reachable.exists(compiler.core.Symbol.SymbolTable.intern(WasmDynamicCalls.VARARGS_TARGET)),
			byArity:Map<Int, Array<IrType>> = [];
		for (key in keys) {
			var type = planned.get(key);
			if (type == null)
				continue;
			var arity = arguments(type).length;
			var list = byArity.get(arity);
			if (list == null) {
				list = [];
				byArity.set(arity, list);
			}
			list.push(type);
		}
		var arities = [for (arity in byArity.keys()) arity];
		arities.sort((left, right) -> left - right);
		if (adapters.boxesSized)
			IrInstructions.declareSizedBoxes(program.natives);
		program.functions.push(adapters.signatureQuery());
		adapters.rewriteSignatureChecks();
		program.functions.push(adapters.arityQuery(arities, byArity));
		for (arity in arities) {
			var sources = byArity.get(arity);
			if (sources != null)
				program.functions.push(adapters.dispatcher(arity, sources));
		}
		for (key in keys) {
			var keyId = SymbolTable.intern(key),
				invoker = invokers.get(keyId),
				targetAdapter = targetAdapters.get(keyId),
				type = planned.get(key);
			if (invoker == null || targetAdapter == null || type == null)
				continue;
			program.functions.push(invoker);
			program.functions.push(targetAdapter);
			program.functions.push(adapters.castFunction(type, varargs));
		}
		return adapters;
	}

	/** Whether `row` of `body` tests a value against a closure type given as a type value. */
	static function isTypeCheck(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 2
			&& body.symbol(row).name == "__closure_is_of_type";

	/** Checked erased writes compare the semantic closure signature. */
	public function rewriteSignatureChecks():Void {
		var helpers:Map<String, IrType> = [], rewritten:Array<IrFunction> = [], bodyBuilder = new IrBodyBuilder();
		for (fn in program.functions) {
			var source = fn.encodedBody(), types:Map<Int, IrType> = [], checks = false;
			for (row in source.rows())
				if (source.opcode(row) == IrOpcode.TypeValue)
					types.set(source.output(row), source.typeOperand(row));
			for (row in source.rows())
				if (isTypeCheck(source, row) && types.exists(source.operand(row, 1))) {
					checks = true;
					break;
				}
			if (!checks) {
				rewritten.push(fn);
				continue;
			}
			// A copy keeps value ids but not row numbers, so the rewrite walks the copy.
			var body = source.thaw(bodyBuilder), cursor = new IrBodyCursor(body);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var next = body.nextRow(row),
						type = isTypeCheck(body, row) ? types.get(body.operand(row, 1)) : null;
					if (type != null) {
						var name = "$wasm:closure-type-check:"
							+ compiler.core.TextDigest.sha256(IrTypeIdentity.text(type)).substr(0, 32);
						helpers.set(name, type);
						cursor.replace(block, row, IrOpcode.Call, IrSymbol.of(name).id, [body.operand(row, 0)]);
					}
					row = next;
				}
			}
			rewritten.push(IrFunction.ofOwnedBody(body));
		}
		var names = [for (name in helpers.keys()) name];
		names.sort(Reflect.compare);
		for (name in names) {
			var type = helpers.get(name);
			if (type == null)
				continue;
			var b = new IrBuilder(),
				value = b.argument("closure", Dyn),
				signature = b.call(SIGNATURE_FUNCTION, [value], I32);
			b.returnValue(b.equal(signature, b.constInt(signatureId(type))));
			rewritten.push(b.finish(name, Bool, GeneratedHelper));
		}
		program.functions = rewritten;
	}

	function signatureQuery():IrFunction {
		var builder = new IrBuilder();
		builder.argument("closure", Dyn);
		builder.returnValue(builder.constInt(0));
		return builder.finish(SIGNATURE_FUNCTION, I32, GeneratedHelper, null, false, Keep);
	}

	public function defineSignatureQuery(module:WasmModule, functions:Map<String, Int>):Void {
		var index = functions.get(SIGNATURE_FUNCTION);
		if (index == null)
			return;
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Const(1),
			I32And,
			If(null),
			LocalGet(0),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_SIGNATURE_OFFSET),
			Return,
			End,
			LocalGet(0),
			I32Load(0),
			I32Const(WasmLayout.CLOSURE_TYPE_ID),
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_SIGNATURE_OFFSET),
			Return
		];
		module.setFunction(index, new WasmFunction(SIGNATURE_FUNCTION, module.functionType(index), [], body));
	}

	/** Return an already matching closure; adapt one of another signature with the same arity at the cast. */
	function castFunction(targetType:IrType, varargs:Bool):IrFunction {
		var builder = new IrBuilder(),
			closure = builder.argument("closure", Dyn),
			signature = builder.call(SIGNATURE_FUNCTION, [closure], I32);
		var missing = builder.createBlock(), present = builder.createBlock();
		builder.branch(builder.equal(closure, builder.constNull(Dyn)), missing, present);
		builder.select(missing);
		builder.returnValue(closure);
		builder.select(present);
		function when(condition:IrValue, body:Void->Void):Void {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(condition, matched, next);
			builder.select(matched);
			body();
			builder.select(next);
		}
		when(builder.equal(signature, builder.constInt(signatureId(targetType))), () -> builder.returnValue(closure));
		if (varargs)
			when(builder.equal(signature, builder.constInt(-1)),
				() -> builder.returnValue(builder.toDyn(builder.instanceClosure(WasmDynamicCalls.varargsAdapterName(targetType),
				closure, targetType))));
		var arity = builder.call(ARITY_FUNCTION, [signature], I32);
		when(builder.equal(arity, builder.constInt(arguments(targetType).length)),
			() -> builder.returnValue(builder.toDyn(builder.instanceClosure(adapterName(signatureId(targetType)),
			closure,
			targetType))));
		builder.throwValue(builder.toDyn(builder.constString("Cannot cast to a function")));
		return builder.finish(castName(targetType), Dyn, ClosureCast(targetType), null, false, Reachable);
	}

	/** The arity of each planned source signature, or -1 for any other signature (and for 0, not a closure). */
	function arityQuery(arities:Array<Int>, byArity:Map<Int, Array<IrType>>):IrFunction {
		var builder = new IrBuilder(),
			signature = builder.argument("signature", I32),
			start = builder.currentBlock(),
			otherwise = builder.createBlock();
		builder.select(otherwise);
		builder.returnValue(builder.constInt(-1));
		var targets = [for (_ in 0...signatureCount + 1) otherwise];
		for (arity in arities) {
			var block = builder.createBlock();
			builder.select(block);
			builder.returnValue(builder.constInt(arity));
			var types = byArity.get(arity);
			if (types != null)
				for (type in types)
					targets[signatureId(type)] = block;
		}
		builder.select(start);
		builder.switchOn(signature, targets, otherwise);
		return builder.finish(ARITY_FUNCTION, I32, GeneratedHelper, null, false, Reachable);
	}

	/** Calls a closure with boxed arguments through the invoker of its runtime signature. */
	function dispatcher(arity:Int, sources:Array<IrType>):IrFunction {
		var builder = new IrBuilder(),
			closure = builder.argument("closure", Dyn),
			boxed = [for (index in 0...arity) builder.argument('argument$index', Dyn)],
			signature = builder.call(SIGNATURE_FUNCTION, [closure], I32),
			start = builder.currentBlock(),
			otherwise = builder.createBlock();
		builder.select(otherwise);
		// Unreachable for planned closures: a cast adapts only signatures the arity query lists for this arity.
		builder.throwValue(builder.toDyn(builder.constString('Cannot call a closure of unplanned signature with $arity arguments')));
		var targets = [for (_ in 0...signatureCount + 1) otherwise];
		for (type in sources) {
			var block = builder.createBlock();
			builder.select(block);
			builder.returnValue(builder.call(invokerName(signatureId(type)), [closure].concat(boxed), Dyn));
			targets[signatureId(type)] = block;
		}
		builder.select(start);
		builder.switchOn(signature, targets, otherwise);
		return builder.finish(dispatcherName(arity), Dyn, GeneratedHelper, null, false, Reachable);
	}

	/** Unboxes the arguments to the source signature, calls the closure at it and boxes the result (null for Void). */
	/** Whether an invoker boxes a sized result, which needs the sized box functions declared. */
	var boxesSized = false;

	function invoker(sourceType:IrType):IrFunction {
		var builder = new IrBuilder(),
			original = builder.argument("closure", Dyn),
			sourceArguments = arguments(sourceType),
			boxed = [
				for (index in 0...sourceArguments.length)
					builder.argument('argument$index', Dyn)
			],
			callee = builder.safeCast(original, sourceType),
			converted = [
				for (index in 0...sourceArguments.length)
					unbox(builder, boxed[index], sourceArguments[index])
			],
			sourceResult = result(sourceType),
			sized = IrTypeTools.isIntegerStorage(sourceResult),
			value = builder.callClosure(callee, converted, sourceResult);
		if (sized)
			boxesSized = true;
		builder.returnValue(isVoid(sourceResult) ? builder.constNull(Dyn) : IrTypeTools.isIntegerStorage(sourceResult)
			? IrInstructions.toDynSized(builder, value, sourceResult) : convert(builder, value, Dyn));
		return builder.finish(invokerName(signatureId(sourceType)), Dyn,
			ClosureAdapter(sourceType, Function([for (_ in sourceArguments) Dyn], Dyn)), null, false, Reachable);
	}

	/** Receives the original closure and the target's arguments; calls it through the dispatcher with them boxed. */
	function adapter(targetType:IrType):IrFunction {
		var builder = new IrBuilder(),
			original = builder.argument("closure", Dyn),
			targetArguments = arguments(targetType),
			values = [
				for (index in 0...targetArguments.length)
					builder.argument('argument$index', targetArguments[index])
			],
			boxed = [for (value in values) convert(builder, value, Dyn)],
			// A sized result is returned in its compute type (IrTypeTools.valueType).
			targetResult = IrTypeTools.valueType(result(targetType)),
			value = builder.call(dispatcherName(targetArguments.length), [original].concat(boxed), Dyn);
		switch targetResult {
			case Void:
				builder.returnValue(builder.constVoid());
			case Dyn:
				builder.returnValue(value);
			case I64 | F32 | EnumTag(_):
				// A Void source gives null, which these do not unbox: the target's zero, as the per-pair adapters gave.
				var missing = builder.createBlock(), present = builder.createBlock();
				builder.branch(builder.equal(value, builder.constNull(Dyn)), missing, present);
				builder.select(missing);
				builder.returnValue(zero(builder, targetResult));
				builder.select(present);
				builder.returnValue(unbox(builder, value, targetResult));
			default:
				// Int and Float unbox null to 0, Bool (below) to false and references to null.
				builder.returnValue(unbox(builder, value, targetResult));
		}
		return builder.finish(adapterName(signatureId(targetType)), result(targetType), ClosureVarargs(targetType),
			null,
			false, Reachable);
	}

	/**
	 * Converts a boxed value to a typed one. Bool goes through Int, which accepts Bool, Int and Float boxes and null:
	 * a per-pair adapter converted an Int argument or result to Bool by comparing it with 0, which this keeps.
	 */
	function unbox(builder:IrBuilder, value:IrValue, type:IrType):IrValue
		return switch type {
			case Dyn: value;
			case Bool: builder.equal(builder.equal(builder.safeCast(value, I32), builder.constInt(0)),
				builder.constBool(false));
			default: fromDynamic(builder, value, type);
		};

	static function isVoid(type:IrType):Bool
		return switch type {
			case Void: true;
			default: false;
		};

	function convert(builder:IrBuilder, value:IrValue, type:IrType):IrValue {
		if (Type.enumEq(value.type, type))
			return value;
		if ((switch (value.type) {
			case I32: true;
			default: false;
		}) && (switch (type) {
			case Bool: true;
			default: false;
		}))
			return builder.equal(builder.equal(value, builder.constInt(0)), builder.constBool(false));
		var dynamicValue = (switch (value.type) {
			case Dyn: true;
			default: false;
		}) ? value : toDynamic(builder, value);
		if ((switch (type) {
			case Dyn: true;
			default: false;
		}))
			return dynamicValue;
		return fromDynamic(builder, dynamicValue, type);
	}

	function toDynamic(builder:IrBuilder, value:IrValue):IrValue {
		switch value.type {
			case EnumTag(nameSym): var name = nameSym.name();
				return builder.call(IrEnumTagStorage.boxName(name), [value], Dyn);
			default:
		}
		var enumName = switch value.type {
			case Obj(nameSym): var name = nameSym.name();
				inlineEnums.get(name);
			default: null;
		};
		return enumName == null ? builder.toDyn(value) : builder.call(IrInlineEnumEscapes.boxName(enumName), [value],
			Dyn);
	}

	function fromDynamic(builder:IrBuilder, value:IrValue, type:IrType):IrValue {
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				return builder.call(IrEnumTagStorage.unboxName(name), [value], type);
			default:
		}
		var enumName = switch type {
			case Obj(nameSym): var name = nameSym.name();
				inlineEnums.get(name);
			default: null;
		};
		return enumName == null ? builder.safeCast(value, type) : builder.call(IrInlineEnumEscapes.unboxName(enumName),
			[value], type);
	}

	static function zero(builder:IrBuilder, type:IrType):IrValue
		return switch type {
			case I32: builder.constInt(0);
			case I64: builder.constInt(0, I64);
			case Bool: builder.constBool(false);
			case F32 | F64: builder.constFloat(0, type);
			default: builder.constNull(type);
		};
}
