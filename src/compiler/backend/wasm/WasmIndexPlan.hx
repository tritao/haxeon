package compiler.backend.wasm;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;

/**
 * The order a release module's functions and types are written in, and so the indices code names them by: the most used first, as
 * an index below 128 takes one byte (below 64 for a reference's type) and one above it two, and none that nothing uses. The module in memory
 * keeps its own numbering; `WasmEncoder` translates each index as it writes it, so renumbering makes no new instructions.
 *
 * Imports keep the first function indices. A development module is written in its own order, which its patches and tools follow.
 */
class WasmIndexPlan {
	/** The defined functions to write, by their position in `module.functions`, in order. */
	public final functions:Array<Int> = [];

	/** The type groups to write, in order, with the members left of each. */
	public final types:Array<WasmTypeGroup> = [];

	/** By index in the module: the index written, or -1 for what is not written. */
	final functionIndices:Array<Int> = [];

	final typeIndices:Array<Int> = [];

	final module:WasmModule;
	final functionUses:Array<Int>;
	final typeUses:Array<Int>;

	/** The first type index of each group. */
	final groupStarts:Array<Int> = [];

	/** The group of each type. */
	final groupOf:Array<Int> = [];

	public function new(module:WasmModule) {
		this.module = module;
		// The encoder's own lookups, which add a signature no type has yet.
		for (imported in module.imports)
			module.importTypeIndex(imported.type);
		for (fn in module.functions)
			module.signatureIndex(fn);
		functionUses = [for (_ in 0...module.functionCount()) 0];
		typeUses = [for (_ in 0...module.typeCount()) 0];
		orderFunctions();
		orderTypes();
	}

	public function functionIndex(index:Int):Int {
		var written = functionIndices[index];
		if (written < 0)
			throw new InternalError('Wasm function $index is used but not written');
		return written;
	}

	public function typeIndex(index:Int):Int {
		var written = typeIndices[index];
		if (written < 0)
			throw new InternalError('Wasm type $index is used but not written');
		return written;
	}

	/** Counts the uses in every function that exports, the start function, the table or another such function reach. */
	function orderFunctions():Void {
		var imports = module.imports.length,
			reached = [for (_ in 0...module.functions.length) false],
			pending:Array<Int> = [];
		function use(index:Int):Void {
			functionUses[index]++;
			if (index >= imports && !reached[index - imports]) {
				reached[index - imports] = true;
				pending.push(index - imports);
			}
		}
		for (entry in module.exports)
			if (entry.functionIndex >= 0)
				use(entry.functionIndex);
		if (module.start != null)
			use(module.start);
		for (element in module.tableElements)
			use(element);
		while (pending.length > 0) {
			var position = pending[pending.length - 1];
			pending.truncate(pending.length - 1);
			countFunction(module.functions[position], use);
		}
		for (position in 0...reached.length)
			if (reached[position])
				functions.push(position);
		functions.sort((left, right) -> {
			var uses = functionUses[imports + right] - functionUses[imports + left];
			return uses != 0 ? uses : left - right;
		});
		for (index in 0...module.functionCount())
			functionIndices.push(index < imports ? index : -1);
		for (index in 0...functions.length)
			functionIndices[imports + functions[index]] = imports + index;
	}

	function countFunction(fn:WasmFunction, use:(Int) -> Void):Void {
		useType(module.signatureIndex(fn));
		var references = fn.encodedReferences;
		if (references != null)
			for (reference in references)
				if (reference.type)
					useType(reference.index);
				else
					use(reference.index);
		for (local in fn.locals)
			useValue(local.type);
		for (instruction in fn.body)
			switch instruction {
				case Call(index):
					use(index);
				default:
					countTypes(instruction);
			}
	}

	function countTypes(instruction:WasmInstruction):Void
		switch instruction {
			case CallIndirect(type) | StructNew(type) | StructNewDefault(type) | StructGet(type, _)
				| StructGetSigned(type, _) | StructGetUnsigned(type, _) | StructSet(type, _) | ArrayNew(type)
				| ArrayNewDefault(type) | ArrayNewData(type, _) | ArrayGet(type) | ArrayGetSigned(type)
				| ArrayGetUnsigned(type) | ArraySet(type) | ArrayFill(type):
				useType(type);
			case ArrayCopy(destination, source):
				useType(destination);
				useType(source);
			case RefNull(heap):
				useHeap(heap);
			case RefTest(type) | RefCast(type):
				useHeap(type.heap);
			case Block(type) | Loop(type) | Try(type) | TryTable(type, _) | If(type):
				if (type != null)
					useValue(type);
			default:
		}

	inline function useType(index:Int):Void
		typeUses[index]++;

	function useHeap(heap:WasmHeapType):Void
		switch heap {
			case Type(index):
				useType(index);
			default:
		}

