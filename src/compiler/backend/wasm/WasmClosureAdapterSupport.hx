package compiler.backend.wasm;

import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.core.JsonText;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.scalars.IrScalarArguments;

typedef WasmClosureScanCallbacks = {
	?onVarargs:(IrType) -> Void,
	?onCreated:(IrType) -> Void,
	?onCastTarget:(IrType) -> Void,
	?onSignatureType:(IrType) -> Void
}

/**
 * Tracks inline-enum storage objects and value objects that embed an inline enum's packet, answering whether a
 * closure type can legally cross a Dynamic/cast boundary on Wasm.
 */
class WasmClosureDynamicBoundary {
	public final inlineEnums:Map<String, String>;

	/**
	 * The objects that hold an inline enum's packet: its storage, and each value object with a field that holds one.
	 * Only the storage itself has a Dynamic form, through its enum's escape providers (`toDynamic`, `fromDynamic`).
	 */
	public final packetHolders:Map<String, Bool> = [];

	public function new(program:IrProgram) {
		inlineEnums = WasmClosureAdapterSupport.inlineEnumMap(program.enums);
		for (object in program.objects)
			if (object.inlineEnum != null || object.optionalComponents != null || object.nullableResult != null)
				packetHolders.set(object.name, true);
		var changed = true;
		while (changed) {
			changed = false;
			for (object in program.objects)
				if (object.isValue && !packetHolders.exists(object.name)
					&& object.fields.any(field -> holdsPacket(IrTypeTools.valueType(field.type)))) {
					packetHolders.set(object.name, true);
					changed = true;
				}
		}
	}

	/** Whether a value of `type` holds an inline enum's packet, which only a value of the storage itself converts. */
	public function holdsPacket(type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				packetHolders.exists(nameSym.name());
			case Nullable(inner), Array(inner), Iterator(inner):
				holdsPacket(inner);
			case Function(arguments, result):
				holdsPacket(result) || arguments.any(holdsPacket);
			default:
				false;
		};

	/**
	 * Whether a closure of `type` can be boxed, and so reach a dispatcher: not a scalar closure, nor one that takes or
	 * gives one, nor one with a part that has no Dynamic form (a struct holding an inline enum's packet), which the
	 * verifier keeps from crossing a Dynamic or cast boundary. Such a signature has no invoker or adapter.
	 */
	public function crossesDynamic(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				!IrScalarArguments.isPrivateClosureType(type) && crossesDynamic(result)
					&& !arguments.any(argument -> !crossesDynamic(argument));
			case Obj(nameSym) if (inlineEnums.exists(nameSym.name())):
				true;
			case _:
				!holdsPacket(type);
		};
}

/**
 * Shared closure-adapter naming, signature scanning, Dynamic-boundary analysis, fixed-point cast discovery, and IR
 * boxing/unboxing helpers used by the Linear32 and Wasm GC closure adapters and varargs adapters.
 */
class WasmClosureAdapterSupport {
	public static inline function castName(signatureId:Int):String
		return '__haxeon_closure_cast_$signatureId';

	/** What every cast adapter's name starts with, in either scheme (WasmClosureIdentity finds adapters by it). */
	public static inline final ADAPTER_PREFIX = "__haxeon_closure_adapter_";

	/** The single adapter of a target signature in the linear-in-signatures scheme. */
	public static inline function adapterName(target:Int):String
		return ADAPTER_PREFIX + target;

	/** The per-(source, target) adapter name in the Wasm GC scheme. */
	public static inline function pairAdapterName(source:Int, target:Int):String
		return ADAPTER_PREFIX + '${source}_$target';

	public static inline function invokerName(source:Int):String
		return '__haxeon_closure_invoker_$source';

	public static inline function dispatcherName(arity:Int):String
		return '__haxeon_closure_invoke_$arity';

	public static function staticDescriptorKey(name:String, type:IrType):String
		return JsonText.strings([name, IrTypeIdentity.text(type)]);

	public static inline function closureKey(type:IrType):String
		return IrTypeIdentity.text(type);

