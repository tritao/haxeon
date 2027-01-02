package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmTargetCache;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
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
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.enums.IrEnumTagLowering.IrTagEscapesPass;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.passes.objects.IrCheckedDynamicCasts;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import std.text.StringBuilder;

/** Adapts scalar closures only at Dynamic and exported host boundaries. */
class WasmScalarClosureEscapes {
	public static inline final RESTORE_CALL_PREFIX = "$wasm:closure-restore-call:";

	final program:IrProgram;
	final scalar:SymbolMap<Bool>;
	final inlineEnums:Map<String, String> = [];
	final optionalComponents:Map<String, String> = [];
	final nullableResults:Map<String, IrType> = [];
	final existingFunctions:Map<String, Bool> = [];
	final requestedOptionalBoxes:Map<String, Bool> = [];
	final requestedOptionalUnboxes:Map<String, Bool> = [];
	final adapters:Map<String, String> = [];
	final restorations:Map<String, String> = [];
	final signatureChecks:Map<String, String> = [];
	final generatedFunctions:Array<IrFunction> = [];
	final generatedObjects:Array<IrObject> = [];
	final generatedNatives:Array<IrNative> = [];
	final builder = new IrBodyBuilder();

	static function escapeMemoKey(pass:WasmScalarClosureEscapes, scalar:SymbolMap<Bool>, exports:Array<String>):String {
		var out = new StringBuilder();
		var scalarNames = [for (id in scalar.keys()) id.name()];
		std.Comparison.sort(scalarNames);
		for (name in scalarNames) {
			out.append("S:");
			out.append(name);
			out.append(";");
		}
		var enumKeys = [for (k in pass.inlineEnums.keys()) k];
		std.Comparison.sort(enumKeys);
		for (k in enumKeys) {
			out.append("E:");
			out.append(k);
			out.append("=");
			out.append(pass.inlineEnums.get(k) ?? "");
			out.append(";");
		}
		var optKeys = [for (k in pass.optionalComponents.keys()) k];
		std.Comparison.sort(optKeys);
		for (k in optKeys) {
			out.append("O:");
			out.append(k);
			out.append("=");
			out.append(pass.optionalComponents.get(k) ?? "");
			out.append(";");
		}
		var nullKeys = [for (k in pass.nullableResults.keys()) k];
		std.Comparison.sort(nullKeys);
		for (k in nullKeys) {
			var t = pass.nullableResults.get(k);
			out.append("N:");
			out.append(k);
			if (t != null) {
				out.append("=");
				out.append('${IrTypeIds.id(t)}');
			}
			out.append(";");
		}
		for (name in exports) {
			out.append("X:");
			out.append(name);
			out.append(";");
		}
		return out.toString();
	}

