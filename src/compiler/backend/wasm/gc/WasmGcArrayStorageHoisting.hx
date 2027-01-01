package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmOptimizer;

/**
 * Loads an `Array`'s storage and casts it to its element array type once before a loop, instead of on every access.
 *
 * A loop's instructions are those that may run again: an `if` arm that can only leave it, as the code after a `while`
 * ends up, is not part of it.
 *
 * A loop qualifies for the storage of the wrapper in local `x` when it never writes `x` and nothing it runs can replace
 * the storage of any array and go on: it neither stores the wrapper's data field nor makes a call that may. The call
 * summary is of the whole module, so this is for release modules only, whose functions nothing patches and no unit
 * cache keeps as rewritten here. A call through the table, or to the host, which may call back, is assumed to replace
 * storage.
 *
 * A function that never returns, as the runtime's failures are, leaves the loop by throwing, whatever it replaces on
 * the way (a stack trace pushes to arrays). So a loop with a handler of its own does not qualify, and in one without,
 * such a call is harmless.
 *
 * The length stays where it is, so bounds and null checks fail as before. Where the wrapper is null, or its storage is
 * not of the type, the local holds null, and an access in the loop traps as the cast or the field read would have.
 *
 * One function for each storage type does the guarded load, so that a loop pays a call for it rather than its body, and
 * the loops of a function share one local for the storage of one wrapper: each loads it again before it reads it.
 */
class WasmGcArrayStorageHoisting {
	/** `wrapper` is the type every `Array` shares, or -1 for a module without arrays. */
	public static function run(module:WasmModule, wrapper:Int):Void {
		if (wrapper < 0)
			return;
		// The walk of the wrapper's subtypes reads only flattened types.
		module.ensureFlattened();
		var wrappers = wrapperTypes(module, wrapper),
			failing = failingFunctions(module),
			replacing = replacingFunctions(module, wrappers, failing),
			importCount = module.imports.length,
			functionTypes = [for (i in 0...module.functionCount()) module.functionType(i)],
			structFields:Array<Null<Array<WasmFieldType>>> = [for (i in 0...module.knownTypeCount())
				switch module.knownTypeAt(i).composite {
					case Struct(fields): fields;
					default: null;
				}],
					callIndirectTypes:Array<Null<WasmFunctionType>> = [for (i in 0...module.knownTypeCount())
					switch module.knownTypeAt(i).composite {
			case Func(type): type;
			default: null;
		}],
			functionTypeOf:(Int) -> WasmFunctionType = index -> functionTypes[index],
			structFieldsOf:(Int) -> Null<Array<WasmFieldType>> = index -> structFields[index],
			callIndirectTypeOf:(Int) -> Null<WasmFunctionType> = index -> callIndirectTypes[index],
			// By loader key (`paramType:wrapType:storage`), the function that loads storage, added on first use.
			loaders:Map<String, Int> = [];
		function loader(paramType:Int, wrapType:Int, storage:Int):Int {
			var key = '$paramType:$wrapType:$storage', index = loaders.get(key);
			if (index == null)
				loaders.set(key, index = module.addFunction(loadFunction(paramType, wrapType, storage)));
			return index;
		}
		for (index in 0...module.functions.length) {
			var fn = module.functions[index];
			if (fn.encodedBody != null)
				continue;
			var rewritten = hoist(fn, wrapper, replacing, wrappers, failing, loader, functionTypeOf, structFieldsOf,
				callIndirectTypeOf);
			if (rewritten != null)
				module.setFunction(importCount + index, rewritten);
		}
	}

	/** The `Array` wrapper's type and every type declared under it. */
	static function wrapperTypes(module:WasmModule, wrapper:Int):Map<Int, Bool> {
		var result:Map<Int, Bool> = [wrapper => true];
		// A subtype is declared after its supertype.
		for (type in 0...module.knownTypeCount())
			for (supertype in module.knownTypeAt(type).supertypes)
				if (result.exists(supertype))
					result.set(type, true);
		return result;
	}

	/** The functions, by index, that never return: they end in a throw or a trap, and nothing leaves them earlier. */
	static function failingFunctions(module:WasmModule):Map<Int, Bool> {
		var failing:Map<Int, Bool> = [], importCount = module.imports.length;
		for (position in 0...module.functions.length) {
			var fn = module.functions[position];
			if (fn.encodedBody == null && neverReturns(fn.body))
				failing.set(importCount + position, true);
		}
		return failing;
	}

