package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmClosureAdapterSupport;
import compiler.backend.wasm.WasmTargetCache;
import compiler.backend.wasm.WasmTargetCache.WasmDynamicCallSite;
import compiler.backend.wasm.WasmTargetCache.WasmDynamicCallSummary;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import std.text.StringBuilder;

/**
 * Normalize calls before either Wasm representation is chosen, without modifying cached frontend IR.
 * Dynamic calls adapt a checked callable to the call site's boxed signature. Typed calls only check null.
 * std.make_var_args captures its callback in an ordinary owning object. The resulting closure is marked
 * by its reserved target (linear) or signature -1 (GC); closure casts pack their arguments and call it
 * through VARARGS_CALL at its actual Array<Dynamic> signature, preserving omission versus explicit null.
 */
class WasmDynamicCalls {
	public static inline final VARARGS_TARGET = "__haxeon_varargs_target";
	public static inline final VARARGS_CALL = "__haxeon_varargs_call";
	static inline final CAPTURE = "__haxeon_varargs_capture";

	@:processWide("read-only empty safe-cast targets list")
	static final EMPTY_TYPES:Array<IrType> = [];
	@:processWide("read-only empty dynamic-call sites list")
	static final EMPTY_SITES:Array<WasmDynamicCallSite> = [];

	public static function callbackType():IrType
		return Function([Array(Dyn)], Dyn);

	static function cacheKey(isFunction:String, makers:Map<String, Bool>, enums:Array<IrEnum>):String {
		var out = new StringBuilder();
		out.append(isFunction);
		var makerNames = [for (name in makers.keys()) name];
		std.Comparison.sort(makerNames);
		for (name in makerNames) {
			out.append("|m:");
			out.append(name);
		}
		for (entry in enums) {
			var storage = entry.inlineStorage;
			if (storage != null) {
				out.append("|e:");
				out.append(entry.name);
				out.append("=");
				out.append(storage);
			}
		}
		return out.toString();
	}

