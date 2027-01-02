package compiler.ir.passes.arrays;

import compiler.ir.passes.enums.IrInlineEnumStorage;
import compiler.ir.IrObjectTable;
import compiler.ir.passes.values.IrValueLaneLayout;
import compiler.core.InternalError;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrType;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneShape;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.TargetCapabilities;

/** Array-specific storage around a value's scalar/reference lanes. */
class IrValueArrayLayout {
	public final element:IrType;
	public final storage:IrType;
	public final lanes:IrValueLaneShape;
	/** Non-null struct arrays need to distinguish grown, unwritten slots from initialized values. */
	public final hasValidity:Bool;

	/** Whether `type` is a nullable scalar stored inline as a presence flag and a payload leaf. */
	public static inline function isNullableScalar(type:IrType):Bool
		return switch type {
			case Nullable(I32 | I64 | F32 | F64 | Bool): true;
			default: false;
		};

	public function new(objects:IrObjectTable, element:IrType, pointerBits:Int, target:IrValueLaneTarget,
			?enums:Array<IrEnum>) {
		this.element = element;
		// An enum tag is its own storage; a struct, or an enum stored inline, names the value class it is stored as.
		var validity = false, stored = element, name:Null<String> = null;
		switch element {
			case EnumTag(_):
			case Nullable(I32 | I64 | F32 | F64 | Bool):
			case Obj(valueSym): var value = valueSym.name();
				validity = true;
				name = value;
			case Nullable(Obj(valueSym)): var value = valueSym.name();
				name = value;
			case Nullable(Enum(_)): throw new InternalError("Nullable enums must use their canonical Enum IR type");
			case Enum(valueSym): var value = valueSym.name();
				var resolved = enums == null ? null : IrInlineEnumStorage.resolve(enums, objects, value);
				if (resolved == null) throw new InternalError('Enum "$value" has no inline storage');
				// Enum null is tag zero, not an additional optional wrapper or validity bit.
				stored = resolved;
				name = switch resolved {
					case Obj(recordSym): var record = recordSym.name();
						record;
					default: throw new InternalError("Invalid enum value record");
				};
			default: throw new InternalError('A value array requires a struct element');
		}
		hasValidity = validity;
		storage = stored;
		if (name != null) {
			var object = objects.get(name);
			if (object == null || !object.isValue) throw new InternalError('Array element "$name" is not a struct');
		}
		lanes = new IrValueLaneLayout(objects, pointerBits, target).shape(stored);
	}

	/** Array layout configured from an immutable `TargetCapabilities` descriptor. */
	public static function forCapabilities(objects:IrObjectTable, element:IrType, capabilities:TargetCapabilities,
			?enums:Array<IrEnum>):IrValueArrayLayout
		return new IrValueArrayLayout(objects, element, capabilities.pointerBits, capabilities.lanes(), enums);

	/** Validity bits follow the payload in the same scalar lane; growth moves them when capacity changes. */
	public function validityWordOffset(capacity:Int):Int
		return IrValueLaneLayout.scalarStorageWords(lanes, capacity);

	public function scalarStorageWords(capacity:Int):Int {
		var payload = validityWordOffset(capacity);
		if (!hasValidity) return payload;
		var validity = Math.fceil(capacity * 1.0 / lanes.scalarWordBits), total = payload * 1.0 + validity;
		if (total > 0x7fffffff) throw new InternalError('Value array scalar lane is too large');
		return Math.trunc(total);
	}

	public function referenceStorageSlots(capacity:Int):Int
		return IrValueLaneLayout.referenceStorageSlots(lanes, capacity);
}