	static function neverReturns(body:Array<WasmInstruction>):Bool {
		var last = body.length - 1;
		// The body's own `end`, when it has one.
		if (last >= 0 && body[last].match(End))
			last--;
		if (last < 0 || !body[last].match(Unreachable | Throw(_)))
			return false;
		var depth = 0;
		for (position in 0...last) {
			switch body[position] {
				case Block(_) | Loop(_) | If(_): depth++;
				case End: depth--;
				case Return: return false;
				// A branch out of every block returns.
				case Br(label) | BrIf(label):
					if (label >= depth)
						return false;
				case BrTable(labels, fallback):
					if (fallback >= depth)
						return false;
					for (label in labels)
						if (label >= depth)
							return false;
				case Try(_) | TryTable(_, _): return false;
				default:
			}
		}
		return true;
	}

	static function hasHandler(body:Array<WasmInstruction>, from:Int, to:Int):Bool {
		for (position in from...to)
			if (body[position].match(Try(_) | TryTable(_, _)))
				return true;
		return false;
	}

	/** Whether running `instruction` may give some array other storage. */
	static function replaces(instruction:WasmInstruction, wrappers:Map<Int, Bool>,
			replacing:Map<Int, Bool>):Bool
		return switch instruction {
			case StructSet(type, field): field == WasmGcTypePlan.arrayDataFieldIndex() && wrappers.exists(type);
			case Call(callee): replacing.exists(callee);
			case CallIndirect(_): true;
			default: false;
		};

	/**
	 * The functions, by index, that may give some array other storage, themselves or through their calls, and then return
	 * or be caught within themselves.
	 */
	static function replacingFunctions(module:WasmModule, wrappers:Map<Int, Bool>,
			failing:Map<Int, Bool>):Map<Int, Bool> {
		var replacing:Map<Int, Bool> = [],
			callers:Map<Int, Array<Int>> = [],
			pending:Array<Int> = [],
			importCount = module.imports.length;
		function mark(index:Int):Void
			if (!replacing.exists(index)) {
				replacing.set(index, true);
				pending.push(index);
			}
		for (index in 0...importCount)
			mark(index);
		for (position in 0...module.functions.length) {
			var fn = module.functions[position], index = importCount + position;
			if (fn.encodedBody != null) {
				mark(index);
				continue;
			}
			var handles = hasHandler(fn.body, 0, fn.body.length);
			for (instruction in fn.body)
				switch instruction {
					case Call(callee) if (handles || !failing.exists(callee)):
						var list = callers.get(callee);
						if (list == null)
							callers.set(callee, [index]);
						else
							list.push(index);
					case Call(_):
					default:
						if (replaces(instruction, wrappers, replacing))
							mark(index);
				}
		}
		var next = 0;
		while (next < pending.length) {
			var list = callers.get(pending[next++]);
			if (list != null)
				for (caller in list)
					mark(caller);
		}
		return replacing;
	}

	/** Storage array type index of `wrapType`'s data field, or -1 if `wrapType` is not a concrete typed array wrapper. */
	static function wrapperStorageType(wrapType:Int,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>):Int {
		if (structFields == null)
			return -1;
		var fields = structFields(wrapType), data = WasmGcTypePlan.arrayDataFieldIndex();
		if (fields == null || data >= fields.length)
			return -1;
		return switch fields[data].type {
			case Value(Ref(refType)):
				switch refType.heap {
					case Type(storage): storage;
					default: -1;
				}
			default: -1;
		};
	}

