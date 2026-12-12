package compiler.ir.pipeline;

import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.Ir.IrObjectFieldNativeLayout;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.nullability.IrNullableScalarFlow;

/** Plans physical fields in declaration order. Native and value layouts retain their ABI. */
@:nullSafety(Strict)
class IrObjectLayout {
	final fields:Array<IrObjectField> = [];
	final splitNullable:Bool;
	var alignedToFour:Bool;
	var pending:Null<Array<Array<IrObjectField>>> = null;
	var groupWidth = 0;
	var sharedCount = 0;

	public function new(splitNullable:Bool, hasBase:Bool) {
		this.splitNullable = splitNullable;
		// Derived fields may start inside the base class's trailing padding.
		alignedToFour = !hasBase;
	}

	static function width(type:IrType):Int
		return switch type {
			case I64, U64, F64: 8;
			case I32, U32, F32: 4;
			case I16, U16: 2;
			default: 1;
		};

	public function add(name:String, type:IrType, fieldLayout:Null<IrObjectFieldNativeLayout>):Void {
		if (splitNullable && IrNullableScalarFlow.inner(IrTypeTools.valueType(type)) != null) {
			var slots = IrNullableScalarFlow.splitFields(name, type);
			var size = width(slots[1].type);
			var group = pending;
			if (group == null) {
				group = [];
				pending = group;
			} else if (size != groupWidth || group.length == size)
				flush();
			groupWidth = size;
			group.push(slots);
		} else {
			flush();
			sharedCount = 0;
			alignedToFour = width(type) >= 4;
			fields.push({name: name, type: type, nativeLayout: fieldLayout});
		}
	}

	// At a four-byte boundary the first flag reserves at least four bytes before a
	// 32- or 64-bit payload. Move whole groups of flags into that gap so we never
	// split a same-width group or change the payload order seen by reflection.
	function flush():Void {
		var group = pending;
		if (group == null || group.length == 0)
			return;
		if (sharedCount + group.length > 4)
			sharedCount = 0;
		var canShare = sharedCount > 0 || (alignedToFour && groupWidth >= 4);
		for (slots in group)
			fields.insert(fields.length - sharedCount, slots[0]);
		for (slots in group)
			fields.push(slots[1]);
		sharedCount = canShare ? sharedCount + group.length : 0;
		alignedToFour = groupWidth >= 4;
		group.truncate(0);
	}

	public function finish():Array<IrObjectField> {
		flush();
		return fields;
	}
}