	public static function closureArguments(type:IrType):Array<IrType>
		return switch type {
			case Function(arguments, _): arguments;
			default: [];
		};

	public static function closureResult(type:IrType):IrType
		return switch type {
			case Function(_, result): result;
			default: Void;
		};

	public static function closureArity(type:Null<IrType>):Int
		return switch type {
			case Function(arguments, _): arguments.length;
			default: -1;
		};

	public static function isVoid(type:IrType):Bool
		return switch type {
			case Void: true;
			default: false;
		};

	public static function isI32ToBool(from:IrType, to:IrType):Bool
		return (switch from {
			case I32: true;
			default: false;
		}) && (switch to {
			case Bool: true;
			default: false;
		});

	public static function isScalarClosure(type:IrType, scalarClosures:SymbolMap<Bool>):Bool {
		var typeId = SymbolTable.known(IrTypeIdentity.text(type));
		return !typeId.isNone() && scalarClosures.exists(typeId);
	}

	/** Records every `Function` type reachable structurally from `type` into `signatureTypes`. */
	public static function noteClosureSignatureTypes(type:IrType, signatureTypes:Map<String, Bool>):Void {
		switch type {
			case Function(args, result):
				var text = IrTypeIdentity.text(type);
				if (signatureTypes.exists(text))
					return;
				signatureTypes.set(text, true);
				for (arg in args)
					noteClosureSignatureTypes(arg, signatureTypes);
				noteClosureSignatureTypes(result, signatureTypes);
			case Array(element) | Iterator(element) | Nullable(element):
				noteClosureSignatureTypes(element, signatureTypes);
			default:
		}
	}

	public static function inlineEnumMap(enums:Array<IrEnum>):Map<String, String> {
		var map:Map<String, String> = [];
		for (declaration in enums)
			if (declaration.inlineStorage != null)
				map.set(declaration.inlineStorage, declaration.name);
		return map;
	}

