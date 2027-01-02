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
	public static function run(module:WasmModule, wrapper:Int, bytesType:Int = -1,
			managedBytesType:Int = -1):Void {
		if (wrapper < 0 && bytesType < 0 && managedBytesType < 0)
			return;
		// The walk of the wrapper's subtypes reads only flattened types.
		module.ensureFlattened();
		var wrappers = wrapper >= 0 ? wrapperTypes(module, wrapper) : new Map<Int, Bool>(),
			failing = failingFunctions(module),
			replacing = wrapper >= 0 ? replacingFunctions(module, wrappers, failing) : new Map<Int, Bool>(),
			immutableBytes = immutableBytesTypes(module, bytesType, managedBytesType),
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
			loaders:Map<String, Int> = [],
			bytesLoaders:Map<String, Int> = [];
		function loader(paramType:Int, wrapType:Int, storage:Int):Int {
			var key = '$paramType:$wrapType:$storage', index = loaders.get(key);
			if (index == null)
				loaders.set(key, index = module.addFunction(loadFunction(paramType, wrapType, storage)));
			return index;
		}
		function bytesLoader(type:Int, field:Int, resultType:WasmValueType):Int {
			var key = '$type:$field', index = bytesLoaders.get(key);
			if (index == null)
				bytesLoaders.set(key, index = module.addFunction(loadBytesFieldFunction(type, field, resultType)));
			return index;
		}
		for (index in 0...module.functions.length) {
			var fn = module.functions[index];
			if (fn.encodedBody != null)
				continue;
			var rewritten = hoist(fn, wrapper, replacing, wrappers, failing, immutableBytes, loader, bytesLoader,
				functionTypeOf, structFieldsOf, callIndirectTypeOf);
			if (rewritten != null)
				module.setFunction(importCount + index, rewritten);
		}
	}

	/**
	 * Returns the subset of `[bytesType, managedBytesType]` whose header fields (`0 = data`, `1 = offset`, `2 = length`)
	 * are never written by any `struct.set` in the module.
	 */
	static function immutableBytesTypes(module:WasmModule, bytesType:Int,
			managedBytesType:Int):Map<Int, Bool> {
		var result:Map<Int, Bool> = [];
		if (bytesType >= 0)
			result.set(bytesType, true);
		if (managedBytesType >= 0)
			result.set(managedBytesType, true);
		if (!result.iterator().hasNext())
			return result;
		for (fn in module.functions) {
			if (fn.encodedBody != null) {
				result.clear();
				return result;
			}
			for (instruction in fn.body)
				switch instruction {
					case StructSet(type, field) if (field <= 2 && result.exists(type)):
						result.remove(type);
					default:
				}
		}
		return result;
	}

	static function bytesFieldResultType(type:Int, field:Int,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>):Null<WasmValueType> {
		if (structFields == null)
			return null;
		var fields = structFields(type);
		if (fields == null || field >= fields.length)
			return null;
		return switch fields[field].type {
			case Value(Ref(refType)) if (field == 0):
				switch refType.heap {
					case Type(storage): Ref({nullable: true, heap: Type(storage)});
					default: null;
				}
			case Value(I32) if (field == 1 || field == 2):
				I32;
			default:
				null;
		};
	}

	static function bytesStorageType(type:Int,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>):Int {
		if (structFields == null)
			return -1;
		var fields = structFields(type);
		if (fields == null || fields.length == 0)
			return -1;
		return switch fields[0].type {
			case Value(Ref(refType)):
				switch refType.heap {
					case Type(storage): storage;
					default: -1;
				}
			default:
				-1;
		};
	}

	static function loadBytesFieldFunction(type:Int, field:Int, resultType:WasmValueType):WasmFunction {
		var fallback:WasmInstruction = field == 0 ? RefNull(None) : I32Const(0);
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			RefIsNull,
			If(null),
			fallback,
			Return,
			End,
			LocalGet(0),
			StructGet(type, field),
			Return
		];
		var fnType:WasmFunctionType = {
			parameters: [Ref({nullable: true, heap: Type(type)})],
			results: [resultType]
		};
		return new WasmFunction('$$wasm-gc:bytes-field:$type:$field', fnType, [], body);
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
			failing:Map<Int, Bool>, immutableBytes:Map<Int, Bool>, loader:(Int, Int, Int) -> Int,
			bytesLoader:(Int, Int, WasmValueType) -> Int,
			functionType:(Int) -> WasmFunctionType,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Null<WasmFunction> {
		var body = fn.body, ends = blockEnds(body), parameters = fn.type.parameters.length;
		var nonNullAtLoop = provenNonNullAtLoops(body);
		var locals = fn.locals.copy(),
			preheaders:Map<Int, Array<WasmInstruction>> = [],
			reads:Map<Int, {local:Int, length:Int}> = [];
		var hasBytesTypes = immutableBytes.iterator().hasNext();
		// Reusable hoisted storage locals per storage type, shared across non-overlapping loops (including sequential
		// loops nested inside an earlier loop's exit arm, which can never resume that earlier loop).
		var storagePool:Map<Int, Array<Int>> = [],
			i32Pool:Array<Int> = [],
			activeLoops:Array<{end:Int, exits:Map<Int, Bool>, used:Array<Int>}> = [];
		var dataField = WasmGcTypePlan.arrayDataFieldIndex();
		for (start in 0...body.length) {
			while (activeLoops.length > 0 && activeLoops[activeLoops.length - 1].end <= start)
				activeLoops.pop();
			switch body[start] {
				case Loop(_):
				default:
					continue;
			}
			var end = ends[start], written:Map<Int, Bool> = [], keeps = wrapper >= 0;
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
						if (keeps && replaces(body[position], wrappers, replacing))
							keeps = false;
				}
			}
			if (!keeps && !hasBytesTypes)
				continue;
			var busyLocals:Map<Int, Bool> = [];
			for (enc in activeLoops)
				if (!enc.exits.exists(start))
					for (loc in enc.used)
						busyLocals.set(loc, true);
			var loopLocals:Map<String, Int> = [],
				bytesDataHoisted:Map<Int, Bool> = [],
				bytesNonNull:Map<Int, Bool> = [],
				loopUsed:Array<Int> = [],
				preheader:Array<WasmInstruction> = [];
			function allocStorageLocal(storage:Int):Int {
				var list = storagePool.get(storage);
				if (list == null) {
					list = [];
					storagePool.set(storage, list);
				}
				for (candidate in list)
					if (!busyLocals.exists(candidate)) {
						busyLocals.set(candidate, true);
						loopUsed.push(candidate);
						return candidate;
					}
				var local = parameters + locals.length;
				locals.push({type: Ref({nullable: true, heap: Type(storage)})});
				list.push(local);
				busyLocals.set(local, true);
				loopUsed.push(local);
				return local;
			}
			function allocI32Local():Int {
				for (candidate in i32Pool)
					if (!busyLocals.exists(candidate)) {
						busyLocals.set(candidate, true);
						loopUsed.push(candidate);
						return candidate;
					}
				var local = parameters + locals.length;
				locals.push({type: I32});
				i32Pool.push(local);
				busyLocals.set(local, true);
				loopUsed.push(local);
				return local;
			}
			function localIsNonNullable(index:Int):Bool {
				var t:WasmValueType = index < parameters ? fn.type.parameters[index] : locals[index - parameters].type;
				return switch t {
					case Ref(refType): !refType.nullable;
					default: false;
				};
			}
			// Track bytes locals guarded by a `ref.is_null` trap at the top of the loop (or non-nullable by type).
			if (hasBytesTypes) {
				var pos = start + 1;
				while (pos + 2 < end) {
					switch [body[pos], body[pos + 1]] {
						case [LocalGet(b), If(_)] if (!written.exists(b)):
							var close = ends[pos + 1];
							if (close != null && exits.exists(close - 1) && pos + 2 < close
								&& body[close - 1].match(Unreachable | Return | Throw(_)))
								bytesNonNull.set(b, true);
						default:
					}
					pos++;
				}
			}
			// Pass 1: array storage loads & immutable Bytes data/header fields.
			for (position in start + 1...end - 1) {
				if (reads.exists(position) || exits.exists(position))
					continue;
				if (keeps) {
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
					if (span != 0 && feedsAccess(body, position + span, storage, functionType, structFields,
						callIndirectType)) {
						var key = 'a:$array:$storage', local = loopLocals.get(key);
						if (local == null) {
							local = allocStorageLocal(storage);
							loopLocals.set(key, local);
							var loopNonNull = nonNullAtLoop.get(start);
							var nonNull = localIsNonNullable(array)
								|| (loopNonNull != null && loopNonNull.exists(array));
							preheader.push(LocalGet(array));
							if (nonNull && paramType == wrapType)
								preheader.push(StructGet(wrapType, dataField));
							else
								preheader.push(Call(loader(paramType, wrapType, storage)));
							preheader.push(LocalSet(local));
						}
						reads.set(position, {local: local, length: span});
						continue;
					}
				}
				if (hasBytesTypes) {
					switch [body[position], body[position + 1]] {
						case [LocalGet(b), StructGet(type, 0)] if (immutableBytes.exists(type) && !written.exists(b)):
							var storage = bytesStorageType(type, structFields);
							if (storage >= 0 && (localIsNonNullable(b)
								|| feedsAccess(body, position + 2, storage, functionType, structFields,
								callIndirectType))) {
								var key = 'b:$b:$type:0', local = loopLocals.get(key);
								if (local == null) {
									var resType = bytesFieldResultType(type, 0, structFields);
									if (resType != null) {
										local = allocStorageLocal(storage);
										loopLocals.set(key, local);
										bytesDataHoisted.set(b, true);
										if (localIsNonNullable(b)) {
											preheader.push(LocalGet(b));
											preheader.push(StructGet(type, 0));
										} else {
											preheader.push(LocalGet(b));
											preheader.push(Call(bytesLoader(type, 0, resType)));
										}
										preheader.push(LocalSet(local));
									}
								}
								if (local != null)
									reads.set(position, {local: local, length: 2});
							}
						default:
					}
				}
			}
			// Pass 2: immutable Bytes offset (field 1) and length (field 2).
			// - Field 1 (`offset`) is safe when `b` is non-nullable, guarded non-null, or paired with a hoisted data
			//   read (`bytesDataHoisted`) in the same loop (since null `data` already traps on the array op).
			// - Field 2 (`length`) is safe when `b` is non-nullable or guarded non-null (so a null receiver still
			//   traps with NullAccess rather than turning into an out-of-bounds check).
			if (hasBytesTypes) {
				for (position in start + 1...end - 1) {
					if (reads.exists(position) || exits.exists(position))
						continue;
					switch [body[position], body[position + 1]] {
						case [LocalGet(b), StructGet(type, field)] if ((field == 1 || field == 2)
							&& immutableBytes.exists(type) && !written.exists(b)):
							var nonNull = localIsNonNullable(b) || bytesNonNull.exists(b);
							var safe = field == 1 ? (nonNull || bytesDataHoisted.exists(b)) : nonNull;
							if (!safe)
								continue;
							var key = 'b:$b:$type:$field', local = loopLocals.get(key);
							if (local == null) {
								local = allocI32Local();
								loopLocals.set(key, local);
								preheader.push(LocalGet(b));
								if (localIsNonNullable(b))
									preheader.push(StructGet(type, field));
								else
									preheader.push(Call(bytesLoader(type, field, I32)));
								preheader.push(LocalSet(local));
							}
							reads.set(position, {local: local, length: 2});
						default:
					}
				}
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

	/**
	 * For each `Loop` position in `body`, the locals proven non-null on entry to that loop. Used to emit an inline
	 * `struct.get` in the preheader instead of calling the guarded loader helper.
	 */
	static function provenNonNullAtLoops(body:Array<WasmInstruction>):Map<Int, Map<Int, Bool>> {
		var result:Map<Int, Map<Int, Bool>> = [],
			nonNull:Map<Int, Bool> = [],
			reachable = true,
			len = body.length,
			scopes:Array<{
				kind:Int,
				entryReachable:Bool,
				entryNonNull:Map<Int, Bool>,
				elseNonNullLocal:Int,
				hasExit:Bool,
				exitNonNull:Null<Map<Int, Bool>>
			}> = [];
		function copy(src:Map<Int, Bool>):Map<Int, Bool> {
			var dst:Map<Int, Bool> = [];
			for (k => _ in src)
				dst.set(k, true);
			return dst;
		}
		function intersect(a:Map<Int, Bool>, b:Map<Int, Bool>):Map<Int, Bool> {
			var out:Map<Int, Bool> = [];
			for (k => _ in a)
				if (b.exists(k))
					out.set(k, true);
			return out;
		}
		function mergeInto(target:{hasExit:Bool, exitNonNull:Null<Map<Int, Bool>>}, flags:Map<Int, Bool>):Void {
			if (!target.hasExit) {
				target.hasExit = true;
				target.exitNonNull = copy(flags);
			} else if (target.exitNonNull != null) {
				target.exitNonNull = intersect(target.exitNonNull, flags);
			}
		}
		function mergeBranch(depth:Int):Void {
			if (!reachable || depth < 0 || depth >= scopes.length)
				return;
			var target = scopes[scopes.length - 1 - depth];
			if (target.kind != 1)
				mergeInto(target, nonNull);
		}
		function killWrittenInBody(start:Int, flags:Map<Int, Bool>):Void {
			var depth = 1, i = start + 1;
			while (i < len && depth > 0) {
				switch body[i] {
					case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _): depth++;
					case End: depth--;
					case LocalSet(local) | LocalTee(local): flags.remove(local);
					default:
				}
				i++;
			}
		}
		var index = 0;
		while (index < len) {
			var ins = body[index];
			if (reachable && index + 1 < len) {
				switch [ins, body[index + 1]] {
					case [LocalGet(local), RefIsNull] if (index + 2 < len):
						switch body[index + 2] {
							case BrIf(depth):
								mergeBranch(depth);
								nonNull.set(local, true);
								index += 3;
								continue;
							default:
						}
					case [LocalGet(local),
						StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayLen]:
						nonNull.set(local, true);
					case [LocalGet(local), RefCast(target)] if (!target.nullable):
						nonNull.set(local, true);
					default:
				}
			}
			switch ins {
				case Block(_):
					scopes.push({
						kind: 0,
						entryReachable: reachable,
						entryNonNull: copy(nonNull),
						elseNonNullLocal: -1,
						hasExit: false,
						exitNonNull: null
					});
				case Loop(_):
					if (reachable) {
						result.set(index, copy(nonNull));
						killWrittenInBody(index, nonNull);
					}
					scopes.push({
						kind: 1,
						entryReachable: reachable,
						entryNonNull: copy(nonNull),
						elseNonNullLocal: -1,
						hasExit: false,
						exitNonNull: null
					});
				case If(_):
					var elseLocal = -1;
					if (reachable && index >= 2 && body[index - 1] == RefIsNull)
						switch body[index - 2] {
							case LocalGet(local) | LocalTee(local): elseLocal = local;
							default:
						}
					scopes.push({
						kind: 2,
						entryReachable: reachable,
						entryNonNull: copy(nonNull),
						elseNonNullLocal: elseLocal,
						hasExit: false,
						exitNonNull: null
					});
				case Else:
					if (scopes.length > 0) {
						var top = scopes[scopes.length - 1];
						if (reachable)
							mergeInto(top, nonNull);
						top.kind = 3;
						reachable = top.entryReachable;
						nonNull = copy(top.entryNonNull);
						if (reachable && top.elseNonNullLocal >= 0)
							nonNull.set(top.elseNonNullLocal, true);
					}
				case Try(_) | TryTable(_, _):
					scopes.push({
						kind: 4,
						entryReachable: reachable,
						entryNonNull: [],
						elseNonNullLocal: -1,
						hasExit: false,
						exitNonNull: null
					});
				case Catch(_):
					if (scopes.length > 0) {
						var top = scopes[scopes.length - 1];
						if (reachable)
							mergeInto(top, nonNull);
						top.kind = 5;
						reachable = top.entryReachable;
						nonNull = [];
					}
				case End:
					if (scopes.length > 0) {
						var top = scopes.pop();
						if (top != null && top.kind != 1) {
							if (reachable)
								mergeInto(top, nonNull);
							if (top.kind == 2 && top.entryReachable) {
								var fallthrough = copy(top.entryNonNull);
								if (top.elseNonNullLocal >= 0)
									fallthrough.set(top.elseNonNullLocal, true);
								mergeInto(top, fallthrough);
							}
							if (top.hasExit && top.exitNonNull != null) {
								reachable = true;
								nonNull = top.exitNonNull;
							} else {
								reachable = false;
								nonNull = [];
							}
						}
					}
				case Br(depth):
					mergeBranch(depth);
					reachable = false;
					nonNull = [];
				case BrIf(depth):
					mergeBranch(depth);
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						mergeBranch(depth);
					mergeBranch(defaultDepth);
					reachable = false;
					nonNull = [];
				case Unreachable | Return | Throw(_):
					reachable = false;
					nonNull = [];
				case LocalSet(local) | LocalTee(local) if (reachable):
					var fresh = index > 0 && switch body[index - 1] {
						case StructNew(_) | StructNewDefault(_) | ArrayNew(_) | ArrayNewDefault(_)
							| ArrayNewData(_, _): true;
						default: false;
					};
					if (fresh)
						nonNull.set(local, true);
					else
						nonNull.remove(local);
					if (ins.match(LocalTee(_)) && index + 1 < len)
						switch body[index + 1] {
							case StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayLen:
								nonNull.set(local, true);
							case RefCast(target) if (!target.nullable):
								nonNull.set(local, true);
							case RefIsNull if (index + 2 < len):
								switch body[index + 2] {
									case BrIf(depth):
										mergeBranch(depth);
										nonNull.set(local, true);
										index += 3;
										continue;
									default:
								}
							default:
						}
				default:
			}
			index++;
		}
		return result;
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
