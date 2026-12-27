package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.passes.values.IrValueLaneReference;

/** The logical enum remains public; only typed storage uses its private value record. */
class IrInlineEnumStorage {
	public static function resolve(enums:Array<IrEnum>, objects:IrObjectTable, name:String):Null<IrType> {
		for (declaration in enums) if (declaration.name == name) {
			var storage = declaration.inlineStorage;
			if (storage == null) return null;
			validate(declaration, objects);
			return Obj(SymbolTable.intern(storage));
		}
		throw new InternalError('Unknown enum "$name"');
	}

	public static function validate(declaration:IrEnum, objects:IrObjectTable):Void {
		var name = declaration.inlineStorage;
		if (name == null) return;
		var object = objects.get(name);
		if (object == null || declaration.isRecursive == true
			|| name != IrInlineEnumLayout.VALUE_PREFIX + declaration.name
			|| !object.isValue || object.base != null || object.interfaces.length != 0
			|| object.methods.length != 0)
			throw new InternalError('Invalid inline storage for enum "${declaration.name}"');
		if (object.fields.length == 0 || object.fields[0].name != "tag"
			|| !IrVerifier.sameType(object.fields[0].type, I32))
			throw new InternalError('Inline enum storage "$name" requires an Int tag');
		var scalar = 0, reference = 0, width = 0, referencesStarted = false;
		for (index in 1...object.fields.length) {
			var field = object.fields[index];
			if (!referencesStarted && field.name == 'scalar$scalar') {
				var bits = switch IrTypeTools.valueType(field.type) {
					case I32: 32;
					case I64: 64;
					default: 0;
				};
				if (bits == 0 || (width != 0
					&& bits != width)) throw new InternalError('Invalid scalar word in inline enum storage "$name"');
				width = bits;
				scalar++;
			} else {
				referencesStarted = true;
				if (field.name != 'reference$reference'
					|| !IrValueLaneReference.isCarrier(IrTypeTools.valueType(field.type)))
					throw new InternalError('Invalid reference slot in inline enum storage "$name"');
				reference++;
			}
		}
	}
}
