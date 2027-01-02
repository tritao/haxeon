package compiler.backend.wasm;

import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;

/**
 * Module-owned, collision-free identifiers for runtime types. A class with a class id (`IrProgram.classIds`) has the id after it,
 * `CLASS_BASE + id`, so the interface dispatch reads the class id from the object's type id in one subtraction
 * (docs/design/INTERFACE_VALUES.md); every other type has its stable hash (`IrTypeIdentity.id`), or the next free id when that
 * collides. `hashOf` gives each id's stable hash back.
 */
@:allow(compiler.backend.wasm.incremental.WasmUnitCache)
class WasmTypeIdPlan {
	/** The type id of the class whose class id is 0: ids from here on are class ids, so 0 stays the id of no type. */
	public static inline final CLASS_BASE = 1;

	final ids:Map<String, Int> = [];
	final hashes:Map<Int, Int> = [];

	/** The stable hash of each class by its class id; 0 where no planned type has the id. */
	public final classHashes:Array<Int> = [];

	public function new(types:Array<IrType>, ?classIds:Map<String, Int>) {
		var keys:Map<String, IrType> = [];
		function add(source:IrType):Void {
			var type = IrTypeTools.runtimeType(source), key = IrTypeIdentity.text(type);
			if (keys.exists(key)) return;
			keys.set(key, type);
			switch type {
				case Nullable(inner), Array(inner), Iterator(inner): add(inner);
				case Function(arguments, result): for (argument in arguments) add(argument);
					add(result);
				default:
			}
		}
		for (type in types) add(type);
		var names = [for (name in keys.keys()) name];
		std.Comparison.sort(names);
		var groups:Map<Int, Array<String>> = [],
			used:Map<Int, Bool> = [0 => true, WasmLayout.CLOSURE_TYPE_ID => true],
			classes:Map<String, Int> = [];
		// Classes take their dense ids first, so no hash is given an id in their range.
		if (classIds != null)
			for (name in names) {
				var key = keys.get(name);
				if (key == null)
					continue;
				switch key {
					case Obj(objectSym) if (classIds.exists(objectSym.name())): var object = objectSym.name();
						var classId:Int = cast classIds.get(object), id = CLASS_BASE + classId;
						if (classId < 0 || id == WasmLayout.CLOSURE_TYPE_ID)
							throw new InternalError('Class id $classId of "$object" has no Wasm type id');
						classes.set(name, id);
						used.set(id, true);
						var hash = IrTypeIdentity.id(key);
						while (classHashes.length <= classId)
							classHashes.push(0);
						classHashes[classId] = hash;
					default:
				}
			}
		// The whole range is the classes', the ids of classes this module plans no type of included.
		for (index in 0...classHashes.length)
			used.set(CLASS_BASE + index, true);
		for (name in names) {
			var key = keys.get(name);
			if (key == null)
				throw new InternalError('Wasm runtime type key missing for "$name"');
			var hash = IrTypeIdentity.id(key), group = groups.get(hash);
			if (group == null) groups.set(hash, group = []);
			group.push(name);
		}
		// Reserve every unmodified hash before resolving collisions, so resolving
		// one group never displaces an otherwise unrelated type.
		for (hash in groups.keys()) if (!used.exists(hash)) used.set(hash, true);
		var nextFree = 1;
		for (name in names) {
			var key = keys.get(name);
			if (key == null)
				throw new InternalError('Wasm runtime type key missing for "$name"');
			var hash = IrTypeIdentity.id(key),
				group = groups.get(hash),
				id = hash,
				classId = classes.get(name);
			if (classId != null) {
				ids.set(name, classId);
				hashes.set(classId, hash);
				continue;
			}
			if (hash == 0 || hash == WasmLayout.CLOSURE_TYPE_ID || group == null || group[0] != name
				|| inClassRange(hash)) {
				// One shared cursor bounds all collision probing together, even
				// when many names have the same initial hash.
				while (used.exists(nextFree)) nextFree++;
				id = nextFree++;
				used.set(id, true);
			}
			ids.set(name, id);
			hashes.set(id, hash);
		}
	}

	public function id(type:IrType):Int {
		var key = IrTypeIdentity.text(IrTypeTools.runtimeType(type)), result = ids.get(key);
		if (result == null) throw new InternalError('Wasm runtime type was not planned: $key');
		return result;
	}

