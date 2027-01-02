package compiler.backend.wasm;

import compiler.ir.IrTypeTools;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import compiler.ir.IrObjectTable;

/** The scalar storage shape shared by Wasm GC fields and value calling conventions. */
class WasmValueLayout {
	final objects:SymbolMap<IrObject>;
	final table:IrObjectTable;
	final layout:IrInlineValueLayout;

	/** The leaves of each value type asked for: every field path a pass translates reads them, and the declarations are fixed. */
	final slots = new SymbolMap<Array<IrInlineValueSlot>>();

	public function new(program:IrProgram) {
		objects = new SymbolMap<IrObject>();
		for (object in program.objects)
			objects.set(SymbolTable.intern(object.name), object);
		table = IrObjectTable.ofSymbolMap(objects);
		layout = new IrInlineValueLayout(table);
	}

	public inline function objectTable():IrObjectTable
		return table;

	public inline function objectMap():SymbolMap<IrObject>
		return objects;

	inline function objectOf(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objects.get(id);
	}

	/** Optional values retain their existing reference representation at value boundaries. */
	public function isValue(type:IrType):Bool
		return switch type {
			case Obj(nameSym): var object = objects.get(nameSym);
				object != null && object.isValue;
			default: false;
		};

	/** Leaves are in declaration order and contain the complete path from the value root. The array is shared: read it only. */
	public function leaves(type:IrType):Array<IrInlineValueSlot> {
		if (!isValue(type)) throw new InternalError('Not a Wasm GC value type: $type');
		var symbol = switch type {
			case Obj(nameSym): nameSym;
			default: throw new InternalError('Not a Wasm GC value type: $type');
		};
		var known = slots.get(symbol);
		if (known == null)
			slots.set(symbol, known = layout.slots(type));
		return known;
	}

	/** Physical field declarations preserve inherited prefixes and source declaration order. */
	public function fields(logical:Array<IrObjectField>):Array<IrObjectField> {
		var result:Array<IrObjectField> = [];
		for (field in logical) {
			if (!isValue(IrTypeTools.valueType(field.type))) result.push(field);
			else for (slot in leaves(IrTypeTools.valueType(field.type))) result.push({
				name: IrInlineValueLayout.slotName(field.name, slot.path, slot.isPresence),
				type: slot.declared,
				nativeLayout: composedNativeLayout(field, slot)
			});
		}
		return result;
	}

	/** A nested native leaf's offset is relative to every enclosing inline record. */
	function composedNativeLayout(field:IrObjectField,
			slot:IrInlineValueSlot):Null<compiler.ir.Ir.IrObjectFieldNativeLayout> {
		var root = switch IrTypeTools.valueType(field.type) {
			case Obj(nameSym): var name = nameSym.name();
				objectOf(name);
			default: null;
		};
		if (field.nativeLayout == null && (root == null || root.nativeLayout == null)) return slot.nativeLayout;
		var offset = field.nativeLayout == null ? 0 : field.nativeLayout.offset,
			type = IrTypeTools.valueType(field.type),
			leaf:Null<compiler.ir.Ir.IrObjectFieldNativeLayout> = null;
		for (part in slot.path) {
			var name = switch type {
				case Obj(valueSym): var value = valueSym.name();
					value;
				default: throw new InternalError('Invalid native value path ${slot.path.join(".")}');
			},
				object = objectOf(name), found:Null<IrObjectField> = null;
			if (object != null) for (candidate in object.fields) if (candidate.name == part) found = candidate;
			if (found == null
				|| found.nativeLayout == null) throw new InternalError('Missing native layout for "$name.$part"');
			leaf = found.nativeLayout;
			offset += leaf.offset;
			type = found.type;
		}
		if (leaf == null) throw new InternalError("Missing native value leaf");
		return {offset: offset, size: leaf.size, alignment: leaf.alignment, signed: leaf.signed, inlineRecord: false};
	}

	public function nativeLeaf(type:IrType, slot:IrInlineValueSlot):Null<compiler.ir.Ir.IrObjectFieldNativeLayout>
		return composedNativeLayout({name: "", type: type}, slot);

	public static function fieldName(field:String, slot:IrInlineValueSlot):String
		return IrInlineValueLayout.slotName(field, slot.path, slot.isPresence);
}