	public static function run(program:IrProgram, ?cache:WasmTargetCache, checking:Bool = false):IrProgram {
		var result = new IrProgram(program.entryPoint).keepFacts(program);
		result.objects = program.objects.copy();
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.natives = program.natives.copy();
		result.cNatives = program.cNatives;
		var helpers = new SymbolMap<IrFunction>(),
			helperCount = 0,
			targets:Map<String, IrType> = [],
			varargs = false;
		var makers = [
			for (n in program.natives)
				if (n.library == "std" && n.symbol == "make_var_args") n.name => true
		];
		var isFunction = "__reflect_is_function";
		for (n in program.natives)
			if (n.symbol == isFunction)
				isFunction = n.name;
		var memo = cache == null ? null : cache.dynamicCalls;
		if (memo != null)
			memo.begin(cacheKey(isFunction, makers, program.enums), checking);
		var needsFunctionTest = false, builder:Null<IrBodyBuilder> = null;
		/** The helper a closure call of `signature` (Dynamic when `dynamicCall`) goes through, made on first use. */
		function helper(signature:IrType, dynamicCall:Bool):String {
			var sigText = IrTypeIdentity.text(signature),
				keyId = SymbolTable.intern((dynamicCall ? "dynamic:" : "typed:") + sigText),
				found = helpers.get(keyId);
			if (found != null)
				return found.name;
			var privateAbi = !dynamicCall
				&& compiler.ir.passes.scalars.IrScalarArguments.isPrivateClosureType(signature),
				count = helperCount++,
				baseName = privateAbi ? "$wasm:closure-check:" + count : "__haxeon_invoke_" + count,
				helperMemo = memo,
				made = helperMemo == null
					? callHelper(baseName, signature, dynamicCall, isFunction, privateAbi)
					: helperMemo.reuseHelper((dynamicCall ? "d:" : "t:") + baseName + ":" + sigText,
					() -> callHelper(baseName, signature, dynamicCall, isFunction, privateAbi));
			helpers.set(keyId, made);
			return made.name;
		}
		/** Checks whether replaying `sites` in order would produce the exact same helper names baked into a cached body. */
		function sitesMatch(sites:Array<WasmDynamicCallSite>):Bool {
			if (sites.length == 0)
				return true;
			var simulatedCount = helperCount,
				simulatedNew:Null<SymbolMap<String>> = null;
			for (site in sites) {
				var sigText = IrTypeIdentity.text(site.signature),
					keyId = SymbolTable.intern((site.dynamicCall ? "dynamic:" : "typed:") + sigText),
					existing = helpers.get(keyId),
					expected:String;
				if (existing != null) {
					expected = existing.name;
				} else {
					var known = simulatedNew == null ? null : simulatedNew.get(keyId);
					if (known != null) {
						expected = known;
					} else {
						var privateAbi = !site.dynamicCall
							&& compiler.ir.passes.scalars.IrScalarArguments.isPrivateClosureType(site.signature),
							count = simulatedCount++,
							baseName = privateAbi ? "$wasm:closure-check:" + count : "__haxeon_invoke_" + count;
						expected = privateAbi
							? compiler.ir.passes.scalars.IrScalarArguments.PREFIX + baseName : baseName;
						if (simulatedNew == null)
							simulatedNew = new SymbolMap<String>();
						simulatedNew.set(keyId, expected);
					}
				}
				if (expected != site.helperName)
					return false;
			}
			return true;
		}
		for (fn in program.functions) {
			if (memo != null) {
				var cached = memo.find(fn);
				if (cached != null && sitesMatch(cached.callSites)) {
					for (target in cached.safeCastTargets)
						targets.set(IrTypeIdentity.text(target), target);
					if (cached.usesVarargs)
						varargs = true;
					if (cached.needsFunctionTest)
						needsFunctionTest = true;
					for (site in cached.callSites) {
						if (site.dynamicCall)
							targets.set(IrTypeIdentity.text(site.signature), site.signature);
						helper(site.signature, site.dynamicCall);
					}
					result.functions.push(memo.keep(cached));
					continue;
				}
			}
			var source = fn.encodedBody(),
				rewrites = false,
				fnTargets:Null<Array<IrType>> = null;
			for (row in source.rows())
				switch source.opcode(row) {
					case IrOpcode.SafeCast:
						var type = source.valueType(source.output(row));
						if (type.match(Function(_, _))) {
							targets.set(IrTypeIdentity.text(type), type);
							if (memo != null) {
								if (fnTargets == null)
									fnTargets = [];
								fnTargets.push(type);
							}
						}
					case IrOpcode.CallClosure:
						rewrites = true;
					case IrOpcode.Call if (makers.exists(source.symbol(row).name)):
						rewrites = true;
					default:
				}
			if (!rewrites) {
				if (memo != null) {
					var summary:WasmDynamicCallSummary = {
						input: fn,
						output: fn,
						safeCastTargets: fnTargets ?? EMPTY_TYPES,
						callSites: EMPTY_SITES,
						usesVarargs: false,
						needsFunctionTest: false
					};
					result.functions.push(memo.keep(summary));
				} else {
					result.functions.push(fn);
				}
				continue;
			}
			// A copy keeps value ids but not row numbers, so the rewrite walks the copy.
			if (builder == null)
				builder = new IrBodyBuilder();
			var edit = IrBodyEdit.openCopy(source, builder),
				body = edit.acquire(builder),
				cursor = new IrBodyCursor(body),
				fnSites:Null<Array<WasmDynamicCallSite>> = null,
				fnUsesVarargs = false,
				fnNeedsFunctionTest = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var next = body.nextRow(row);
					switch body.opcode(row) {
						case IrOpcode.Call if (makers.exists(body.symbol(row).name)):
							varargs = true;
							fnUsesVarargs = true;
							var capture = cursor.value("wasm-call", Obj(SymbolTable.intern(CAPTURE))),
								closure = cursor.value("wasm-call", callbackType());
							cursor.at(block, row);
							cursor.emit(IrOpcode.NewObject, capture, IrSymbol.of(CAPTURE).id, []);
							cursor.emit(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of("callback").id,
								[capture, body.operand(row, 0)]);
							cursor.emit(IrOpcode.InstanceClosure, closure, IrSymbol.of(VARARGS_TARGET).id, [capture]);
							cursor.replace(block, row, IrOpcode.ToDyn, 0, [closure]);
						case IrOpcode.CallClosure:
							var closure = body.operand(row, 0),
								closureType = body.valueType(closure),
								arguments = [for (index in 1...body.operandCount(row)) body.operand(row, index)],
								dynamicCall = closureType.match(Dyn);
							var signature:IrType = dynamicCall ? Function([
								for (argument in arguments)
									body.valueType(argument)
							], body.valueType(body.output(row))) : closureType;
							if (dynamicCall) {
								needsFunctionTest = true;
								fnNeedsFunctionTest = true;
								targets.set(IrTypeIdentity.text(signature), signature);
							}
							var target = helper(signature, dynamicCall), callee = closure;
							if (memo != null) {
								if (fnSites == null)
									fnSites = [];
								fnSites.push({signature: signature, dynamicCall: dynamicCall, helperName: target});
							}
							if (dynamicCall) {
								callee = cursor.value("wasm-call", Dyn);
								cursor.at(block, row);
								cursor.emit(IrOpcode.ToDyn, callee, 0, [closure]);
							}
							cursor.replace(block, row, IrOpcode.Call, IrSymbol.of(target).id,
								[callee].concat(arguments));
						default:
					}
					row = next;
				}
			}
			var output = IrFunction.ofOwnedBody(edit.take());
			if (memo != null) {
				var summary:WasmDynamicCallSummary = {
					input: fn,
					output: output,
					safeCastTargets: fnTargets ?? EMPTY_TYPES,
					callSites: fnSites ?? EMPTY_SITES,
					usesVarargs: fnUsesVarargs,
					needsFunctionTest: fnNeedsFunctionTest
				};
				output = memo.keep(summary);
			}
			result.functions.push(output);
		}
		if (needsFunctionTest && !result.natives.any(n -> n.name == isFunction))
			result.natives.push({
				name: isFunction,
				library: "haxeon_runtime",
				symbol: "__reflect_is_function",
				arguments: [Dyn],
				result: Bool
			});
		if (varargs) {
			result.objects.push({
				name: CAPTURE,
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "callback", type: callbackType()}],
				methods: []
			});
			var buildTarget = () -> {
				var b = new IrBuilder(),
					capture = b.argument("capture", Obj(SymbolTable.intern(CAPTURE))),
					args = b.argument("arguments", Array(Dyn));
				b.returnValue(b.callClosure(b.fieldGet(capture, "callback", callbackType()), [args], Dyn));
				return b.finish(VARARGS_TARGET, Dyn, Ordinary);
			};
			result.functions.push(memo == null ? buildTarget() : memo.reuseHelper("v:" + VARARGS_TARGET, buildTarget));
			var names = [for (key in targets.keys()) key];
			std.Comparison.sort(names);
			for (key in names) {
				var target = targets.get(key);
				if (target != null) {
					var adapterName = varargsAdapterName(target);
					result.functions.push(memo == null
						? varargsAdapter(adapterName, target, program.enums)
						: memo.reuseHelper("va:" + adapterName,
						() -> varargsAdapter(adapterName, target, program.enums)));
				}
			}
			result.natives.push({
				name: VARARGS_CALL,
				library: "haxeon_runtime",
				symbol: VARARGS_CALL,
				arguments: [Dyn, Array(Dyn)],
				result: Dyn
			});
		}
		var keys = [for (key in helpers.keys()) key.name()];
		std.Comparison.sort(keys);
		for (key in keys) {
			var helper = helpers.get(SymbolTable.intern(key));
			if (helper != null)
				result.functions.push(helper);
		}
		return result;
	}

	/** Dependencies introduced by generated closure bodies belong to the same adapter plan. */
	public static function missingVarargsAdapters(functions:Array<IrFunction>, enums:Array<IrEnum>):Array<IrFunction> {
		if (!functions.any(fn -> fn.name == VARARGS_TARGET))
			return [];
		var names = [for (fn in functions) fn.name => true],
			targets:Map<String, IrType> = [];
		for (fn in functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.SafeCast) {
					var type = body.valueType(body.output(row));
					if (type.match(Function(_, _))) {
						var name = varargsAdapterName(type);
						if (!names.exists(name))
							targets.set(name, type);
					}
				}
		}
		var ordered = [for (name in targets.keys()) name];
		std.Comparison.sort(ordered);
		var adapters:Array<IrFunction> = [];
		for (name in ordered) {
			var target = targets.get(name);
			if (target != null)
				adapters.push(varargsAdapter(name, target, enums));
		}
		return adapters;
	}

	/** What every varargs adapter's name starts with (`WasmClosureIdentity`). */
	public static inline final VARARGS_ADAPTER_PREFIX = "__haxeon_varargs_adapter_";

	public static function varargsAdapterName(type:IrType):String
		return VARARGS_ADAPTER_PREFIX + IrTypeIdentity.text(type);

	public static function varargsAdapter(name:String, type:IrType, enums:Array<IrEnum>):IrFunction {
		var b = new IrBuilder(),
			original = b.argument("closure", Dyn),
			params:Array<IrType> = [],
			result:IrType = Void,
			inlineEnums = WasmClosureAdapterSupport.inlineEnumMap(enums);
		switch type {
			case Function(a, r):
				params = a;
				result = r;
			default:
				throw new InternalError("Invalid varargs adapter");
		}
		var values = [for (i in 0...params.length) b.argument("argument" + i, params[i])];
		var array = b.newArray(b.constInt(values.length), Array(Dyn));
		for (i in 0...values.length) {
			var index = b.constInt(i), value = (switch (values[i].type) {
				case Dyn: true;
				default: false;
			}) ? values[i] : WasmClosureAdapterSupport.toDynamic(b, values[i], inlineEnums);
			b.arraySet(array, index, value);
		}
		var called = b.call(VARARGS_CALL, [original, array], Dyn);
		b.returnValue(WasmClosureAdapterSupport.isVoid(result) ? b.constVoid() : (switch (result) {
			case Dyn: true;
			default: false;
		}) ? called : WasmClosureAdapterSupport.fromDynamic(b, called, IrTypeTools.valueType(result), inlineEnums));
		return b.finish(name, result, ClosureVarargs(type), null, false, Keep);
	}

	/**
	 * The helper named `name` a closure call of `type` goes through. With `privateAbi` it takes the scalar call ABI, which it has
	 * no reference-ABI function of: it is named as a copy in it of `name`, and declares it.
	 */
	static function callHelper(name:String, type:IrType, dynamicCall:Bool, isFunction:String,
			privateAbi:Bool):IrFunction {
		var b = new IrBuilder(),
			closure = b.argument("closure", dynamicCall ? Dyn : type),
			params:Array<IrType> = [],
			result:IrType = Void;
		switch type {
			case Function(a, r):
				params = a;
				result = r;
			default:
				throw new InternalError("Invalid closure signature");
		}
		var args = [for (i in 0...params.length) b.argument("argument" + i, params[i])];
		var missing = b.createBlock(), present = b.createBlock();
		b.branch(b.equal(closure, b.constNull(closure.type)), missing, present);
		b.select(missing);
		b.throwValue(b.toDyn(b.constString("Null access")));
		b.select(present);
		if (dynamicCall) {
			var callable = b.createBlock(), invalid = b.createBlock();
			b.branch(b.call(isFunction, [closure], Bool), callable, invalid);
			b.select(invalid);
			b.throwValue(b.toDyn(b.constString("Cannot call a non-function value")));
			b.select(callable);
		}
		b.returnValue(b.callClosure(dynamicCall ? b.safeCast(closure, type) : closure, args, result));
		return privateAbi
			? b.finish(compiler.ir.passes.scalars.IrScalarArguments.PREFIX + name, result,
			ScalarArguments(name, GeneratedHelper))
			: b.finish(name, result, Ordinary);
	}
}