	public static function rewrite(program:IrProgram, scalar:SymbolMap<Bool>, exports:Array<String>,
			exportAdapters:Map<String, String>, ?targetGenerated:Array<IrFunction>,
			?cache:WasmTargetCache, checking:Bool = false):IrProgram {
		var pass = new WasmScalarClosureEscapes(program, scalar),
			result = new IrProgram(program.entryPoint);
		// What the target generates besides the escapes is rewritten with them (`WasmGcClosureAdapters.argumentConversions`).
		if (targetGenerated != null)
			for (fn in targetGenerated)
				pass.generatedFunctions.push(fn);
		var escapeMemo = cache == null ? null : cache.closureEscapes;
		if (escapeMemo != null)
			escapeMemo.begin(escapeMemoKey(pass, scalar, exports), checking);
		var exportSet:Null<Map<String, Bool>> = exports.length > 0 ? [for (name in exports) name => true] : null;
		result.functions = [for (fn in program.functions) {
			var isExport = exportSet != null && exportSet.exists(fn.name);
			var known = !isExport && escapeMemo != null ? escapeMemo.find(fn) : null;
			if (known != null) {
				known;
			} else {
				var rewritten = pass.rewriteFunction(fn);
				// Only cache untouched functions with zero adapter side effects; functions that adapt closures still run
				// so their adapters, restorations, objects and natives are registered identically.
				if (!isExport && escapeMemo != null && rewritten == fn)
					rewritten = escapeMemo.keep(fn, fn);
				// An exported function with an adapter is reached through it, so it must stay even when nothing calls it.
				if (isExport && pass.exportAdapter(fn, exportAdapters)) {
					var body = rewritten.encodedBody();
					if (body.retention != Reachable)
						rewritten = IrFunction.ofOwnedBody(body.thawAs(body.name, body.kind, body.result,
							body.inlineHint,
							Reachable, pass.builder));
				}
				rewritten;
			}
		}];
		result.objects = program.objects.copy();
		result.natives = program.natives.copy();
		var generatedCount = 0, objectCount = 0, hadGenerated = false;
		// An escape/restoration body can itself cross a function boundary. Process
		// those bodies and their varargs dependencies before either backend plans
		// signatures and table slots; each memoized helper is emitted only once.
		while (true) {
			var batch:Array<IrFunction> = [];
			while (generatedCount < pass.generatedFunctions.length)
				batch.push(pass.rewriteFunction(pass.generatedFunctions[generatedCount++]));
			while (objectCount < pass.generatedObjects.length)
				result.objects.push(pass.generatedObjects[objectCount++]);
			if (batch.length > 0) {
				hadGenerated = true;
				batch = IrValueInterfaceBoxes.rewrite(batch, result.objects, program.interfaces, program.createdClasses,
					result.functions);
				batch = IrCheckedDynamicCasts.rewrite(batch, result.objects, result.natives, true, result.functions);
				for (fn in batch)
					result.functions.push(pass.rewriteFunction(fn));
			}
			if (generatedCount < pass.generatedFunctions.length)
				continue;
			if (pass.emitMissingOptionalHelpers(result))
				continue;
			var missing = WasmDynamicCalls.missingVarargsAdapters(result.functions, program.enums);
			if (missing.length == 0)
				break;
			for (fn in missing)
				pass.generatedFunctions.push(fn);
		}
		for (native in pass.generatedNatives)
			result.natives.push(native);
		if (pass.boxesSized)
			IrInstructions.declareSizedBoxes(result.natives);
		result.cNatives = program.cNatives;
		var hasTypeTest = false;
		for (native in result.natives)
			if (native.name == "__std_is_of_type")
				hasTypeTest = true;
		if (!hasTypeTest && hadGenerated)
			result.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.keepFacts(program);
		if (cache != null) {
			var tagMemo = cache.escapedEnumTags;
			tagMemo.begin(WasmTargetCache.declarations(result), checking);
			var selected:Array<IrFunction> = [], needsTagPass = false;
			for (fn in result.functions)
				if (tagMemo.find(fn) == null) {
					selected.push(fn);
					if (!needsTagPass && (checking || mentionsEnumTag(fn)))
						needsTagPass = true;
				}
			if (selected.length > 0) {
				if (!needsTagPass) {
					for (fn in selected)
						tagMemo.keep(fn, fn);
				} else {
					var beforeCount = result.functions.length,
						before = result.functions.copy();
					IrTagEscapesPass.rewriteProgram(result, selected);
					for (index in 0...beforeCount) {
						var original = before[index];
						if (result.functions[index] == original)
							tagMemo.keep(original, original);
					}
				}
			}
		} else {
			compiler.ir.passes.enums.IrEnumTagLowering.escapes(result);
		}
		return result;
	}

	/** Whether `fn` has any value typed as `EnumTag(_)` (the only functions `IrBodyTagEscapes` can touch). */
	static function mentionsEnumTag(fn:IrFunction):Bool {
		var body = fn.encodedBody();
		for (index in 0...body.valueLimit()) {
			var value = compiler.ir.IrValueId.of(index);
			if (body.hasValue(value))
				switch body.valueType(value) {
					case EnumTag(_):
						return true;
					default:
				}
		}
		return false;
	}

	inline function isScalar(type:IrType):Bool {
		var id = SymbolTable.known(IrTypeIdentity.text(type));
		return !id.isNone() && scalar.exists(id);
	}

