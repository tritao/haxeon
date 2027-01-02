package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmClosureAdapterSupport;
import compiler.backend.wasm.WasmClosureAdapterSupport.WasmClosureDynamicBoundary;
import compiler.backend.wasm.WasmClosureIdentity;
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
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrReachability;

/**
 * Casts linear-memory closures by semantic signature. Static closures refer to immutable module
 * descriptors; bound closures keep their signature in the existing header. A Dynamic cast to a
 * different signature creates an adapter, as on the other runtimes (see `generate` for its shape).
 */
class WasmLinearClosureAdapters {
	public static inline final SIGNATURE_FUNCTION = "__haxeon_closure_signature";
	static inline final ARITY_FUNCTION = "__haxeon_closure_arity";

	public static function staticDescriptorKey(name:String, type:IrType):String
		return WasmClosureAdapterSupport.staticDescriptorKey(name, type);

	final program:IrProgram;
	final boundary:WasmClosureDynamicBoundary;
	final signatureIds:Map<String, Int> = [];
	/** Signature ids run from 1 to this count. */
	var signatureCount = 0;

	function new(program:IrProgram) {
		this.program = program;
		boundary = new WasmClosureDynamicBoundary(program);
	}

	public function signatureId(type:IrType):Int {
		var id = signatureIds.get(IrTypeIdentity.text(type));
		if (id == null)
			throw new InternalError('Unplanned Wasm32 closure signature ${compiler.ir.IrTypeIdentity.text(type)}');
		return id;
	}