	function useValue(type:WasmValueType):Void
		switch type {
			case Ref(reference):
				useHeap(reference.heap);
			default:
		}

	/**
	 * Keeps the types code, globals and imports name and those they are made of. A group holds the types that refer to each other,
	 * and structurally equal types are one type unless their places in one group tell them apart. So a group stays a group, of at
	 * least two, and only when it is the module's only one, lest it become equal to another.
	 */
	function orderTypes():Void {
		for (imported in module.imports)
			useType(module.importTypeIndex(imported.type));
		if (module.exceptionTagType != null)
			useType(module.exceptionTagType);
		for (global in module.globals) {
			useValue(global.type);
			for (instruction in global.init)
				countTypes(instruction);
		}
		var recursive = 0;
		for (group in 0...module.types.length) {
			groupStarts.push(groupOf.length);
			switch module.types[group] {
				case Single(_):
					groupOf.push(group);
				case RecGroup(members):
					recursive++;
					for (_ in members)
						groupOf.push(group);
			}
		}
		var kept = [for (_ in typeUses) false], pending:Array<Int> = [];
		function keep(type:Int):Void
			if (!kept[type]) {
				kept[type] = true;
				pending.push(type);
			}
		for (type in 0...typeUses.length)
			if (typeUses[type] > 0)
				keep(type);
		while (pending.length > 0) {
			var type = pending[pending.length - 1];
			pending.truncate(pending.length - 1);
			eachReference(module.typeAt(type), keep);
			switch module.types[groupOf[type]] {
				case RecGroup(members):
					var start = groupStarts[groupOf[type]], left = 0;
					for (index in 0...members.length)
						if (kept[start + index])
							left++;
					if (recursive > 1 || left < 2)
						for (index in 0...members.length)
							keep(start + index);
				default:
			}
		}
		for (_ in typeUses)
			typeIndices.push(-1);
		// Groups with the most uses first, but each after those it refers to.
		var groupUses = [for (_ in module.types) 0], order:Array<Int> = [];
		for (type in 0...typeUses.length)
			if (kept[type])
				groupUses[groupOf[type]] += typeUses[type] + 1;
		for (group in 0...module.types.length)
			if (groupUses[group] > 0)
				order.push(group);
		order.sort((left, right) -> {
			var uses = groupUses[right] - groupUses[left];
			return uses != 0 ? uses : left - right;
		});
		var placed = [for (_ in module.types) false], count = 0;
		function placeOf(type:Int):Void {
			var group = groupOf[type];
			if (placed[group])
				return;
			placed[group] = true;
			var start = groupStarts[group];
			switch module.types[group] {
				case Single(type):
					eachReference(type, placeOf);
					typeIndices[start] = count++;
					types.push(Single(type));
				case RecGroup(members):
					for (index in 0...members.length)
						if (kept[start + index])
							eachReference(members[index], placeOf);
					var left:Array<WasmSubtype> = [];
					for (index in membersInOrder(start, members, kept)) {
						typeIndices[start + index] = count++;
						left.push(members[index]);
					}
					types.push(RecGroup(left));
			}
		}
		for (group in order)
			placeOf(groupStarts[group]);
	}

	/** The members of a group that stay, the most used first but each after its supertypes. */
	function membersInOrder(start:Int, members:Array<WasmSubtype>, kept:Array<Bool>):Array<Int> {
		var byUse = [for (index in 0...members.length) if (kept[start + index]) index],
			result:Array<Int> = [],
			placed = [for (_ in members) false];
		byUse.sort((left, right) -> {
			var uses = typeUses[start + right] - typeUses[start + left];
			return uses != 0 ? uses : left - right;
		});
		function place(index:Int):Void {
			if (placed[index])
				return;
			placed[index] = true;
			for (supertype in members[index].supertypes)
				if (supertype >= start && supertype < start + members.length)
					place(supertype - start);
			result.push(index);
		}
		for (index in byUse)
			place(index);
		return result;
	}

	static function eachReference(type:WasmSubtype, visit:(Int) -> Void):Void {
		for (supertype in type.supertypes)
			visit(supertype);
		switch type.composite {
			case Func(signature):
				for (parameter in signature.parameters)
					visitValue(parameter, visit);
				for (result in signature.results)
					visitValue(result, visit);
			case Struct(fields):
				for (field in fields)
					visitStorage(field, visit);
			case Array(field):
				visitStorage(field, visit);
		}
	}

	static function visitStorage(field:WasmFieldType, visit:(Int) -> Void):Void
		switch field.type {
			case Value(type):
				visitValue(type, visit);
			case I8, I16:
		}

	static function visitValue(type:WasmValueType, visit:(Int) -> Void):Void
		switch type {
			case Ref({heap: Type(index)}):
				visit(index);
			default:
		}
}