	function exportAdapter(fn:IrFunction, mappings:Map<String, String>):Bool {
		var needs = isScalar(fn.result);
		for (arg in fn.arguments)
			if (isScalar(arg.type))
				needs = true;
		if (!needs)
			return false;
		var name = "$wasm:export-closure:" + fn.name, b = new IrBuilder();
		var args:Array<IrValue> = [];
		for (arg in fn.arguments) {
			if (isScalar(arg.type)) {
				var value = b.argument(arg.name, Dyn);
				args.push(b.call(restoration(arg.type), [value], arg.type));
			} else
				args.push(b.argument(arg.name, arg.type));
		}
		var result = b.call(fn.name, args, fn.result), resultType = fn.result;
		if (isScalar(fn.result)) {
			result = b.call(adapter(fn.result), [result], Dyn);
			resultType = Dyn;
		}
		b.returnValue(result);
		generatedFunctions.push(b.finish(name, resultType, GeneratedHelper));
		mappings.set(fn.name, name);
		return true;
	}

	function new(program:IrProgram, scalar:SymbolMap<Bool>) {
		this.program = program;
		this.scalar = scalar;
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				inlineEnums.set(declaration.inlineStorage, declaration.name);
		for (object in program.objects) {
			if (object.optionalComponents != null)
				optionalComponents.set(object.name, object.optionalComponents);
			if (object.nullableResult != null)
				nullableResults.set(object.name, object.nullableResult);
		}
		for (fn in program.functions)
			existingFunctions.set(fn.name, true);
	}

	function emitMissingOptionalHelpers(result:IrProgram):Bool {
		var missingBoxes:Map<String, Bool> = [], missingUnboxes:Map<String, Bool> = [];
		for (name in requestedOptionalBoxes.keys()) {
			var fnName = IrOptionalValueFlow.boxName(name);
			if (!existingFunctions.exists(fnName)) {
				existingFunctions.set(fnName, true);
				missingBoxes.set(name, true);
			}
		}
		for (name in requestedOptionalUnboxes.keys()) {
			var fnName = IrOptionalValueFlow.unboxName(name);
			if (!existingFunctions.exists(fnName)) {
				existingFunctions.set(fnName, true);
				missingUnboxes.set(name, true);
			}
		}
		if (compiler.core.Maps.isEmpty(missingBoxes) && compiler.core.Maps.isEmpty(missingUnboxes))
			return false;
		var temp = new IrProgram(result.entryPoint);
		temp.objects = result.objects;
		temp.functions = IrOptionalValueFlow.appendHelpers([], result.objects, [], missingBoxes, missingUnboxes);
		temp = IrDynamicErasure.run(temp);
		for (fn in temp.functions)
			generatedFunctions.push(fn);
		return true;
	}

	static function functionType(type:IrType):Null<IrType>
		return switch type {
			case Function(_, _): type;
			case Nullable(inner): switch inner {
					case Function(_, _): inner;
					default: null;
				};
			default: null;
		};

	function needsAdapter(type:IrType):Bool {
		var signature = functionType(type);
		return signature != null
			&& (isScalar(type)
			|| isScalar(signature)
			|| hasInlineEnumSignature(signature)
			|| hasNullableCarrierSignature(signature));
	}

	function hasNullableCarrierSignature(type:IrType):Bool
		return switch type {
			case Function(arguments, result): arguments.any(isNullableCarrierType)
				|| isNullableCarrierType(result);
			default: false;
		};

	function isNullableCarrierType(type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				optionalComponents.exists(name) || nullableResults.exists(name);
			case Function(_, _): hasNullableCarrierSignature(type);
			default: false;
		};

	/** Reflection can synthesize a Dynamic closure escape after the language-level enum pass. */
	function hasInlineEnumSignature(type:IrType):Bool
		return switch type {
			case Function(arguments, result): arguments.any(isInlineEnumStorage)
				|| isInlineEnumStorage(result);
			default: false;
		};