	/** `fn` with the storage loads of its loops hoisted, or null where there is none to hoist. */
	static function hoist(fn:WasmFunction, wrapper:Int, replacing:Map<Int, Bool>, wrappers:Map<Int, Bool>,
			failing:Map<Int, Bool>, loader:(Int, Int, Int) -> Int,
			functionType:(Int) -> WasmFunctionType,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Null<WasmFunction> {
		var body = fn.body, ends = blockEnds(body), parameters = fn.type.parameters.length;
		var locals = fn.locals.copy(),
			preheaders:Map<Int, Array<WasmInstruction>> = [],
			reads:Map<Int, {local:Int, length:Int}> = [];
		// Reusable hoisted storage locals per storage type, shared across non-overlapping loops (including sequential
		// loops nested inside an earlier loop's exit arm, which can never resume that earlier loop).
		var storagePool:Map<Int, Array<Int>> = [],
			activeLoops:Array<{end:Int, exits:Map<Int, Bool>, used:Map<Int, Array<Int>>}> = [];
		var dataField = WasmGcTypePlan.arrayDataFieldIndex();
		for (start in 0...body.length) {
			while (activeLoops.length > 0 && activeLoops[activeLoops.length - 1].end <= start)
				activeLoops.pop();
			switch body[start] {
				case Loop(_):
				default:
					continue;
			}
			var end = ends[start], written:Map<Int, Bool> = [], keeps = true;
			if (end == null || hasHandler(body, start + 1, end))
				continue;
			var exits = exitPositions(body, start, end, ends);
			for (position in start + 1...end) {
				if (exits.exists(position))
					continue;
				switch body[position] {
					case LocalSet(local) | LocalTee(local): written.set(local, true);
					case Call(callee) if (failing.exists(callee)):
					default:
						if (replaces(body[position], wrappers, replacing))
							keeps = false;
				}
			}
			if (!keeps)
				continue;
			var busyLocals:Map<Int, Bool> = [];
			for (enc in activeLoops)
				if (!enc.exits.exists(start))
					for (list in enc.used)
						for (loc in list)
							busyLocals.set(loc, true);
			var loopLocals:Map<String, Int> = [],
				loopUsed:Map<Int, Array<Int>> = [],
				preheader:Array<WasmInstruction> = [];
			for (position in start + 1...end - 1) {
				if (reads.exists(position) || exits.exists(position))
					continue;
				var array = -1, paramType = -1, wrapType = -1, storage = -1, span = 0;
				switch [body[position], body[position + 1]] {
					case [LocalGet(a), StructGet(type, field)] if (field == dataField && wrappers.exists(type)
						&& !written.exists(a)):
						var s = wrapperStorageType(type, structFields);
						if (s >= 0) {
							array = a;
							paramType = type;
							wrapType = type;
							storage = s;
							span = 2;
						}
					case [LocalGet(a), RefCast(target)] if (position + 2 < end && !written.exists(a)):
						switch [target.heap, body[position + 2]] {
							case [Type(castType), StructGet(type, field)] if (castType == type && field == dataField
								&& wrappers.exists(type)):
								var s = wrapperStorageType(type, structFields);
								if (s >= 0) {
									array = a;
									paramType = wrapper;
									wrapType = type;
									storage = s;
									span = 3;
								}
							default:
						}
					default:
				}
				if (span == 0)
					continue;
				if (!feedsAccess(body, position + span, storage, functionType, structFields, callIndirectType))
					continue;
				var key = '$array:$storage', local = loopLocals.get(key);
				if (local == null) {
					var list = storagePool.get(storage);
					if (list == null) {
						list = [];
						storagePool.set(storage, list);
					}
					for (candidate in list)
						if (!busyLocals.exists(candidate)) {
							local = candidate;
							break;
						}
					if (local == null) {
						local = parameters + locals.length;
						locals.push({type: Ref({nullable: true, heap: Type(storage)})});
						list.push(local);
					}
					busyLocals.set(local, true);
					var usedList = loopUsed.get(storage);
					if (usedList == null)
						loopUsed.set(storage, [local]);
					else
						usedList.push(local);
					loopLocals.set(key, local);
					preheader.push(LocalGet(array));
					preheader.push(Call(loader(paramType, wrapType, storage)));
					preheader.push(LocalSet(local));
				}
				reads.set(position, {local: local, length: span});
			}
			if (preheader.length > 0) {
				preheaders.set(start, preheader);
				activeLoops.push({end: end, exits: exits, used: loopUsed});
			}
		}
		if (locals.length == fn.locals.length)
			return null;
		var result:Array<WasmInstruction> = [], position = 0;
		while (position < body.length) {
			var preheader = preheaders.get(position), read = reads.get(position);
			if (preheader != null)
				for (instruction in preheader)
					result.push(instruction);
			if (read != null) {
				result.push(LocalGet(read.local));
				position += read.length;
			} else
				result.push(body[position++]);
		}
		return new WasmFunction(fn.name, fn.type, locals, result);
	}

	/** The positions in the loop at `start` of the `if` arms that can only leave it. */
	static function exitPositions(body:Array<WasmInstruction>, start:Int, end:Int,
			ends:Map<Int, Int>):Map<Int, Bool> {
		var exits:Map<Int, Bool> = [];
		// How many blocks are open inside the loop, itself included.
		var level = 1;
		for (position in start + 1...end)
			switch body[position] {
				case Block(_) | Loop(_): level++;
				case If(_):
					level++;
					var close = ends[position];
					if (close == null)
						continue;
					var from = position + 1, nested = 0;
					for (at in position + 1...close + 1) {
						var arm = at == close || (nested == 0 && body[at].match(Else));
						switch body[at] {
							case Block(_) | Loop(_) | If(_): nested++;
							case End if (at != close): nested--;
							default:
						}
						if (!arm)
							continue;
						if (onlyLeaves(body, from, at, level))
							for (inside in from...at)
								exits.set(inside, true);
						from = at + 1;
					}
				case End: level--;
				default:
			}
		return exits;
	}

	/**
	 * Whether the arm from `from` to `to`, whose `if` is the `arm`th block open inside a loop, ends outside that loop: it
	 * ends in a branch out of it, a return or a throw, and no branch in it goes anywhere else but within it.
	 */
	static function onlyLeaves(body:Array<WasmInstruction>, from:Int, to:Int, arm:Int):Bool {
		if (to <= from)
			return false;
		var level = arm;
		// A branch to label `label` goes to the block `level - label`: below 1 is outside the loop.
		function stays(label:Int):Bool
			return level - label > arm || level - label < 1;
		for (position in from...to)
			switch body[position] {
				case Block(_) | Loop(_) | If(_): level++;
				case End: level--;
				case Br(label) | BrIf(label):
					if (!stays(label))
						return false;
				case BrTable(labels, fallback):
					if (!stays(fallback))
						return false;
					for (label in labels)
						if (!stays(label))
							return false;
				default:
			}
		return switch body[to - 1] {
			case Br(label): arm - label < 1;
			case Return | Unreachable | Throw(_): true;
			default: false;
		};
	}

	/**
	 * Whether the reference on the stack before `position` is the array operand of the access that follows its other
	 * operands. An access takes a nullable reference, which other consumers of the cast's result may not.
	 */
	static function feedsAccess(body:Array<WasmInstruction>, position:Int, storage:Int,
			functionType:(Int) -> WasmFunctionType,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Bool {
		var depth = 0, at = position;
		while (at < body.length) {
			var instruction = body[at];
			if (depth == 1)
				switch instruction {
					case ArrayGet(type) | ArrayGetSigned(type) | ArrayGetUnsigned(type):
						return type == storage;
					default:
				}
			if (depth == 2)
				switch instruction {
					case ArraySet(type):
						return type == storage;
					default:
				}
			var effect = WasmOptimizer.stackEffect(instruction, functionType, structFields, callIndirectType);
			if (effect < 0)
				return false;
			var pops = effect >> 8, pushes = effect & 0xff;
			if (depth < pops)
				return false;
			depth = depth - pops + pushes;
			at++;
		}
		return false;
	}

	/** The storage of the wrapper it is given as an array of type `storage`, or null. */
	static function loadFunction(paramType:Int, wrapType:Int, storage:Int):WasmFunction {
		var data = WasmGcTypePlan.arrayDataFieldIndex(),
			missing:Array<WasmInstruction> = [RefNull(None), Return];
		var body:Array<WasmInstruction> = if (paramType == wrapType) {
			[LocalGet(0), RefIsNull, If(null)].concat(missing).concat([
				End,
				LocalGet(0),
				StructGet(wrapType, data),
				Return
			]);
		} else {
			[LocalGet(0), RefIsNull, If(null)].concat(missing).concat([
				End,
				LocalGet(0),
				RefTest({nullable: false, heap: Type(wrapType)}),
				If(null),
				LocalGet(0),
				RefCast({nullable: false, heap: Type(wrapType)}),
				StructGet(wrapType, data),
				Return,
				End
			]).concat(missing);
		};
		var type:WasmFunctionType = {
			parameters: [Ref({nullable: true, heap: Type(paramType)})],
			results: [Ref({nullable: true, heap: Type(storage)})]
		};
		return new WasmFunction('$$wasm-gc:array-storage:$paramType:$wrapType:$storage', type, [], body);
	}

	/** For each block, loop, `if` or `try` in `body`, the position of its `end`. */
	static function blockEnds(body:Array<WasmInstruction>):Map<Int, Int> {
		var ends:Map<Int, Int> = [], open:Array<Int> = [];
		for (position in 0...body.length)
			switch body[position] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _): open.push(position);
				case End:
					// The body's own `end`, when it has one, closes nothing.
					var start = open.pop();
					if (start != null)
						ends.set(start, position);
				default:
			}
		return ends;
	}
}