	/**
	 * Walks `program.functions` in order, reporting created closures, varargs closures, function `SafeCast` targets,
	 * and (when `onSignatureType` is supplied) every closure signature type appearing in the program.
	 */
	public static function scanProgramClosures(program:IrProgram, reachable:SymbolMap<Bool>,
			scalarClosures:SymbolMap<Bool>, callbacks:WasmClosureScanCallbacks):Void {
		var onVarargs = callbacks.onVarargs,
			onCreated = callbacks.onCreated,
			onCastTarget = callbacks.onCastTarget,
			onSignatureType = callbacks.onSignatureType;
		for (fn in program.functions) {
			var isReachable = reachable.exists(fn.symbol.symbolId());
			if (!isReachable && onSignatureType == null)
				continue;
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.InstanceClosure if (body.symbol(row).name == WasmDynamicCalls.VARARGS_TARGET):
						if (isReachable && onVarargs != null)
							onVarargs(body.valueType(body.output(row)));
					case IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
						var type = body.valueType(body.output(row));
						if (onSignatureType != null)
							onSignatureType(type);
						if (isReachable && onCreated != null && !isScalarClosure(type, scalarClosures))
							onCreated(type);
					case IrOpcode.SafeCast:
						var type = body.valueType(body.output(row));
						if (type.match(Function(_, _))) {
							if (onSignatureType != null)
								onSignatureType(type);
							if (isReachable && onCastTarget != null)
								onCastTarget(type);
						}
					case IrOpcode.TypeValue:
						if (onSignatureType != null) {
							var type = body.typeOperand(row);
							if (type.match(Function(_, _)))
								onSignatureType(type);
						}
					default:
				}
		}
	}

	/** Scans `fn` for `SafeCast`s to function types not yet in `planned`, returning whether any were added. */
	public static function noteGeneratedCasts(fn:IrFunction, planned:Map<String, IrType>,
			accept:(IrType) -> Bool):Bool {
		var added = false, body = fn.encodedBody();
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.SafeCast) {
				var type = body.valueType(body.output(row));
				if (type.match(Function(_, _))) {
					var key = closureKey(type);
					if (!planned.exists(key) && accept(type)) {
						planned.set(key, type);
						added = true;
					}
				}
			}
		return added;
	}

	/**
	 * Fixed-point signature discovery: repeatedly invokes `ensureForSignature` for every signature in `planned` (in
	 * deterministic key order) and adds any new function `SafeCast` targets emitted by the generated bodies until no
	 * new signature is discovered. Returns the final sorted keys of `planned`.
	 */
	public static function expandPlannedSignatures(planned:Map<String, IrType>, accept:(IrType) -> Bool,
			ensureForSignature:(key:String, type:IrType) -> Array<IrFunction>):Array<String> {
		var changed = true;
		while (changed) {
			changed = false;
			var keys = [for (key in planned.keys()) key];
			std.Comparison.sort(keys);
			for (key in keys) {
				var type = planned.get(key);
				if (type == null)
					continue;
				for (fn in ensureForSignature(key, type))
					if (noteGeneratedCasts(fn, planned, accept))
						changed = true;
			}
		}
		var keys = [for (key in planned.keys()) key];
		std.Comparison.sort(keys);
		return keys;
	}

	/**
	 * Converts a boxed value to a typed one. Bool goes through Int, which accepts Bool, Int and Float boxes and null:
	 * a per-pair adapter converted an Int argument or result to Bool by comparing it with 0, which this keeps.
	 */
	public static function unbox(builder:IrBuilder, value:IrValue, type:IrType,
			inlineEnums:Map<String, String>):IrValue
		return switch type {
			case Dyn: value;
			case Bool: builder.equal(builder.equal(builder.safeCast(value, I32), builder.constInt(0)),
				builder.constBool(false));
			default: fromDynamic(builder, value, type, inlineEnums);
		};

	public static function convert(builder:IrBuilder, value:IrValue, type:IrType,
			inlineEnums:Map<String, String>):IrValue {
		if (runtime.EnumOf.enumEq(value.type, type))
			return value;
		if (isI32ToBool(value.type, type))
			return builder.equal(builder.equal(value, builder.constInt(0)), builder.constBool(false));
		var dynamicValue = (switch value.type {
			case Dyn: true;
			default: false;
		}) ? value : toDynamic(builder, value, inlineEnums);
		if ((switch type {
			case Dyn: true;
			default: false;
		}))
			return dynamicValue;
		return fromDynamic(builder, dynamicValue, type, inlineEnums);
	}

	public static function toDynamic(builder:IrBuilder, value:IrValue, inlineEnums:Map<String, String>):IrValue {
		switch value.type {
			case EnumTag(nameSym):
				return builder.call(IrEnumTagStorage.boxName(nameSym.name()), [value], Dyn);
			default:
		}
		var enumName = switch value.type {
			case Obj(nameSym): inlineEnums.get(nameSym.name());
			default: null;
		};
		return enumName == null ? builder.toDyn(value) : builder.call(IrInlineEnumEscapes.boxName(enumName), [value],
			Dyn);
	}

	public static function fromDynamic(builder:IrBuilder, value:IrValue, type:IrType,
			inlineEnums:Map<String, String>):IrValue {
		switch type {
			case EnumTag(nameSym):
				return builder.call(IrEnumTagStorage.unboxName(nameSym.name()), [value], type);
			default:
		}
		var enumName = switch type {
			case Obj(nameSym): inlineEnums.get(nameSym.name());
			default: null;
		};
		return enumName == null ? builder.safeCast(value, type) : builder.call(IrInlineEnumEscapes.unboxName(enumName),
			[value], type);
	}

	public static function zero(builder:IrBuilder, type:IrType):IrValue
		return switch IrTypeTools.valueType(type) {
			case I32: builder.constInt(0);
			case I64: builder.constInt(0, I64);
			case Bool: builder.constBool(false);
			case F32 | F64: builder.constFloat(0, type);
			default: builder.constNull(type);
		};
}