	function isInlineEnumStorage(type:IrType):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				inlineEnums.exists(name);
			case EnumTag(_): true;
			default: false;
		};

	/** Whether a generated function boxes a sized result, which needs the sized box functions declared. */
	var boxesSized = false;

	function toDynamic(builder:IrBuilder, value:IrValue, type:IrType):IrValue {
		switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				var optValue = optionalComponents.get(name);
				if (optValue != null) {
					requestedOptionalBoxes.set(optValue, true);
					return builder.call(IrOptionalValueFlow.boxName(optValue), [value], Dyn);
				}
				var nullScalar = nullableResults.get(name);
				if (nullScalar != null) {
					var present = builder.fieldGet(value, IrNullableScalarFlow.RESULT_PRESENT, Bool),
						payload = builder.fieldGet(value, IrNullableScalarFlow.RESULT_PAYLOAD, nullScalar),
						yes = builder.createBlock(),
						no = builder.createBlock(),
						done = builder.createBlock();
					builder.branch(present, yes, no);
					builder.select(no);
					var nil = builder.constNull(Dyn), noBlock = builder.currentBlock().id;
					builder.jump(done);
					builder.select(yes);
					var boxed = IrInstructions.toDynSized(builder, payload, nullScalar),
						yesBlock = builder.currentBlock().id;
					builder.jump(done);
					builder.select(done);
					return builder.phi(Dyn, [{block: noBlock, value: nil}, {block: yesBlock, value: boxed}]);
				}
			default:
		}
		if (IrTypeTools.isIntegerStorage(type))
			boxesSized = true;
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				return builder.call(IrEnumTagStorage.boxName(name), [value], Dyn);
			default:
		}
		var enumName = switch type {
			case Obj(nameSym): var name = nameSym.name();
				inlineEnums.get(name);
			default: null;
		};
		return enumName == null ? IrInstructions.toDynSized(builder, value,
			type) : builder.call(IrInlineEnumEscapes.boxName(enumName), [value], Dyn);
	}

	function fromDynamic(builder:IrBuilder, value:IrValue, type:IrType):IrValue {
		switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				var optValue = optionalComponents.get(name);
				if (optValue != null) {
					requestedOptionalUnboxes.set(optValue, true);
					var absent = builder.createBlock(),
						present = builder.createBlock(),
						done = builder.createBlock();
					builder.branch(builder.equal(value, builder.constNull(Dyn)), absent, present);
					builder.select(absent);
					var nil = builder.constNull(Dyn), absentBlock = builder.currentBlock().id;
					builder.jump(done);
					builder.select(present);
					var checked = builder.toDyn(builder.safeCast(value, Obj(SymbolTable.intern(optValue))), Dyn),
						presentBlock = builder.currentBlock().id;
					builder.jump(done);
					builder.select(done);
					var validated = builder.phi(Dyn, [
						{block: absentBlock, value: nil},
						{block: presentBlock, value: checked}
					]);
					return builder.call(IrOptionalValueFlow.unboxName(optValue), [validated], type);
				}
				var nullScalar = nullableResults.get(name);
				if (nullScalar != null) {
					var pair = builder.valueInit(IrNullableScalarFlow.resultObjectName(nullScalar)),
						present = builder.createBlock(),
						done = builder.createBlock();
					builder.branch(builder.equal(value, builder.constNull(Dyn)), done, present);
					builder.select(present);
					var unboxed = builder.safeCast(value, nullScalar);
					builder.fieldSet(pair, IrNullableScalarFlow.RESULT_PRESENT, builder.constBool(true));
					builder.fieldSet(pair, IrNullableScalarFlow.RESULT_PAYLOAD, unboxed);
					builder.jump(done);
					builder.select(done);
					return pair;
				}
			default:
		}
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
		return enumName == null ? builder.safeCast(value,
			IrTypeTools.valueType(type)) : builder.call(IrInlineEnumEscapes.unboxName(enumName), [value], type);
	}

	/**
	 * `fn` with each scalar closure crossing a Dynamic boundary sent through its adapter: a signature test of one, a `ToDyn` of
	 * one and a `SafeCast` of Dynamic to one become calls. `fn` itself when it has none.
	 */
	function rewriteFunction(fn:IrFunction):IrFunction {
		var source = fn.encodedBody(), typeValues:Map<Int, IrType> = [];
		for (row in source.rows())
			if (source.opcode(row) == IrOpcode.TypeValue)
				typeValues.set(source.output(row), source.typeOperand(row));
		var adapts = false;
		for (row in source.rows())
			if (adaptedCall(source, row, typeValues) != null) {
				adapts = true;
				break;
			}
		if (!adapts)
			return fn;
		// A copy keeps value ids but not row numbers, so the rewrite walks the copy.
		var edit = IrBodyEdit.openCopy(source, builder),
			body = edit.acquire(builder),
			cursor = new IrBodyCursor(body);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), target = adaptedCall(body, row, typeValues);
				// The operand that crosses is the first: the closure tested, or the value converted.
				if (target != null)
					cursor.replace(block, row, IrOpcode.Call, IrSymbol.of(target).id, [body.operand(row, 0)]);
				row = next;
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/** The helper `row` of `body` becomes a call of, or null when it stays. */
	function adaptedCall(body:IrBody, row:Int, typeValues:Map<Int, IrType>):Null<String>
		return switch body.opcode(row) {
			case IrOpcode.Call if (body.operandCount(row) == 2 && body.symbol(row).name == "__closure_is_of_type"):
				var tested = typeValues.get(body.operand(row, 1));
				tested != null && needsAdapter(tested) ? signatureCheck(tested) : null;
			case IrOpcode.ToDyn:
				var type = body.valueType(body.operand(row, 0));
				needsAdapter(type) ? adapter(type) : null;
			case IrOpcode.SafeCast if (body.valueType(body.operand(row, 0)).match(Dyn)):
				var type = body.valueType(body.output(row));
				needsAdapter(type) ? restoration(type) : null;
			default: null;
		};

	/** The escape adapter's target identifies its original scalar closure signature. */
	function signatureCheck(type:IrType):String {
		var signature = functionType(type);
		if (signature == null)
			throw new InternalError('Expected closure signature, got $type');
		var key = IrTypeIdentity.text(signature),
			existing = signatureChecks.get(key);
		if (existing != null)
			return existing;
		var suffix = digest32(key),
			name = "$wasm:closure-signature-check:" + suffix,
			environment = "$wasm:closure-escape:" + suffix,
			invoke = "$wasm:closure-escape-call:" + suffix,
			arguments = switch signature {
				case Function(args, _): args;
				default: throw new InternalError("Expected closure signature");
			};
		signatureChecks.set(key, name);
		adapter(type);
		var b = new IrBuilder(),
			closure = b.argument("closure", Dyn),
			probeType:IrType = Function([Obj(SymbolTable.intern(environment))].concat([for (_ in arguments) Dyn]), Dyn),
			probe = b.staticClosure(invoke, probeType),
			found = b.call(receiverQuery("$wasm:closure-receiver:signature:" + suffix, Dyn, probeType),
				[closure, probe], Dyn);
		b.returnValue(b.equal(b.equal(found, b.constNull(Dyn)), b.constBool(false)));
		generatedFunctions.push(b.finish(name, Bool, GeneratedHelper));
		return name;
	}

	function receiverQuery(name:String, first:IrType, second:IrType):String {
		if (!generatedNatives.any(native -> native.name == name))
			generatedNatives.push({
				name: name,
				library: "haxeon_runtime",
				symbol: compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY,
				arguments: [first, second],
				result: Dyn
			});
		return name;
	}

	function adapter(type:IrType):String {
		var key = IrTypeIdentity.text(type), found = adapters.get(key);
		if (found != null)
			return found;
		switch type {
			case Nullable(inner):
				if (!(switch inner {
					case Function(_, _): true;
					default: false;
				}))
					throw new InternalError("Nullable scalar closure escape requires a function");
				var innerAdapter = adapter(inner),
					maker = "$wasm:closure-escape-nullable:" + digest32(key),
					b = new IrBuilder(),
					closure = b.argument("closure", type),
					missing = b.createBlock(),
					present = b.createBlock();
				adapters.set(key, maker);
				b.branch(b.equal(closure, b.constNull(type)), missing, present);
				b.select(missing);
				b.returnValue(b.constNull(Dyn));
				b.select(present);
				b.returnValue(b.call(innerAdapter, [b.safeCast(closure, inner)], Dyn));
				generatedFunctions.push(b.finish(maker, Dyn, GeneratedHelper));
				restoration(type);
				return maker;
			case Function(_, _):
			default:
				throw new InternalError("A scalar closure escape must have a function type");
		}
		var suffix = digest32(key),
			environment = "$wasm:closure-escape:" + suffix,
			invoke = "$wasm:closure-escape-call:" + suffix,
			maker = "$wasm:closure-escape-make:" + suffix,
			signature = switch type {
				case Function(arguments, result): {arguments: arguments, result: result};
				default: throw new InternalError("A scalar closure escape must have a function type");
			};
		adapters.set(key, maker);
		restoration(type);
		generatedObjects.push({
			name: environment,
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "closure", type: type}],
			methods: []
		});
		var call = new IrBuilder(),
			receiver = call.argument("receiver", Obj(SymbolTable.intern(environment))),
			arguments = [
				for (index in 0...signature.arguments.length)
					call.argument('argument$index', Dyn)
			],
			closure = call.fieldGet(receiver, "closure", type),
			adapted:Array<IrValue> = [];
		for (index in 0...arguments.length)
			adapted.push((switch (signature.arguments[index]) {
				case Dyn: true;
				default: false;
			}) ? arguments[index] : fromDynamic(call, arguments[index], signature.arguments[index]));
		var value = call.callClosure(closure, adapted, signature.result);
		call.returnValue((switch (signature.result) {
			case Void: true;
			default: false;
		}) ? call.constNull(Dyn) : (switch (signature.result) {
			case Dyn: true;
			default: false;
		}) ? value : toDynamic(call, value, signature.result));
		generatedFunctions.push(call.finish(invoke, Dyn, GeneratedHelper));
		var make = new IrBuilder(),
			original = make.argument("closure", type),
			missing = make.createBlock(),
			present = make.createBlock();
		make.branch(make.equal(original, make.constNull(type)), missing, present);
		make.select(missing);
		make.returnValue(make.constNull(Dyn));
		make.select(present);
		var restoredEnvironment = "$wasm:closure-restored:" + suffix,
			restoredInvoke = RESTORE_CALL_PREFIX + suffix,
			probeType:IrType = Function([Obj(SymbolTable.intern(restoredEnvironment))].concat(signature.arguments),
				signature.result),
			probe = make.staticClosure(restoredInvoke, probeType),
			matchedReceiver = make.call(receiverQuery("$wasm:closure-receiver:typed:" + suffix, type, probeType), [
				original,
				probe
			], Dyn),
			allocate = make.createBlock(),
			unwrap = make.createBlock(),
			erasedType:IrType = Function([for (_ in signature.arguments) Dyn], Dyn);
		make.branch(make.equal(matchedReceiver, make.constNull(Dyn)), allocate, unwrap);
		make.select(unwrap);
		make.returnValue(make.toDyn(make.fieldGet(make.safeCast(matchedReceiver,
			Obj(SymbolTable.intern(restoredEnvironment))), "closure",
			erasedType)));
		make.select(allocate);
		var captured = make.newObject(environment);
		make.fieldSet(captured, "closure", original);
		make.returnValue(make.toDyn(make.instanceClosure(invoke, captured, erasedType)));
		generatedFunctions.push(make.finish(maker, Dyn, GeneratedHelper));
		return maker;
	}

	/** A restored closure keeps the Dynamic call on its boundary while publishing the typed scalar ABI. */
	function restoration(type:IrType):String {
		var key = IrTypeIdentity.text(type), found = restorations.get(key);
		if (found != null)
			return found;
		switch type {
			case Nullable(inner):
				if (!(switch inner {
					case Function(_, _): true;
					default: false;
				}))
					throw new InternalError("Nullable scalar closure restoration requires a function");
				var innerRestoration = restoration(inner),
					maker = "$wasm:closure-restore-nullable:" + digest32(key),
					b = new IrBuilder(),
					closure = b.argument("closure", Dyn),
					missing = b.createBlock(),
					present = b.createBlock();
				restorations.set(key, maker);
				b.branch(b.equal(closure, b.constNull(Dyn)), missing, present);
				b.select(missing);
				b.returnValue(b.constNull(type));
				b.select(present);
				b.returnValue(b.safeCast(b.call(innerRestoration, [closure], inner), type));
				generatedFunctions.push(b.finish(maker, type, GeneratedHelper));
				return maker;
			case Function(_, _):
			default:
				throw new InternalError("A restored scalar closure must have a function type");
		}
		var suffix = digest32(key),
			environment = "$wasm:closure-restored:" + suffix,
			invoke = RESTORE_CALL_PREFIX + suffix,
			maker = "$wasm:closure-restore-make:" + suffix,
			signature = switch type {
				case Function(arguments, result): {arguments: arguments, result: result};
				default: throw new InternalError("A restored scalar closure must have a function type");
			},
				dynamicType:IrType = Function([for (_ in signature.arguments) Dyn], Dyn);
		restorations.set(key, maker);
		adapter(type);
		generatedObjects.push({
			name: environment,
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "closure", type: dynamicType}],
			methods: []
		});
		var call = new IrBuilder(),
			receiver = call.argument("receiver", Obj(SymbolTable.intern(environment))),
			arguments = [
				for (index in 0...signature.arguments.length)
					call.argument('argument$index', signature.arguments[index])
			],
			closure = call.fieldGet(receiver, "closure", dynamicType),
			boxed = [for (argument in arguments)
				(switch (argument.type) {
					case Dyn: true;
					default: false;
				})
					? argument : toDynamic(call, argument, argument.type)],
					value = call.callClosure(closure, boxed, Dyn);
		if ((switch (signature.result) {
			case Void: true;
			default: false;
		}))
			call.returnValue(call.constVoid());
		else
			call.returnValue((switch (signature.result) {
				case Dyn: true;
				default: false;
			}) ? value : fromDynamic(call, value, signature.result));
		generatedFunctions.push(call.finish(invoke, signature.result, WasmClosureRestore));
		var make = new IrBuilder(),
			original = make.argument("closure", Dyn),
			missing = make.createBlock(),
			present = make.createBlock();
		make.branch(make.equal(original, make.constNull(Dyn)), missing, present);
		make.select(missing);
		make.returnValue(make.constNull(type));
		make.select(present);
		var escapedEnvironment = "$wasm:closure-escape:" + suffix,
			escapedInvoke = "$wasm:closure-escape-call:" + suffix,
			probeType:IrType = Function([Obj(SymbolTable.intern(escapedEnvironment))]
				.concat([for (_ in signature.arguments) Dyn]), Dyn),
			probe = make.staticClosure(escapedInvoke, probeType),
			matchedReceiver = make.call(receiverQuery("$wasm:closure-receiver:erased:" + suffix, Dyn, probeType), [
				original,
				probe
			], Dyn),
			allocate = make.createBlock(),
			unwrap = make.createBlock();
		make.branch(make.equal(matchedReceiver, make.constNull(Dyn)), allocate, unwrap);
		make.select(unwrap);
		make.returnValue(make.fieldGet(make.safeCast(matchedReceiver, Obj(SymbolTable.intern(escapedEnvironment))),
			"closure", type));
		make.select(allocate);
		var decoded = make.safeCast(original, dynamicType),
			captured = make.newObject(environment);
		make.fieldSet(captured, "closure", decoded);
		make.returnValue(make.instanceClosure(invoke, captured, type));
		generatedFunctions.push(make.finish(maker, type, GeneratedHelper));
		return maker;
	}

	/** The first 32 hexadecimal digits of the SHA-256 of `text`. */
	static function digest32(text:String):String {
		var digest = compiler.core.TextDigest.sha256(text);
		return digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32));
	}
}
