package compiler.ir.passes.arrays;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.TargetCapabilities;

/** Per-element constructors for inline arrays and checked dynamic-array conversions. */
class IrValueArrayFactory {
	public final element:IrType;
	public final layout:IrValueArrayLayout;
	public final helpers:IrValueArraySlotHelpers;
	public final bridge:IrValueArrayBridge;

	final suffix:String;

	public function new(objects:IrObjectTable, element:IrType, pointerBits:Int, target:IrValueLaneTarget,
			slotNamespace:Int, ?enums:Array<IrEnum>) {
		this.element = element;
		layout = new IrValueArrayLayout(objects, element, pointerBits, target, enums);
		helpers = new IrValueArraySlotHelpers(slotNamespace, element, layout.lanes);
		bridge = new IrValueArrayBridge(element, layout.storage, objects, helpers);
		suffix = std.encoding.Base64.encode(IrTypeCodec.encode(element));
	}

	/** Value-array factory configured from an immutable `TargetCapabilities` descriptor. */
	public static function forCapabilities(objects:IrObjectTable, element:IrType, capabilities:TargetCapabilities,
			slotNamespace:Int, ?enums:Array<IrEnum>):IrValueArrayFactory
		return new IrValueArrayFactory(objects, element, capabilities.pointerBits, capabilities.lanes(), slotNamespace,
			enums);

	public function allocateName():String
		return "$value-array:allocate:" + suffix;

	public function retypeName():String
		return "$value-array:retype:" + suffix;

	public function rangeNativeName(operation:String):String
		return "$value-array:native-" + operation + ":" + suffix;

	function allocNative():String
		return "$value-array:native-allocate:" + suffix;

	function setBridgeNative():String
		return "$value-array:native-bridge:" + suffix;

	function retypeNative():String
		return "$value-array:native-retype:" + suffix;

	/** Generate these before requesting the slot helpers, which collect the access primitives they use. */
	public function functions():Array<IrFunction> {
		var result:Array<IrFunction> = [];
		emit((name, build) -> result.push(build()));
		return result;
	}

	public function emit(add:(name:String, build:() -> IrFunction) -> Void):Void {
		var arrayType:IrType = Array(element);
		add(allocateName(), () -> {
			var builder = new IrBuilder(),
				length = builder.argument("length", I32),
				args = layoutArguments(builder),
				array = builder.call(allocNative(), [length].concat(args), arrayType);
			builder.call(setBridgeNative(), [array].concat(closures(builder)), Void);
			builder.returnValue(array);
			builder.finish(allocateName(), arrayType, Provider(element, ProviderOperation.ValueArrayAllocate));
		});
		add(retypeName(), () -> {
			var retype = new IrBuilder(),
				input = retype.argument("array", Array(Dyn)),
				retyped = retype.call(retypeNative(), [input].concat(layoutArguments(retype)).concat(closures(retype)),
					arrayType);
			retype.returnValue(retyped);
			retype.finish(retypeName(), arrayType, Provider(element, ProviderOperation.ValueArrayRetype));
		});
		bridge.emit(add);
	}

	public function natives():Array<IrNative> {
		var arrayType:IrType = Array(element),
			readType:IrType = Function([arrayType, I32], Dyn),
			writeType:IrType = Function([arrayType, I32, Dyn, Bool], Void),
			acceptsType:IrType = Function([Dyn], Bool),
			layoutTypes:Array<IrType> = [TypeRef, I32, I32, I32, Bool];
		var natives:Array<IrNative> = [
			{
				name: allocNative(),
				library: "haxeon_runtime",
				symbol: "__value_array_alloc",
				arguments: [I32].concat(layoutTypes),
				result: arrayType
			},
			{
				name: setBridgeNative(),
				library: "haxeon_runtime",
				symbol: "__value_array_set_bridge",
				arguments: [arrayType, readType, writeType, acceptsType],
				result: Void
			},
			{
				name: retypeNative(),
				library: "haxeon_runtime",
				symbol: "__value_array_retype",
				arguments: [Array(Dyn)].concat(layoutTypes).concat([readType, writeType, acceptsType]),
				result: arrayType
			},
			{
				name: "__value_array_check_index",
				library: "haxeon_runtime",
				symbol: "__value_array_check_index",
				arguments: [Array(Dyn), I32],
				result: Void
			},
			{
				name: "__value_array_prepare_write",
				library: "haxeon_runtime",
				symbol: "__value_array_prepare_write",
				arguments: [Array(Dyn), I32, Bool, Bool],
				result: I32
			},
			{
				name: "__value_array_mark",
				library: "haxeon_runtime",
				symbol: "__value_array_mark",
				arguments: [Array(Dyn), I32],
				result: Void
			},
			{
				name: "__value_array_remove_at",
				library: "haxeon_runtime",
				symbol: "__value_array_remove_at",
				arguments: [Array(Dyn), I32],
				result: Void
			},
			{
				name: "__value_array_insert_empty",
				library: "haxeon_runtime",
				symbol: "__value_array_insert_empty",
				arguments: [Array(Dyn), I32],
				result: I32
			},
			{
				name: "__value_array_clear",
				library: "haxeon_runtime",
				symbol: "__value_array_clear",
				arguments: [Array(Dyn), I32],
				result: Void
			},
			{
				name: "__value_array_resize",
				library: "haxeon_runtime",
				symbol: "__value_array_resize",
				arguments: [Array(Dyn), I32],
				result: Void
			},
			{
				name: "__value_array_reverse",
				library: "haxeon_runtime",
				symbol: "__value_array_reverse",
				arguments: [Array(Dyn)],
				result: Void
			},
			{
				name: IrValueArrayElements.spliceNativeName(element),
				library: "haxeon_runtime",
				symbol: "__value_array_splice",
				arguments: [Array(Dyn), I32, I32],
				result: arrayType
			},
			{
				name: rangeNativeName("copy"),
				library: "haxeon_runtime",
				symbol: "__value_array_copy",
				arguments: [Array(Dyn)],
				result: arrayType
			},
			{
				name: rangeNativeName("slice"),
				library: "haxeon_runtime",
				symbol: "__value_array_slice",
				arguments: [Array(Dyn), I32, I32],
				result: arrayType
			},
			{
				name: rangeNativeName("concat"),
				library: "haxeon_runtime",
				symbol: "__value_array_concat",
				arguments: [Array(Dyn), Array(Dyn)],
				result: arrayType
			},
			{
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			}
		];
		if (IrValueArrayLayout.isNullableScalar(element))
			natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		return natives.concat(bridge.natives());
	}

	function layoutArguments(builder:IrBuilder):Array<IrValue> {
		var base = switch element {
			case Nullable(inner): inner;
			case EnumTag(nameSym): var name = nameSym.name();
				Enum(SymbolTable.intern(name));
			default: element;
		}, shape = layout.lanes;
		return [
			builder.typeValue(base),
			builder.constInt(shape.scalarStrideBits),
			builder.constInt(shape.references),
			builder.constInt(shape.scalarWordBits),
			builder.constBool(layout.hasValidity)
		];
	}

	function closures(builder:IrBuilder):Array<IrValue> {
		var arrayType:IrType = Array(element);
		return [
			builder.staticClosure(bridge.readName(), Function([arrayType, I32], Dyn)),
			builder.staticClosure(bridge.writeName(), Function([arrayType, I32, Dyn, Bool], Void)),
			builder.staticClosure(bridge.acceptsName(), Function([Dyn], Bool))
		];
	}
}
