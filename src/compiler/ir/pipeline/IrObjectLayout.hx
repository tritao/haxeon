package compiler.ir.pipeline;

import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.Ir.IrObjectFieldNativeLayout;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.nullability.IrNullableScalarFlow;

/** Plans physical fields in declaration order. Native and value layouts retain their ABI. */
@:nullSafety(Strict)
class IrObjectLayout {
	public final fields:Array<IrObjectField> = [];
	final splitNullable:Bool;
	var groupWidth = 0;
	var groupCount = 0;

	public function new(splitNullable:Bool) {
		this.splitNullable = splitNullable;
	}

	public function add(name:String, type:IrType, fieldLayout:Null<IrObjectFieldNativeLayout>):Void {
		// Group the presence bytes of adjacent nullable scalars ahead of their same-width payloads.
		// Keep payloads in declaration order for reflection. One alignment unit bounds each insert.
		if (splitNullable && IrNullableScalarFlow.inner(IrTypeTools.valueType(type)) != null) {
			var slots = IrNullableScalarFlow.splitFields(name, type);
			var width = switch slots[1].type {
				case I64, U64, F64: 8;
				case I32, U32, F32: 4;
				case I16, U16: 2;
				default: 1;
			};
			if (width != groupWidth || groupCount == width)
				groupCount = 0;
			groupWidth = width;
			if (groupCount == 0)
				fields.push(slots[0]);
			else
				fields.insert(fields.length - groupCount, slots[0]);
			fields.push(slots[1]);
			groupCount++;
		} else {
			groupCount = 0;
			fields.push({name: name, type: type, nativeLayout: fieldLayout});
		}
	}
}