	/** Whether `id` is in the classes' range, where `classHashes` gives the stable hash: no other type has an id there. */
	public function inClassRange(id:Int):Bool
		return id >= CLASS_BASE && id < CLASS_BASE + classHashes.length;

	/** Identifiers outside the class range that need translation back to their stable dispatch hash. */
	public function remapped():Array<{id:Int, hash:Int}> {
		var result = [for (id => hash in hashes) if (id != hash && !inClassRange(id)) {id: id, hash: hash}];
		result.sort((a, b) -> a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
		return result;
	}

	/** An existing module can keep its objects only while shared type IDs remain unchanged. */
	public function compatibleWith(previous:WasmTypeIdPlan):Bool {
		for (key in previous.ids.keys()) if (!ids.exists(key) || previous.ids.get(key) != ids.get(key)) return false;
		return true;
	}

	/** Exact structural equality between two plans (used by `--check-reuse`). */
	public function sameAs(other:WasmTypeIdPlan):Bool {
		if (classHashes.length != other.classHashes.length)
			return false;
		for (i in 0...classHashes.length)
			if (classHashes[i] != other.classHashes[i])
				return false;
		var leftCount = 0, rightCount = 0;
		for (key => id in ids) {
			leftCount++;
			if (other.ids.get(key) != id)
				return false;
		}
		for (_ in other.ids.keys())
			rightCount++;
		return leftCount == rightCount;
	}

	public static function forProgramWithTypeIds(program:IrProgram, functionTypeIds:Array<Int>):WasmTypeIdPlan {
		var types = declarationTypes(program);
		for (id in functionTypeIds)
			types.push(IrTypeIds.type(id));
		return new WasmTypeIdPlan(types, program.classIds.ids);
	}

	public static function forProgram(program:IrProgram):WasmTypeIdPlan {
		var types = declarationTypes(program);
		// The values of all bodies share a few types: each is planned once, by its interned id.
		var seen:Map<Int, Bool> = [];
		function use(id:Int):Void {
			if (!seen.exists(id)) {
				seen.set(id, true);
				types.push(IrTypeIds.type(id));
			}
		}
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (index in 0...body.argumentCount())
				use(body.valueTypeId(body.argument(index)));
			use(body.result);
			for (row in body.rows()) {
				var output = body.output(row);
				if (output.exists())
					use(body.valueTypeId(output));
				for (index in 0...body.operandCount(row))
					use(body.valueTypeId(body.operand(row, index)));
				if (body.opcode(row) == IrOpcode.TypeValue)
					use(body.aux(row));
			}
		}
		return new WasmTypeIdPlan(types, program.classIds.ids);
	}

	static function declarationTypes(program:IrProgram):Array<IrType> {
		var types:Array<IrType> = [
			Void,
			I32,
			I64,
			// Each sized integer boxes at its width (WasmNumberBoxes).
			I8,
			U8,
			I16,
			U16,
			U32,
			U64,
			Bool,
			F32,
			F64,
			Bytes,
			RawPtr,
			ManagedBytes,
			Dyn,
			TypeRef,
			Array(Dyn),
			Abstract(IrTypeTools.NATIVE_CALLBACK),
			Abstract(IrTypeTools.NATIVE_POINTER),
			Abstract(IrTypeTools.HX_BYTES),
			Abstract(IrTypeTools.HX_ITERATOR)
		];
		for (object in program.objects) {
			types.push(Obj(SymbolTable.intern(object.name)));
			for (field in object.fields) types.push(IrTypeTools.valueType(field.type));
		}
		for (item in program.enums) {
			types.push(Enum(SymbolTable.intern(item.name)));
			for (variant in item.cases) for (param in variant.params) types.push(param);
		}
		for (item in program.interfaces) {
			types.push(Virtual(SymbolTable.intern(item.name)));
			for (method in item.methods) {
				for (argument in method.arguments) types.push(argument);
				types.push(method.result);
			}
		}
		for (field in program.staticFields) types.push(IrTypeTools.valueType(field.type));
		for (native in program.natives) {
			for (argument in native.arguments) types.push(argument);
			types.push(native.result);
		}
		for (native in program.cNatives) {
			for (argument in native.arguments) types.push(argument);
			types.push(native.result);
		}
		return types;
	}
}
