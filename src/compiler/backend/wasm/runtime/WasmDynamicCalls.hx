package compiler.backend.wasm.runtime;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;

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

	public static function callbackType():IrType
		return Function([Array(Dyn)], Dyn);

	public static function run(program:IrProgram):IrProgram {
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
		var needsFunctionTest = false, builder = new IrBodyBuilder();
		/** The helper a closure call of `signature` (Dynamic when `dynamicCall`) goes through, made on first use. */
		function helper(signature:IrType, dynamicCall:Bool):String {
			var keyId = SymbolTable.intern((dynamicCall ? "dynamic:" : "typed:") + IrTypeIdentity.text(signature)),
				found = helpers.get(keyId);
			if (found != null)
				return found.name;
			var privateAbi = !dynamicCall
				&& compiler.ir.passes.scalars.IrScalarArguments.isPrivateClosureType(signature),
				count = helperCount++,
				made = callHelper(privateAbi ? "$wasm:closure-check:" + count : "__haxeon_invoke_" + count, signature,
					dynamicCall, isFunction, privateAbi);
			helpers.set(keyId, made);
			return made.name;
		}
		for (fn in program.functions) {
			var source = fn.encodedBody(), rewrites = false;
			for (row in source.rows())
				switch source.opcode(row) {
					case IrOpcode.SafeCast:
						var type = source.valueType(source.output(row));
						if (type.match(Function(_, _)))
							targets.set(IrTypeIdentity.text(type), type);
					case IrOpcode.CallClosure:
						rewrites = true;
					case IrOpcode.Call if (makers.exists(source.symbol(row).name)):
						rewrites = true;
					default:
				}
			if (!rewrites) {
				result.functions.push(fn);
				continue;
			}
			// A copy keeps value ids but not row numbers, so the rewrite walks the copy.
			var body = source.thaw(builder), cursor = new IrBodyCursor(body);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var next = body.nextRow(row);
					switch body.opcode(row) {
						case IrOpcode.Call if (makers.exists(body.symbol(row).name)):
							varargs = true;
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
								targets.set(IrTypeIdentity.text(signature), signature);
							}
							var target = helper(signature, dynamicCall), callee = closure;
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
			result.functions.push(IrFunction.ofOwnedBody(body));
		}
		if (needsFunctionTest && !Lambda.exists(result.natives, n -> n.name == isFunction))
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
			var b = new IrBuilder(),
				capture = b.argument("capture", Obj(SymbolTable.intern(CAPTURE))),
				args = b.argument("arguments", Array(Dyn));
			b.returnValue(b.callClosure(b.fieldGet(capture, "callback", callbackType()), [args], Dyn));
			result.functions.push(b.finish(VARARGS_TARGET, Dyn, Ordinary));
			if (!Lambda.exists(result.natives, n -> n.name == "__array_alloc_ref"))
				result.natives.push({
					name: "__array_alloc_ref",
					library: "haxeon_runtime",
					symbol: "__array_alloc_ref",
					arguments: [I32],
					result: Array(Dyn)
				});
			var names = [for (key in targets.keys()) key];
			names.sort(Reflect.compare);
			for (key in names) {
				var target = targets.get(key);
				if (target != null)
					result.functions.push(varargsAdapter(varargsAdapterName(target), target, program.enums));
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
		keys.sort(Reflect.compare);
		for (key in keys) {
			var helper = helpers.get(SymbolTable.intern(key));
			if (helper != null)
				result.functions.push(helper);
		}
		return result;
	}

	/** Dependencies introduced by generated closure bodies belong to the same adapter plan. */
	public static function missingVarargsAdapters(functions:Array<IrFunction>, enums:Array<IrEnum>):Array<IrFunction> {
		if (!Lambda.exists(functions, fn -> fn.name == VARARGS_TARGET))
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
		ordered.sort(Reflect.compare);
		var adapters:Array<IrFunction> = [];
		for (name in ordered) {
			var target = targets.get(name);
			if (target != null)
				adapters.push(varargsAdapter(name, target, enums));
		}
		return adapters;
	}

	public static function varargsAdapterName(type:IrType):String
		return "__haxeon_varargs_adapter_" + IrTypeIdentity.text(type);

	public static function varargsAdapter(name:String, type:IrType, enums:Array<IrEnum>):IrFunction {
		var b = new IrBuilder(),
			original = b.argument("closure", Dyn),
			params:Array<IrType> = [],
			result:IrType = Void,
			inlineEnums:Map<String, String> = [];
		for (declaration in enums)
			if (declaration.inlineStorage != null)
				inlineEnums.set(declaration.inlineStorage, declaration.name);
		function toDynamic(value:IrValue):IrValue
			return switch value.type {
				case EnumTag(nameSym): var name = nameSym.name();
					b.call(IrEnumTagStorage.boxName(name), [value], Dyn);
				case Obj(storageSym): var storage = storageSym.name();
					var enumName = inlineEnums.get(storage);
					enumName != null ? b.call(IrInlineEnumEscapes.boxName(enumName), [value], Dyn) : b.toDyn(value);
				default: b.toDyn(value);
			};
		function fromDynamic(value:IrValue, target:IrType):IrValue
			return switch target {
				case EnumTag(nameSym): var name = nameSym.name();
					b.call(IrEnumTagStorage.unboxName(name), [value], target);
				case Obj(storageSym): var storage = storageSym.name();
					var enumName = inlineEnums.get(storage);
					enumName != null ? b.call(IrInlineEnumEscapes.unboxName(enumName), [value],
						target) : b.safeCast(value, target);
				default: b.safeCast(value, target);
			};
		switch type {
			case Function(a, r):
				params = a;
				result = r;
			default:
				throw new InternalError("Invalid varargs adapter");
		}
		var values = [for (i in 0...params.length) b.argument("argument" + i, params[i])];
		var array = b.call("__array_alloc_ref", [b.constInt(values.length)], Array(Dyn));
		for (i in 0...values.length) {
			var index = b.constInt(i), value = (switch (values[i].type) {
				case Dyn: true;
				default: false;
			}) ? values[i] : toDynamic(values[i]);
			b.arraySet(array, index, value);
		}
		var called = b.call(VARARGS_CALL, [original, array], Dyn);
		b.returnValue((switch (result) {
			case Void: true;
			default: false;
		}) ? b.constVoid() : (switch (result) {
			case Dyn: true;
			default: false;
		}) ? called : fromDynamic(called, IrTypeTools.valueType(result)));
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