	public function castName(type:IrType):String
		return WasmClosureAdapterSupport.castName(signatureId(type));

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
		if (program.functions.any(fn -> fn.name == SIGNATURE_FUNCTION))
			throw new InternalError("Linear Wasm closure adapters were generated twice for one program");
		// Every semantic signature a closure may have at runtime, which is also every signature cast to.
		var planned:Map<String, IrType> = [];
		var signatureTypes:Map<String, Bool> = [];
		// Include all virtual targets of reachable MethodCalls so closures/casts inside subclass overrides later retained
		// by WasmScalarAbi.retainVirtualTargets always have planned adapters and cast helpers.
		var reachable = virtualReachable(program, entry, roots);
		WasmClosureAdapterSupport.scanProgramClosures(program, reachable, scalarClosures,
			{onSignatureType: type -> WasmClosureAdapterSupport.noteClosureSignatureTypes(type, signatureTypes),
			onCreated: type -> {
				if (adapters.boundary.crossesDynamic(type))
					planned.set(WasmClosureAdapterSupport.closureKey(type), type);
			},
				onCastTarget: type -> {
			if (adapters.boundary.crossesDynamic(type))
				planned.set(WasmClosureAdapterSupport.closureKey(type), type);
		}
		});
		var orderedSignatures = [for (key in signatureTypes.keys()) key];
		std.Comparison.sort(orderedSignatures);
		for (index in 0...orderedSignatures.length)
			adapters.signatureIds.set(orderedSignatures[index], index + 1);
		adapters.signatureCount = orderedSignatures.length;
		// Generated bodies cast nested function arguments and results, and an invoker casts its receiver: those
		// targets need their own cast, adapter and invoker. Each round builds only the signatures added since the last.
		var invokers = new SymbolMap<IrFunction>(), targetAdapters = new SymbolMap<IrFunction>();
		var keys = WasmClosureAdapterSupport.expandPlannedSignatures(planned, adapters.boundary.crossesDynamic,
			(key, type) -> {
				var keyId = SymbolTable.intern(key), added:Array<IrFunction> = [];
				if (!invokers.exists(keyId)) {
					var fn = adapters.invoker(type);
					invokers.set(keyId, fn);
					added.push(fn);
				}
				if (!targetAdapters.exists(keyId)) {
					var fn = adapters.adapter(type);
					targetAdapters.set(keyId, fn);
					added.push(fn);
				}
				return added;
			});
		var varargs = reachable.exists(compiler.core.Symbol.SymbolTable.intern(WasmDynamicCalls.VARARGS_TARGET)),
			byArity:Map<Int, Array<IrType>> = [];
		for (key in keys) {
			var type = planned.get(key);
			if (type == null)
				continue;
			var arity = WasmClosureAdapterSupport.closureArguments(type).length;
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
		program.functions.push(identityQuery());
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
			var edit = IrBodyEdit.openCopy(source, bodyBuilder),
				body = edit.acquire(bodyBuilder),
				cursor = new IrBodyCursor(body);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var next = body.nextRow(row),
						type = isTypeCheck(body, row) ? types.get(body.operand(row, 1)) : null;
					if (type != null) {
						var name = "$wasm:closure-type-check:"
							+ digest32(IrTypeIdentity.text(type));
						helpers.set(name, type);
						cursor.replace(block, row, IrOpcode.Call, IrSymbol.of(name).id, [body.operand(row, 0)]);
					}
					row = next;
				}
			}
			if (edit.hasEdits())
				rewritten.push(IrFunction.ofOwnedBody(edit.take()));
			else {
				edit.discard();
				rewritten.push(fn);
			}
		}
		var names = [for (name in helpers.keys()) name];
		std.Comparison.sort(names);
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

	/** The placeholder of `WasmClosureIdentity.FUNCTION`, whose body `defineIdentity` writes once table slots are known. */
	static function identityQuery():IrFunction {
		var builder = new IrBuilder();
		builder.returnValue(builder.argument("closure", Dyn));
		return builder.finish(WasmClosureIdentity.FUNCTION, Dyn, GeneratedHelper, null, false, Keep);
	}

	/** A value's identity (`WasmClosureIdentity`): while it is a bound closure in an adapter's slot, the closure it adapts. */
	public function defineIdentity(module:WasmModule, functions:Map<String, Int>, tableSlots:Map<String, Int>):Void {
		var index = functions.get(WasmClosureIdentity.FUNCTION);
		if (index == null)
			return;
		var runs = WasmClosureIdentity.adapterSlots(tableSlots);
		if (runs.length == 0) {
			module.setFunction(index, new WasmFunction(WasmClosureIdentity.FUNCTION, module.functionType(index), [],
				[LocalGet(0)]));
			return;
		}
		// Null and static closures (tagged descriptor addresses) are themselves, as is any other object.
		var body:Array<WasmInstruction> = [
			Loop(null),
			LocalGet(0),
			I32Eqz,
			LocalGet(0),
			I32Const(1),
			I32And,
			I32Or,
			If(null),
			LocalGet(0),
			Return,
			End,
			LocalGet(0),
			I32Load(0),
			I32Const(WasmLayout.CLOSURE_TYPE_ID),
			I32Eq,
			I32Eqz,
			If(null),
			LocalGet(0),
			Return,
			End
		];
		for (instruction in WasmClosureIdentity.isAdapterSlot(runs, [
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET)
		], 1))
			body.push(instruction);
		var unwrap:Array<WasmInstruction> = [
			I32Eqz,
			If(null),
			LocalGet(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET),
			LocalSet(0),
			Br(0),
			End,
			Unreachable
		];
		for (instruction in unwrap)
			body.push(instruction);
		module.setFunction(index, new WasmFunction(WasmClosureIdentity.FUNCTION, module.functionType(index), [], body));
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
			// A view is cast as the closure it adapts, so adapters never nest.
			closure = builder.call(WasmClosureIdentity.FUNCTION, [builder.argument("closure", Dyn)], Dyn),
			signature = builder.call(SIGNATURE_FUNCTION, [closure], I32);
		var missing = builder.createBlock(), present = builder.createBlock();
		builder.branch(builder.equal(closure, builder.constNull(Dyn)), missing, present);
		builder.select(missing);
		builder.returnValue(closure);
		builder.select(present);
		function when(condition:IrValue, body:() -> Void):Void {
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
		when(builder.equal(arity, builder.constInt(WasmClosureAdapterSupport.closureArguments(targetType).length)),
			() -> builder.returnValue(builder.toDyn(builder.instanceClosure(WasmClosureAdapterSupport.adapterName(signatureId(targetType)),
			closure, targetType))));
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
			builder.returnValue(builder.call(WasmClosureAdapterSupport.invokerName(signatureId(type)),
				[closure].concat(boxed), Dyn));
			targets[signatureId(type)] = block;
		}
		builder.select(start);
		builder.switchOn(signature, targets, otherwise);
		return builder.finish(WasmClosureAdapterSupport.dispatcherName(arity), Dyn, GeneratedHelper, null, false,
			Reachable);
	}

	/** Unboxes the arguments to the source signature, calls the closure at it and boxes the result (null for Void). */
	/** Whether an invoker boxes a sized result, which needs the sized box functions declared. */
	var boxesSized = false;

	function invoker(sourceType:IrType):IrFunction {
		var builder = new IrBuilder(),
			original = builder.argument("closure", Dyn),
			sourceArguments = WasmClosureAdapterSupport.closureArguments(sourceType),
			boxed = [
				for (index in 0...sourceArguments.length)
					builder.argument('argument$index', Dyn)
			],
			callee = builder.safeCast(original, sourceType),
			converted = [
				for (index in 0...sourceArguments.length)
					WasmClosureAdapterSupport.unbox(builder, boxed[index], sourceArguments[index], boundary.inlineEnums)
			],
			sourceResult = WasmClosureAdapterSupport.closureResult(sourceType),
			sized = IrTypeTools.isIntegerStorage(sourceResult),
			value = builder.callClosure(callee, converted, sourceResult);
		if (sized)
			boxesSized = true;
		builder.returnValue(WasmClosureAdapterSupport.isVoid(sourceResult) ? builder.constNull(Dyn) : sized
			? IrInstructions.toDynSized(builder, value, sourceResult)
			: WasmClosureAdapterSupport.convert(builder, value, Dyn, boundary.inlineEnums));
		return builder.finish(WasmClosureAdapterSupport.invokerName(signatureId(sourceType)), Dyn,
			ClosureAdapter(sourceType, Function([for (_ in sourceArguments) Dyn], Dyn)), null, false, Reachable);
	}

	/** Receives the original closure and the target's arguments; calls it through the dispatcher with them boxed. */
	function adapter(targetType:IrType):IrFunction {
		var builder = new IrBuilder(),
			original = builder.argument("closure", Dyn),
			targetArguments = WasmClosureAdapterSupport.closureArguments(targetType),
			values = [
				for (index in 0...targetArguments.length)
					builder.argument('argument$index', targetArguments[index])
			],
			boxed = [
				for (value in values)
					WasmClosureAdapterSupport.convert(builder, value, Dyn, boundary.inlineEnums)
			],
			// A sized result is returned in its compute type (IrTypeTools.valueType).
			targetResult = IrTypeTools.valueType(WasmClosureAdapterSupport.closureResult(targetType)),
			value = builder.call(WasmClosureAdapterSupport.dispatcherName(targetArguments.length),
				[original].concat(boxed), Dyn);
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
				builder.returnValue(WasmClosureAdapterSupport.zero(builder, targetResult));
				builder.select(present);
				builder.returnValue(WasmClosureAdapterSupport.unbox(builder, value, targetResult,
					boundary.inlineEnums));
			default:
				// Int and Float unbox null to 0, Bool (below) to false and references to null.
				builder.returnValue(WasmClosureAdapterSupport.unbox(builder, value, targetResult,
					boundary.inlineEnums));
		}
		return builder.finish(WasmClosureAdapterSupport.adapterName(signatureId(targetType)),
			WasmClosureAdapterSupport.closureResult(targetType), ClosureVarargs(targetType), null, false, Reachable);
	}

	/**
	 * Reachable functions from `entry`/`roots`, closed over all virtual targets of reachable `MethodCall`s so
	 * subclass overrides retained later by `WasmScalarAbi.retainVirtualTargets` have their closure adapters planned.
	 */
	static function virtualReachable(program:IrProgram, entry:String, roots:Array<String>):SymbolMap<Bool> {
		var expandedRoots = roots.copy(),
			rootSet:Map<String, Bool> = [for (root in expandedRoots) root => true],
			objects:Map<String, compiler.ir.Ir.IrObject> = [for (object in program.objects) object.name => object],
			targetsByKey:Map<String, Array<String>> = [];
		function addTargets(owner:String, object:compiler.ir.Ir.IrObject):Void {
			for (method in object.methods) {
				var key = '$owner.${method.name}';
				var list = targetsByKey.get(key);
				if (list == null) {
					list = [];
					targetsByKey.set(key, list);
				}
				if (list.indexOf(method.functionName.name) < 0)
					list.push(method.functionName.name);
			}
		}
		for (object in program.objects) {
			var cursor:Null<compiler.ir.Ir.IrObject> = object, seen:Map<String, Bool> = [];
			while (cursor != null && !seen.exists(cursor.name)) {
				seen.set(cursor.name, true);
				addTargets(cursor.name, object);
				for (iface in cursor.interfaces)
					addTargets(iface, object);
				cursor = cursor.base == null ? null : objects.get(cursor.base);
			}
		}
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, entry, expandedRoots),
			changed = true;
		while (changed) {
			changed = false;
			for (fn in program.functions)
				if (reachable.exists(fn.symbol.symbolId())) {
					var body = fn.encodedBody();
					for (row in body.rows())
						if (body.opcode(row) == IrOpcode.MethodCall) {
							var owner = switch IrTypeTools.valueType(body.valueType(body.operand(row, 0))) {
								case Obj(sym): sym.name();
								default: null;
							};
							if (owner == null)
								continue;
							var targets = targetsByKey.get('$owner.${body.symbol(row).name}');
							if (targets != null)
								for (target in targets)
									if (!rootSet.exists(target)) {
										rootSet.set(target, true);
										expandedRoots.push(target);
										changed = true;
									}
						}
				}
			if (changed)
				reachable = IrReachability.withGeneratedRuntimeRoots(program, entry, expandedRoots);
		}
		return reachable;
	}

	/** The first 32 hexadecimal digits of the SHA-256 of `text`. */
	static function digest32(text:String):String {
		var digest = compiler.core.TextDigest.sha256(text);
		return digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32));
	}
}
