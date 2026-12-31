package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;

/**
 * Declares what a finished release module never does with its struct types, which the engine then need not allow for.
 *
 * A struct type nothing extends is `final`, so a cast to it compares one type. A final struct with no supertype also makes
 * each field no `struct.set` in the module writes immutable; with a supertype the field must stay as the supertype has it,
 * as mutable fields are invariant and a mutable field cannot be overridden by an immutable one.
 *
 * Not in development builds, whose patches may extend a type or write a field. The struct types are members of the plan's
 * recursion group, where each is distinct by its position, so sealing one does not change which types are the same.
 */
class WasmGcTypeSealing {
	public static function run(module:WasmModule):Void {
		module.ensureFlattened();
		var extended:Map<Int, Bool> = [];
		for (index in 0...module.knownTypeCount())
			for (supertype in module.knownTypeAt(index).supertypes)
				extended.set(supertype, true);
		// By type index, the fields some instruction writes.
		var written:Map<Int, Map<Int, Bool>> = [];
		for (fn in module.functions) {
			// An encoded body cannot be read here, so nothing is known about what the module writes.
			if (fn.encodedBody != null)
				return;
			for (instruction in fn.body)
				switch instruction {
					case StructSet(type, field):
						var fields = written.get(type);
						if (fields == null) {
							fields = [];
							written.set(type, fields);
						}
						fields.set(field, true);
					default:
				}
		}
		for (index in 0...module.knownTypeCount()) {
			var type = module.knownTypeAt(index);
			switch type.composite {
				case Struct(fields) if (!extended.exists(index)):
					var sealed:Array<WasmFieldType> = fields;
					if (type.supertypes.length == 0) {
						var writes = written.get(index);
						sealed = [
							for (position in 0...fields.length)
								{
									type: fields[position].type,
									mutable: fields[position].mutable && writes != null && writes.exists(position)
								}
						];
					}
					module.replaceType(index,
						{finalType: true, supertypes: type.supertypes, composite: Struct(sealed)});
				default:
			}
		}
	}
}
