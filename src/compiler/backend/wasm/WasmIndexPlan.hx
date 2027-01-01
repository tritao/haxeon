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
import std.text.StringBuilder;

/** A run of the table that an element segment fills: the function written in each slot from `offset` on. */
typedef WasmElementRun = {
	final offset:Int;
	final functions:Array<Int>;
}

/**
 * The order a release module's functions and types are written in, and so the indices code names them by: the most used first, as
 * an index below 128 takes one byte (below 64 for a reference's type) and one above it two, and none that nothing uses. The module in memory
 * keeps its own numbering; `WasmEncoder` translates each index as it writes it, so renumbering makes no new instructions.
 *
 * A table slot keeps its number, which code and data hold, but is filled only when reached code has a `call_indirect` that
 * could call its function: one of the function's type or of a supertype of it. Any other call of the slot traps as it did.
 * So being in the table keeps no function alive by itself, and a module without `call_indirect` has no table.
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

	/** The table's filled runs, in order, and whether the module needs its table at all. */
	public final elementRuns:Array<WasmElementRun> = [];

	public var needsTable(default, null) = false;

	/** Each type's number among the types the engine tells apart: structurally equal types have one (`numberTypes`). */
	final canonicalTypes:Array<Int> = [];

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
		numberTypes();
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

	/**
	 * Numbers types as Wasm GC compares them: two are one when their groups are written alike and they are at the same place in
	 * them. A group refers only to earlier groups, by their numbers, and to itself, by place.
	 */
	function numberTypes():Void {
		var groups:Map<String, Int> = [], count = 0;
		for (group in module.types) {
			var members = switch group {
				case Single(type): [type];
				case RecGroup(members): members;
			};
			var start = canonicalTypes.length,
				end = start + members.length,
				key = new StringBuilder();
			function reference(type:Int):Void
				key.append(type >= start && type < end ? '@${type - start};' : '${canonicalTypes[type]};');
			for (member in members)
				appendTypeKey(key, member, reference);
			var text = key.toString(),
				first = groups.get(text);
			if (first == null) {
				first = count;
				count += members.length;
				groups.set(text, first);
			}
			for (place in 0...members.length)
				canonicalTypes.push(first + place);
		}
	}

	static function appendTypeKey(key:StringBuilder, type:WasmSubtype, reference:(Int) -> Void):Void {
		key.append(type.finalType ? "f" : "o");
		for (supertype in type.supertypes)
			reference(supertype);
		function value(value:WasmValueType):Void
			switch value {
				case Ref({nullable: nullable, heap: Type(index)}):
					key.append(nullable ? "?" : "!");
					reference(index);
				default:
					key.append(WasmModule.valueTypeKey(value));
			}
		function field(field:WasmFieldType):Void {
			key.append(field.mutable ? "m" : "c");
			switch field.type {
				case Value(type):
					value(type);
				case I8:
					key.append("b");
				case I16:
					key.append("h");
			}
		}
		switch type.composite {
			case Func(signature):
				key.append("F");
				for (parameter in signature.parameters)
					value(parameter);
				key.append("R");
				for (result in signature.results)
					value(result);
			case Struct(fields):
				key.append("S");
				for (member in fields)
					field(member);
			case Array(member):
				key.append("A");
				field(member);
		}
		key.append("|");
	}

	/** Counts the uses in every function that exports, the start function or another such function reach, by call or table. */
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
		var elements = module.tableElements,
			live = [for (_ in elements) false],
			// By canonical type: the slots no reached `call_indirect` can call yet, which a call of that type would.
			waiting:Map<Int, Array<Int>> = [],
			called:Map<Int, Bool> = [];
		function fill(slot:Int):Void
			if (!live[slot]) {
				live[slot] = true;
				use(elements[slot]);
			}
		function callIndirect(type:Int):Void {
			needsTable = true;
			var canonical = canonicalTypes[type];
			if (called.exists(canonical))
				return;
			called.set(canonical, true);
			var slots = waiting.get(canonical);
			if (slots != null)
				for (slot in slots)
					fill(slot);
		}
		// The host may call any slot of an exported table.
		if (module.exportTable) {
			needsTable = true;
			for (slot in 0...elements.length)
				fill(slot);
		} else
			for (slot in 0...elements.length) {
				var index = elements[slot],
					declared = index < imports ? module.importTypeIndex(module.imports[index].type)
						: module.signatureIndex(module.functions[index - imports]);
				var types = [declared];
				while (types.length > 0) {
					var type = types[types.length - 1];
					types.truncate(types.length - 1);
					var canonical = canonicalTypes[type],
						slots = waiting.get(canonical);
					if (slots == null)
						waiting.set(canonical, [slot]);
					else
						slots.push(slot);
					for (supertype in module.typeAt(type).supertypes)
						types.push(supertype);
				}
			}
		while (pending.length > 0) {
			var position = pending[pending.length - 1];
			pending.truncate(pending.length - 1);
			countFunction(module.functions[position], use, callIndirect);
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
		fillElementRuns(live);
	}

	/** A gap this wide costs more as repeated slots than as the header of another segment. */
	static inline final MAX_ELEMENT_GAP = 5;

	/** The runs of the live slots; a narrow gap between two is filled with the first one's function, which nothing calls there. */
	function fillElementRuns(live:Array<Bool>):Void {
		var run:Null<WasmElementRun> = null;
		for (slot in 0...live.length) {
			if (!live[slot])
				continue;
			var written = functionIndex(module.tableElements[slot]);
			if (run != null && slot - run.offset - run.functions.length <= MAX_ELEMENT_GAP) {
				while (run.offset + run.functions.length < slot)
					run.functions.push(run.functions[0]);
				run.functions.push(written);
			} else {
				run = {offset: slot, functions: [written]};
				elementRuns.push(run);
			}
		}
	}

	function countFunction(fn:WasmFunction, use:(Int) -> Void, callIndirect:(Int) -> Void):Void {
		useType(module.signatureIndex(fn));
		var references = fn.encodedReferences;
		if (references != null)
			for (reference in references)
				if (reference.type) {
					useType(reference.index);
					// A linked body does not say what it names a function type for, so it may be for a `call_indirect`.
					if (module.typeAt(reference.index).composite.match(Func(_)))
						callIndirect(reference.index);
				} else
					use(reference.index);
		for (local in fn.locals)
			useValue(local.type);
		for (instruction in fn.body)
			switch instruction {
				case Call(index):
					use(index);
				case CallIndirect(type):
					useType(type);
					callIndirect(type);
				default:
					countTypes(instruction);
			}
	}

	function countTypes(instruction:WasmInstruction):Void
		switch instruction {
			case StructNew(type) | StructNewDefault(type) | StructGet(type, _)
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
