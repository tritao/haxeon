package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValidator;
import compiler.core.InternalError;
import std.bytes.BytesBuffer;
import std.memory.Arena;

/** Small target-level cleanup passes over a lowered function body, safe before an external Wasm optimizer. */
class WasmOptimizer {
	/** How far past a local's write its one read may be for `forward` to consider it: a large struct's fields are all loaded, then all used. */
	static inline final FORWARD_WINDOW = 2048;

	/** The most instructions of one computation `sinkToRead` moves. */
	static inline final SINK_LIMIT = 32;

	/**
	 * Lowering gives every value a local, so most locals carry a value from where it is computed to its one use. This
	 * keeps such a value on the operand stack instead, and drops the slots no instruction uses any more:
	 *
	 * - a local written once and read once, when the instructions between the two leave the stack as they found it
	 *   and never reach below it, loses both: the value stays where it was computed, under what they push and pop. It is
	 *   computed at the same point as before, so their side effects keep their order. Only straight-line instructions
	 *   whose operands are known qualify (`stackEffect`); a call's come from `functionType`.
	 * - otherwise, when the value's computation has no side effect, it moves down to the read, as LLVM's WebAssembly
	 *   register stackifier sinks a definition to its use, unless something on the way writes a local or a field,
	 *   element, global or memory it reads (`sinkToRead`);
	 * - a write read only by the next instruction becomes a `local.tee`;
	 * - a write never read becomes a `drop`, so a computation that can trap still runs, and a constant or a read
	 *   followed by a `drop` goes away.
	 *
	 * A Wasm GC object whose fields are written as soon as it is made is made with them (`WasmStructInitialization`), which
	 * reads the fields' values in the order most were computed in, so more of them stay on the stack.
	 *
	 * The locals left then share slots where their values are never live at once (`WasmLocalCoalescing`).
	 * A dead reference to an object the function made is cleared from its local ahead of a loop that calls or allocates,
	 * so an engine that takes every local for a root can free it (`WasmDeadReferenceClearing`).
	 *
	 * On wasm32 a reference live across a safepoint is also read by its root snapshot, so it is never read once and
	 * stays in its local, where the collector finds it.
	 */
	public static function compactLocals(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int,
			scratch:WasmBodyScratch,
			functionType:(Int) -> WasmFunctionType, ?structFields:(Int) -> Null<Array<WasmFieldType>>,
			?callIndirectType:(Int) -> Null<WasmFunctionType>):{
				body:Array<WasmInstruction>,
				locals:Array<WasmLocal>
			} {
		scratch.load(body);
		var compacted = compactScratch(locals, parameters, scratch, functionType, structFields, callIndirectType);
		return {body: scratch.result(), locals: compacted};
	}

	/** `compactLocals` of the body in `scratch`, where it leaves the result; returns the locals. */
	static function compactScratch(locals:Array<WasmLocal>, parameters:Int, scratch:WasmBodyScratch,
			functionType:(Int) -> WasmFunctionType, structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>, checkNullableFunc:Int = -1):Array<WasmLocal> {
		var arena = scratch.arena, start = arena.save();
		do {
			while (forward(scratch, parameters + locals.length, functionType, structFields, callIndirectType)) {
				scratch.swap();
				arena.restore(start);
			}
			arena.restore(start);
		} while (structFields != null
			&& WasmStructInitialization.fold(scratch, functionType, structFields, callIndirectType));
		var retained = dropUnusedLocals(scratch, locals, parameters);
		arena.restore(start);
		// Simplify stackified `i32.eqz; i32.eqz` and `ref.null; ref.eq` before must-fact analysis.
		optimizeScratch(scratch);
		// Before coalescing, so reusing a local slot in a sibling loop cannot hide a dominating non-null or cast fact.
		if (dropRedundantChecks(scratch, checkNullableFunc)) {
			optimizeScratch(scratch);
			arena.restore(start);
		}
		retained = WasmLocalCoalescing.run(scratch, retained, parameters);
		arena.restore(start);
		// After slots are shared, so a slot written again soon is not also cleared before that.
		WasmDeadReferenceClearing.run(scratch, retained, parameters);
		arena.restore(start);
		optimizeScratch(scratch);
		return retained;
	}

	/** Renumbers the locals of the body in `scratch` without those no instruction uses; returns the ones left. */
	static function dropUnusedLocals(scratch:WasmBodyScratch, locals:Array<WasmLocal>,
			parameters:Int):Array<WasmLocal> {
		var body = scratch.body, count = locals.length, slots = scratch.arena.alloc<Int>(count), used = 0;
		slots.fill(-1);
		for (instruction in body)
			switch instruction {
				case LocalGet(index) | LocalSet(index) | LocalTee(index) if (index >= parameters):
					if (index - parameters >= count)
						throw new InternalError('Missing Wasm local $index during compaction');
					if (slots.get(index - parameters) < 0) {
						slots.set(index - parameters, 0);
						used++;
					}
				default:
			}
		if (used == count)
			return locals;
		var retained:Array<WasmLocal> = [];
		for (index in 0...count)
			if (slots.get(index) >= 0) {
				slots.set(index, parameters + retained.length);
				retained.push(locals[index]);
			}
		for (position in 0...body.length)
			switch body[position] {
				case LocalGet(index) if (index >= parameters):
					body[position] = scratch.localGet(slots.get(index - parameters));
				case LocalSet(index) if (index >= parameters):
					body[position] = scratch.localSet(slots.get(index - parameters));
				case LocalTee(index) if (index >= parameters):
					body[position] = scratch.localTee(slots.get(index - parameters));
				default:
			}
		return retained;
	}

	/** Minimum defined functions before optimizing/compacting in parallel. */
	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/** Optimizes every non-pre-encoded function body in `module` (including runtime and adapter helpers). */
	public static function optimizeModule(module:WasmModule):Void
		compactAndOptimizeModule(module, null);

	/**
	 * Runs target-level `optimize` and local compaction (`compactLocals`) on every non-pre-encoded function body in
	 * `module`, parallelized across worker threads. `compactIndices` is accepted for callers that track lowered
	 * functions, while runtime and adapter helpers are also compacted so their locals coalesce and stackify.
	 */
	public static function compactAndOptimizeModule(module:WasmModule, ?compactIndices:Map<Int, Bool>):Void {
		var count = module.functions.length;
		if (count == 0)
			return;
		module.ensureFlattened();
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		var importCount = module.imports.length;
		var functionTypes = [for (i in 0...module.functionCount()) module.functionType(i)];
		var structFields:Array<Null<Array<WasmFieldType>>> = [for (i in 0...module.knownTypeCount())
			switch module.knownTypeAt(i).composite {
				case Struct(fields): fields;
				default: null;
			}];
		var callIndirectTypes:Array<Null<WasmFunctionType>> = [for (i in 0...module.knownTypeCount())
			switch module.knownTypeAt(i).composite {
				case Func(type): type;
				default: null;
			}];
		var globalTypes = [for (global in module.globals) global.type];
		var checkNullableFunc = -1;
		for (index in 0...count)
			if (module.functions[index].name == "$checked-dynamic-cast:check-nullable"
				&& module.functions[index].type.parameters.length == 2
				&& module.functions[index].type.results.length == 0) {
				checkNullableFunc = importCount + index;
				break;
			}
		// Made once, not for every function.
		var functionTypeOf:(Int) -> WasmFunctionType = index -> functionTypes[index],
			structFieldsOf:(Int) -> Null<Array<WasmFieldType>> = index -> structFields[index],
			callIndirectTypeOf:(Int) -> Null<WasmFunctionType> = index -> callIndirectTypes[index];
		function compacted(fn:WasmFunction, scratch:WasmBodyScratch):WasmFunction {
			scratch.load(fn.body);
			dropKnownCasts(module, fn, scratch, functionTypes, globalTypes, structFields);
			optimizeScratch(scratch);
			var locals = compactScratch(fn.locals, fn.type.parameters.length, scratch, functionTypeOf, structFieldsOf,
				callIndirectTypeOf, checkNullableFunc);
			return new WasmFunction(fn.name, fn.type, locals, scratch.result());
		}
		if (threads <= 1) {
			var scratch = new WasmBodyScratch();
			for (index in 0...count) {
				var fn = module.functions[index];
				if (fn.encodedBody == null && fn.body.length > 0)
					module.setFunction(importCount + index, compacted(fn, scratch));
			}
			return;
		}
		var functions = module.functions;
		var results:Array<Null<WasmFunction>> = [for (_ in 0...count) null];
		compiler.core.Parallel.forEachWith(count, threads, () -> new WasmBodyScratch(), (index, scratch) -> {
			var fn = functions[index];
			if (fn.encodedBody == null && fn.body.length > 0)
				results[index] = compacted(fn, scratch);
		}, 16);
		for (index in 0...count) {
			var updated = results[index];
			if (updated != null)
				module.setFunction(importCount + index, updated);
		}
	}

	/**
	 * Replaces each call of a function that takes nothing and only answers a constant with that constant, and optimizes the
	 * bodies that had one, which drops the branches it decides: without `wasmHostStacks` a host stack has no bytes, and what
	 * reads and names one goes. For a release module alone, as a patch may give the function another body; and after the unit
	 * cache stored the bodies, which it keys by what their own function says, not by what a callee answers.
	 */
	public static function propagateConstantCalls(module:WasmModule):Void {
		var imports = module.imports.length, constants:Map<Int, WasmInstruction> = [];
		for (index in 0...module.functions.length) {
			var fn = module.functions[index];
			if (fn.encodedBody != null || fn.type.parameters.length != 0 || fn.type.results.length != 1)
				continue;
			if (fn.body.length == 1 || (fn.body.length == 2 && fn.body[1] == Return))
				switch fn.body[0] {
					case I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_):
						constants.set(imports + index, fn.body[0]);
					default:
				}
		}
		for (index in 0...module.functions.length) {
			var fn = module.functions[index];
			if (fn.encodedBody != null || !fn.body.any(instruction -> switch instruction {
				case Call(target): constants.exists(target);
				default: false;
			}))
				continue;
			var body:Array<WasmInstruction> = [], position = 0;
			while (position < fn.body.length) {
				var instruction = fn.body[position++];
				switch instruction {
					case Call(target) if (constants.exists(target)):
						var constant = constants.get(target);
						body.push(constant);
						// A condition kept in a local too is tested as the constant itself, which the optimizer decides.
						if (position + 1 < fn.body.length && fn.body[position + 1].match(If(_)))
							switch fn.body[position] {
								case LocalTee(local):
									body.push(LocalSet(local));
									body.push(constant);
									position++;
								default:
							}
					default:
						body.push(instruction);
				}
			}
			module.setFunction(imports + index, new WasmFunction(fn.name, fn.type, fn.locals, optimize(body)));
		}
	}

	/**
	 * Drops each `ref.cast` of a value whose static type is already the one it casts to, answers each `ref.test` that the
	 * instruction producing its value already satisfies, and names the null of a struct or array type `none`, their common
	 * null, whose type index is one byte.
	 */
	static function dropKnownCasts(module:WasmModule, fn:WasmFunction, scratch:WasmBodyScratch,
			functionTypes:Array<WasmFunctionType>, globalTypes:Array<WasmValueType>,
			structFields:Array<Null<Array<WasmFieldType>>>):Void {
		var body = scratch.body, parameters = fn.type.parameters;
		function localType(local:Int):WasmValueType
			return local < parameters.length ? parameters[local] : fn.locals[local - parameters.length].type;
		/** Whether the value `body[index]` leaves on the stack, by its static type there, is a `target`. */
		function leaves(index:Int, target:WasmRefType):Bool
			return switch body[index] {
				case LocalGet(local) | LocalTee(local): castHolds(localType(local), target, module);
				case GlobalGet(global): castHolds(globalTypes[global], target, module);
				case StructGet(type, field):
					var fields = structFields[type];
					switch (fields == null ? I8 : fields[field].type) {
						case Value(type): castHolds(type, target, module);
						default: false;
					}
				case ArrayGet(type):
					switch module.knownTypeAt(type).composite {
						case Array({type: Value(element)}): castHolds(element, target, module);
						default: false;
					}
				case Call(callee):
					var results = functionTypes[callee].results;
					results.length > 0 && castHolds(results[results.length - 1], target, module);
				case RefCast(type): isReferenceSubtype(type, target, module);
				default: false;
			};
		/** Whether `body[at]` produces a value whose runtime type is already known to satisfy `target`, looking through wider local copies. */
		function knownTarget(at:Int, target:WasmRefType):Bool {
			var cursor = at;
			for (_ in 0...4) {
				if (cursor < 0)
					return false;
				if (leaves(cursor, target))
					return true;
				switch body[cursor] {
					case LocalTee(_):
						cursor--;
					case LocalGet(local) if (cursor >= 2 && writes(body[cursor - 1], local)):
						cursor -= 2;
					default:
						return false;
				}
			}
			return false;
		}
		for (index in 0...body.length)
			switch body[index] {
				case RefNull(Type(type)) if (!module.knownTypeAt(type).composite.match(Func(_))):
					body[index] = scratch.nullNone;
				case RefCast(target) if (index > 0 && leaves(index - 1, target)):
					body[index] = Nop;
				case RefTest(target) if (index > 0):
					// A test takes any reference, so unlike a cast it may look past locals of a wider type to what was just
					// stored in them: the value is still read where it was, and the test's answer is known.
					switch body[index - 1] {
						case LocalGet(_):
							if (knownTarget(index - 1, target)) {
								body[index - 1] = Nop;
								body[index] = I32Const(1);
							}
						case LocalTee(local):
							if (knownTarget(index - 1, target)) {
								body[index - 1] = LocalSet(local);
								body[index] = I32Const(1);
							}
						default:
					}
				default:
			}
	}

	/**
	 * Eliminates dominated redundant `$checked-dynamic-cast:check-nullable(local, constTypeId)` calls and
	 * redundant `local.get x; ref.is_null; if (void) { ...; unreachable } end` / `local.get x; ref.is_null` checks.
	 *
	 * Performs a structured forward must-fact dataflow analysis across `block`, `loop`, `if`/`else`, `try`/`catch`,
	 * `try_table`, `br`, `br_if`, `br_table`, and unreachable tails:
	 * - preserves facts across loops only for locals never written anywhere inside the loop body,
	 * - preserves facts into `catch` / `try_table` handlers only for locals never written inside the protected body,
	 * - merges all reachable branch, catch, and fallthrough paths at every label exit via intersection, and
	 * - tracks reachability so dead tails after unconditional transfers neither corrupt facts nor get rewritten.
	 */
	static function dropRedundantChecks(scratch:WasmBodyScratch, checkNullableFunc:Int):Bool {
		var body = scratch.body, len = body.length, changed = false;
		if (len < 3)
			return false;
		var checkedCasts = new Map<Int, Int>(),
			nonNull = new Map<Int, Bool>(),
			nonNullFields = new Map<String, Bool>(),
			fieldLocals = new Map<String, Int>(),
			reachable = true,
			scopes:Array<{
				kind:Int, // 0 = block, 1 = loop, 2 = if-then, 3 = if-else, 4 = try-body, 5 = try-catch, 6 = try-table
				entryReachable:Bool,
				entryChecks:Map<Int, Int>,
				entryNonNull:Map<Int, Bool>,
				entryNonNullFields:Map<String, Bool>,
				entryFieldLocals:Map<String, Int>,
				catchChecks:Null<Map<Int, Int>>,
				catchNonNull:Null<Map<Int, Bool>>,
				hasExit:Bool,
				exitChecks:Null<Map<Int, Int>>,
				exitNonNull:Null<Map<Int, Bool>>,
				exitNonNullFields:Null<Map<String, Bool>>,
				exitFieldLocals:Null<Map<String, Int>>
			}> = [];
		function copyChecks(src:Map<Int, Int>):Map<Int, Int> {
			var dst = new Map<Int, Int>();
			for (k => v in src)
				dst.set(k, v);
			return dst;
		}
		function copyFlags(src:Map<Int, Bool>):Map<Int, Bool> {
			var dst = new Map<Int, Bool>();
			for (k => v in src)
				dst.set(k, v);
			return dst;
		}
		function copyStrFlags(src:Map<String, Bool>):Map<String, Bool> {
			var dst = new Map<String, Bool>();
			for (k => v in src)
				dst.set(k, v);
			return dst;
		}
		function copyStrInts(src:Map<String, Int>):Map<String, Int> {
			var dst = new Map<String, Int>();
			for (k => v in src)
				dst.set(k, v);
			return dst;
		}
		function clearFields():Void {
			nonNullFields = new Map<String, Bool>();
			fieldLocals = new Map<String, Int>();
		}
		function killLocalFields(local:Int):Void {
			var prefix = '$local:';
			var dropFlags:Array<String> = [];
			for (k => _ in nonNullFields)
				if (k.startsWith(prefix))
					dropFlags.push(k);
			for (k in dropFlags)
				nonNullFields.remove(k);
			var dropLocals:Array<String> = [];
			for (k => v in fieldLocals)
				if (v == local || k.startsWith(prefix))
					dropLocals.push(k);
			for (k in dropLocals)
				fieldLocals.remove(k);
		}
		function killStructField(field:Int):Void {
			var suffix = ':$field';
			var dropFlags:Array<String> = [];
			for (k => _ in nonNullFields)
				if (k.endsWith(suffix))
					dropFlags.push(k);
			for (k in dropFlags)
				nonNullFields.remove(k);
			var dropLocals:Array<String> = [];
			for (k => _ in fieldLocals)
				if (k.endsWith(suffix))
					dropLocals.push(k);
			for (k in dropLocals)
				fieldLocals.remove(k);
		}
		function killWrittenInBody(start:Int, stopAtCatch:Bool, checks:Map<Int, Int>, flags:Map<Int, Bool>):Void {
			var depth = 1, i = start + 1;
			while (i < len && depth > 0) {
				switch body[i] {
					case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
						depth++;
					case Catch(_) if (stopAtCatch && depth == 1):
						break;
					case End:
						depth--;
					case LocalSet(local) | LocalTee(local):
						checks.remove(local);
						flags.remove(local);
					default:
				}
				i++;
			}
		}
		function intersectChecks(a:Map<Int, Int>, b:Map<Int, Int>):Map<Int, Int> {
			var out = new Map<Int, Int>();
			for (k => v in a)
				if (b.get(k) == v)
					out.set(k, v);
			return out;
		}
		function intersectFlags(a:Map<Int, Bool>, b:Map<Int, Bool>):Map<Int, Bool> {
			var out = new Map<Int, Bool>();
			for (k => _ in a)
				if (b.exists(k))
					out.set(k, true);
			return out;
		}
		function intersectStrFlags(a:Map<String, Bool>, b:Map<String, Bool>):Map<String, Bool> {
			var out = new Map<String, Bool>();
			for (k => _ in a)
				if (b.exists(k))
					out.set(k, true);
			return out;
		}
		function intersectStrInts(a:Map<String, Int>, b:Map<String, Int>):Map<String, Int> {
			var out = new Map<String, Int>();
			for (k => v in a)
				if (b.get(k) == v)
					out.set(k, v);
			return out;
		}
		function mergeIntoExit(target:{
			hasExit:Bool,
			exitChecks:Null<Map<Int, Int>>,
			exitNonNull:Null<Map<Int, Bool>>,
			exitNonNullFields:Null<Map<String, Bool>>,
			exitFieldLocals:Null<Map<String, Int>>
		}, checks:Map<Int, Int>, flags:Map<Int, Bool>, fFlags:Map<String, Bool>,
				fLocals:Map<String, Int>):Void {
			if (!target.hasExit) {
				target.hasExit = true;
				target.exitChecks = copyChecks(checks);
				target.exitNonNull = copyFlags(flags);
				target.exitNonNullFields = copyStrFlags(fFlags);
				target.exitFieldLocals = copyStrInts(fLocals);
			} else {
				var existingChecks = target.exitChecks, existingFlags = target.exitNonNull;
				if (existingChecks != null)
					target.exitChecks = intersectChecks(existingChecks, checks);
				if (existingFlags != null)
					target.exitNonNull = intersectFlags(existingFlags, flags);
				var existingFFlags = target.exitNonNullFields, existingFLocals = target.exitFieldLocals;
				if (existingFFlags != null)
					target.exitNonNullFields = intersectStrFlags(existingFFlags, fFlags);
				if (existingFLocals != null)
					target.exitFieldLocals = intersectStrInts(existingFLocals, fLocals);
			}
		}
		function mergeBranch(depth:Int):Void {
			if (!reachable || depth < 0 || depth >= scopes.length)
				return;
			var target = scopes[scopes.length - 1 - depth];
			if (target.kind != 1)
				mergeIntoExit(target, checkedCasts, nonNull, nonNullFields, fieldLocals);
		}
		function makeUnreachable():Void {
			reachable = false;
			checkedCasts = new Map<Int, Int>();
			nonNull = new Map<Int, Bool>();
			clearFields();
		}
		function isAlwaysNonNull(ins:WasmInstruction):Bool
			return switch ins {
				case StructNew(_) | StructNewDefault(_) | ArrayNew(_) | ArrayNewDefault(_) | ArrayNewData(_, _): true;
				default: false;
			};
		var index = 0;
		while (index < len) {
			var ins = body[index];
			if (reachable) {
				// Pattern 1: [LocalGet(local), I32Const(typeId), Call(checkNullableFunc)]
				if (checkNullableFunc >= 0 && index + 2 < len) {
					switch [ins, body[index + 1], body[index + 2]] {
						case [LocalGet(local), I32Const(typeId), Call(callee)] if (callee == checkNullableFunc):
							if (checkedCasts.get(local) == typeId) {
								body[index] = Nop;
								body[index + 1] = Nop;
								body[index + 2] = Nop;
								changed = true;
							} else {
								checkedCasts.set(local, typeId);
							}
							index += 3;
							continue;
						default:
					}
				}
				// Pattern 2: [LocalGet(local), RefIsNull, If(null), ... (straight-line, no branches/nesting), Unreachable, End]
				if (index + 4 < len) {
					switch [ins, body[index + 1], body[index + 2]] {
						case [LocalGet(local), RefIsNull, If(null)]:
							var end = index + 3, valid = true;
							while (end < len && end - index <= 32) {
								switch body[end] {
									case End: break;
									case Else | Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _) | Catch(_)
										| Br(_) | BrIf(_) | BrTable(_, _):
										valid = false;
										break;
									default:
								}
								end++;
							}
							if (valid && end < len && end > index + 3 && body[end] == End
								&& body[end - 1] == Unreachable) {
								if (nonNull.exists(local)) {
									for (k in index...(end + 1))
										body[k] = Nop;
									changed = true;
								} else {
									nonNull.set(local, true);
								}
								index = end + 1;
								continue;
							}
						default:
					}
				}
				// Pattern 2b: [LocalGet(local), RefIsNull] folds to I32Const(0) when `local` is proven non-null;
				// followed by BrIf(depth), it merges the null-taken branch and proves `local` non-null on fallthrough.
				if (index + 1 < len) {
					switch [ins, body[index + 1]] {
						case [LocalGet(local), RefIsNull]:
							if (nonNull.exists(local)) {
								if (index + 2 < len && body[index + 2].match(BrIf(_))) {
									body[index] = Nop;
									body[index + 1] = Nop;
									body[index + 2] = Nop;
									changed = true;
									index += 3;
									continue;
								}
								body[index] = Nop;
								body[index + 1] = I32Const(0);
								changed = true;
								index += 2;
								continue;
							}
							if (index + 2 < len)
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
				}
				// Pattern 2c: [LocalGet(l), StructGet(t, f), RefIsNull, BrIf(depth)] proves field non-null on fallthrough.
				if (index + 3 < len) {
					switch [ins, body[index + 1], body[index + 2], body[index + 3]] {
						case [LocalGet(l), StructGet(t, f), RefIsNull, BrIf(depth)]:
							nonNull.set(l, true);
							mergeBranch(depth);
							nonNullFields.set('$l:$t:$f', true);
							index += 4;
							continue;
						default:
					}
				}
				// Pattern 2d: [LocalGet(l), StructGet(t, f), LocalTee(dst), RefIsNull, BrIf(depth)] proves dst & field non-null and caches field in dst.
				if (index + 4 < len) {
					switch [ins, body[index + 1], body[index + 2], body[index + 3], body[index + 4]] {
						case [LocalGet(l), StructGet(t, f), LocalTee(dst), RefIsNull, BrIf(depth)]:
							nonNull.set(l, true);
							checkedCasts.remove(dst);
							nonNull.remove(dst);
							killLocalFields(dst);
							mergeBranch(depth);
							nonNull.set(dst, true);
							var key = '$l:$t:$f';
							nonNullFields.set(key, true);
							if (l != dst)
								fieldLocals.set(key, dst);
							index += 5;
							continue;
						default:
					}
				}
				// Pattern 2e: [LocalGet(l), StructGet(t, f), LocalSet(dst) | LocalTee(dst)] reuses cached local and propagates non-null fact.
				if (index + 2 < len) {
					switch [ins, body[index + 1], body[index + 2]] {
						case [LocalGet(l), StructGet(t, f), LocalSet(dst) | LocalTee(dst)]:
							var isTee = body[index + 2].match(LocalTee(_));
							var key = '$l:$t:$f';
							var cached = fieldLocals.get(key);
							var wasNonNull = nonNullFields.exists(key) || (cached != null && nonNull.exists(cached));
							nonNull.set(l, true);
							if (cached != null) {
								if (cached == dst) {
									body[index] = Nop;
									body[index + 1] = Nop;
									body[index + 2] = isTee ? LocalGet(dst) : Nop;
									changed = true;
								} else {
									body[index] = Nop;
									body[index + 1] = LocalGet(cached);
									changed = true;
								}
							}
							if (cached != dst) {
								checkedCasts.remove(dst);
								killLocalFields(dst);
								if (wasNonNull)
									nonNull.set(dst, true);
								else
									nonNull.remove(dst);
							} else if (wasNonNull) {
								nonNull.set(dst, true);
							}
							if (l != dst)
								fieldLocals.set(key, dst);
							// If `LocalTee(dst)` feeds a redundant `RefIsNull; If(null) { ...; Unreachable } End` trap,
							// drop the trap and downgrade `LocalTee` to `LocalSet` (or drop it if `cached == dst`).
							if (isTee && wasNonNull && index + 5 < len && body[index + 3] == RefIsNull
								&& body[index + 4].match(If(null))) {
								var end = index + 5, valid = true;
								while (end < len && end - (index + 2) <= 32) {
									switch body[end] {
										case End: break;
										case Else | Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _) | Catch(_)
											| Br(_) | BrIf(_) | BrTable(_, _):
											valid = false;
											break;
										default:
									}
									end++;
								}
								if (valid && end < len && end > index + 5 && body[end] == End
									&& body[end - 1] == Unreachable) {
									body[index + 2] = cached == dst ? Nop : LocalSet(dst);
									for (k in (index + 3)...(end + 1))
										body[k] = Nop;
									changed = true;
									index = end + 1;
									continue;
								}
							}
							// If we rewrote `LocalTee(dst)` into `LocalGet(dst)`, let the next iteration inspect it for Pattern 2 / 2b.
							index += (isTee && cached == dst) ? 2 : 3;
							continue;
						default:
					}
				}
				// Pattern 3 & 4: RefCast(!nullable) / StructGet / ArrayLen on a local traps on null, proving it non-null afterwards.
				if (index + 1 < len) {
					switch [ins, body[index + 1]] {
						case [LocalGet(local), RefCast(target)] if (!target.nullable):
							nonNull.set(local, true);
						case [
							LocalGet(local),
							StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayLen
						]:
							nonNull.set(local, true);
						default:
					}
				}
			}
			switch ins {
				case Block(_):
					scopes.push({
						kind: 0,
						entryReachable: reachable,
						entryChecks: copyChecks(checkedCasts),
						entryNonNull: copyFlags(nonNull),
						entryNonNullFields: copyStrFlags(nonNullFields),
						entryFieldLocals: copyStrInts(fieldLocals),
						catchChecks: null,
						catchNonNull: null,
						hasExit: false,
						exitChecks: null,
						exitNonNull: null,
						exitNonNullFields: null,
						exitFieldLocals: null
					});
				case Loop(_):
					if (reachable) {
						killWrittenInBody(index, false, checkedCasts, nonNull);
						clearFields();
					}
					scopes.push({
						kind: 1,
						entryReachable: reachable,
						entryChecks: copyChecks(checkedCasts),
						entryNonNull: copyFlags(nonNull),
						entryNonNullFields: copyStrFlags(nonNullFields),
						entryFieldLocals: copyStrInts(fieldLocals),
						catchChecks: null,
						catchNonNull: null,
						hasExit: false,
						exitChecks: null,
						exitNonNull: null,
						exitNonNullFields: null,
						exitFieldLocals: null
					});
				case If(_):
					scopes.push({
						kind: 2,
						entryReachable: reachable,
						entryChecks: copyChecks(checkedCasts),
						entryNonNull: copyFlags(nonNull),
						entryNonNullFields: copyStrFlags(nonNullFields),
						entryFieldLocals: copyStrInts(fieldLocals),
						catchChecks: null,
						catchNonNull: null,
						hasExit: false,
						exitChecks: null,
						exitNonNull: null,
						exitNonNullFields: null,
						exitFieldLocals: null
					});
				case Else:
					if (scopes.length > 0) {
						var top = scopes[scopes.length - 1];
						if (reachable)
							mergeIntoExit(top, checkedCasts, nonNull, nonNullFields, fieldLocals);
						top.kind = 3;
						reachable = top.entryReachable;
						checkedCasts = copyChecks(top.entryChecks);
						nonNull = copyFlags(top.entryNonNull);
						nonNullFields = copyStrFlags(top.entryNonNullFields);
						fieldLocals = copyStrInts(top.entryFieldLocals);
					}
				case Try(_):
					var catchChecks = copyChecks(checkedCasts),
						catchNonNull = copyFlags(nonNull);
					if (reachable)
						killWrittenInBody(index, true, catchChecks, catchNonNull);
					scopes.push({
						kind: 4,
						entryReachable: reachable,
						entryChecks: copyChecks(checkedCasts),
						entryNonNull: copyFlags(nonNull),
						entryNonNullFields: new Map<String, Bool>(),
						entryFieldLocals: new Map<String, Int>(),
						catchChecks: catchChecks,
						catchNonNull: catchNonNull,
						hasExit: false,
						exitChecks: null,
						exitNonNull: null,
						exitNonNullFields: null,
						exitFieldLocals: null
					});
				case Catch(_):
					if (scopes.length > 0) {
						var top = scopes[scopes.length - 1];
						if (reachable)
							mergeIntoExit(top, checkedCasts, nonNull, nonNullFields, fieldLocals);
						top.kind = 5;
						reachable = top.entryReachable;
						checkedCasts = top.catchChecks != null ? copyChecks(top.catchChecks) : new Map<Int, Int>();
						nonNull = top.catchNonNull != null ? copyFlags(top.catchNonNull) : new Map<Int, Bool>();
						clearFields();
					}
				case TryTable(_, catches):
					if (reachable) {
						var safeChecks = copyChecks(checkedCasts),
							safeNonNull = copyFlags(nonNull);
						killWrittenInBody(index, false, safeChecks, safeNonNull);
						for (clause in catches) {
							var label = switch clause {
								case Tag(_, target) | CatchAll(target): target;
							};
							if (label >= 0 && label < scopes.length) {
								var target = scopes[scopes.length - 1 - label];
								if (target.kind != 1)
									mergeIntoExit(target, safeChecks, safeNonNull, new Map<String, Bool>(),
										new Map<String, Int>());
							}
						}
					}
					scopes.push({
						kind: 6,
						entryReachable: reachable,
						entryChecks: copyChecks(checkedCasts),
						entryNonNull: copyFlags(nonNull),
						entryNonNullFields: new Map<String, Bool>(),
						entryFieldLocals: new Map<String, Int>(),
						catchChecks: null,
						catchNonNull: null,
						hasExit: false,
						exitChecks: null,
						exitNonNull: null,
						exitNonNullFields: null,
						exitFieldLocals: null
					});
				case End:
					if (scopes.length > 0) {
						var top = scopes.pop();
						if (top != null && top.kind != 1) {
							if (reachable)
								mergeIntoExit(top, checkedCasts, nonNull, nonNullFields, fieldLocals);
							if (top.kind == 2 && top.entryReachable)
								mergeIntoExit(top, top.entryChecks, top.entryNonNull, top.entryNonNullFields,
									top.entryFieldLocals);
							if (top.hasExit) {
								reachable = true;
								checkedCasts = top.exitChecks != null ? top.exitChecks : new Map<Int, Int>();
								nonNull = top.exitNonNull != null ? top.exitNonNull : new Map<Int, Bool>();
								nonNullFields = top.exitNonNullFields != null ? top.exitNonNullFields
									: new Map<String, Bool>();
								fieldLocals = top.exitFieldLocals != null ? top.exitFieldLocals
									: new Map<String, Int>();
							} else {
								makeUnreachable();
							}
						}
					}
				case Br(depth):
					mergeBranch(depth);
					makeUnreachable();
				case BrIf(depth):
					mergeBranch(depth);
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						mergeBranch(depth);
					mergeBranch(defaultDepth);
					makeUnreachable();
				case Unreachable | Return | Throw(_):
					makeUnreachable();
				case StructSet(_, field) if (reachable):
					killStructField(field);
				case Call(_) | CallIndirect(_) if (reachable):
					clearFields();
				case LocalSet(local) | LocalTee(local) if (reachable):
					checkedCasts.remove(local);
					killLocalFields(local);
					if (index > 0 && isAlwaysNonNull(body[index - 1]))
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
										if (!nonNull.exists(local))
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
		return changed;
	}

	static function writes(instruction:WasmInstruction, local:Int):Bool
		return switch instruction {
			case LocalSet(written) | LocalTee(written): written == local;
			default: false;
		};

	static function castHolds(known:WasmValueType, target:WasmRefType, module:WasmModule):Bool
		return switch known {
			case Ref(type): isReferenceSubtype(type, target, module);
			default: false;
		};

	static function isReferenceSubtype(known:WasmRefType, target:WasmRefType, module:WasmModule):Bool
		return (!known.nullable || target.nullable) && switch [known.heap, target.heap] {
			case [Type(type), Type(expected)]: module.isTypeSubtype(type, expected);
			case [heap, expected]: WasmValidator.isHeapSubtype(heap, expected, module);
		};

	/** Each instruction body's bytes, encoded on every worker thread, or null where one thread writes them in turn. */
	static function encodeBodies(functions:Array<WasmFunction>,
			importCount:Int):Null<Array<Null<std.bytes.Bytes>>> {
		var count = functions.length,
			threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1)
			return null;
		var sentinel = importCount + count;
		var encoded:Array<Null<std.bytes.Bytes>> = [for (_ in 0...count) null];
		compiler.core.Parallel.forEachWith(count, threads, () -> new BytesBuffer(), (index, scratch) -> {
			var fn = functions[index];
			if (fn.encodedBody == null)
				encoded[index] = WasmEncoder.encodeFunctionBody(fn, scratch, null, importCount + index, sentinel);
		}, 16);
		return encoded;
	}

	/**
	 * Folds defined functions that share the exact same Wasm signature and encoded body into one canonical
	 * function, iterating to a fixed point so callers whose callees merged can also fold. Preserves all
	 * pre-encoded functions (`encodedBody != null`) at their original indices, and preserves `tableElements`
	 * slot numbering (only updating target function indices) so closure identity and patch tables stay intact.
	 *
	 * The bodies are written one after another in `scratch`, a contiguous sink whose content is dropped, and compared there.
	 */
	public static function foldIdenticalFunctions(module:WasmModule, scratch:BytesBuffer):Int {
		var importCount = module.imports.length;
		if (module.functions.length < 2)
			return 0;
		var totalRemoved = 0;
		var round = 0;
		while (round < 8) {
			round++;
			var count = module.functions.length;
			var lastOpaque = -1;
			for (i in 0...count)
				if (module.functions[i].encodedBody != null)
					lastOpaque = i;
			// Where each body lies in `scratch`: a canonical one's stays there.
			var starts = [for (_ in 0...count) 0], ends = [for (_ in 0...count) 0];
			scratch.reset();
			var typeIndices:Array<Int> = [for (i in 0...count) module.signatureIndex(module.functions[i])];
			var buckets:Map<Int, Array<Int>> = [];
			var canonical:Array<Int> = [for (i in 0...count) i];
			var folded = 0;
			var sentinel = importCount + count;
			var encoded = encodeBodies(module.functions, importCount);
			for (i in 0...count) {
				var fn = module.functions[i];
				if (fn.encodedBody != null)
					continue;
				var start = scratch.length, ready = encoded == null ? null : encoded[i];
				if (ready == null)
					WasmEncoder.writeFunctionBody(scratch, fn, null, false, importCount + i, sentinel);
				else
					scratch.add(ready);
				var end = scratch.length;
				starts[i] = start;
				ends[i] = end;
				var hash = bodyHash(typeIndices[i], scratch.rawBytes(), start, end);
				var bucket = buckets.get(hash);
				var match = -1;
				if (bucket != null) {
					for (candidate in bucket) {
						if (typeIndices[candidate] == typeIndices[i]
							&& sameRange(scratch.rawBytes(), starts[candidate], ends[candidate], start, end)) {
							match = candidate;
							break;
						}
					}
				}
				if (match >= 0) {
					scratch.truncate(start);
					if (i > lastOpaque) {
						canonical[i] = match;
						folded++;
					} else {
						// Keep index stable for pre-encoded functions at `<= lastOpaque`, replacing the
						// duplicate body with a tiny forwarding stub while redirecting all known callers.
						var stubBody:Array<WasmInstruction> = [
							for (p in 0...fn.type.parameters.length) LocalGet(p)
						];
						stubBody.push(Call(importCount + match));
						var stubFn = new WasmFunction(fn.name, fn.type, [], stubBody);
						if (encodedLength(scratch, stubFn) < end - start) {
							canonical[i] = match;
							module.functions[i] = stubFn;
							folded++;
						}
					}
				} else {
					if (bucket == null)
						buckets.set(hash, [i]);
					else
						bucket.push(i);
				}
			}
			if (folded == 0)
				break;
			var newFunctions:Array<WasmFunction> = [];
			var oldToNew:Array<Int> = [for (i in 0...importCount) i];
			var definedToNew:Array<Int> = [for (_ in 0...count) -1];
			var removedThisRound = 0;
			for (i in 0...count)
				if (canonical[i] == i || i <= lastOpaque) {
					definedToNew[i] = importCount + newFunctions.length;
					newFunctions.push(module.functions[i]);
				} else {
					removedThisRound++;
				}
			totalRemoved += removedThisRound;
			for (i in 0...count)
				oldToNew.push(definedToNew[canonical[i]]);
			for (index in 0...newFunctions.length) {
				var fn = newFunctions[index];
				if (fn.encodedBody != null)
					continue;
				var body = fn.body;
				var bodyChanged = false;
				for (k in 0...body.length)
					switch body[k] {
						case Call(target) if (oldToNew[target] != target):
							bodyChanged = true;
							break;
						default:
					}
				if (bodyChanged) {
					var rewritten = [for (ins in body) switch ins {
						case Call(target): Call(oldToNew[target]);
						default: ins;
					}];
					newFunctions[index] = new WasmFunction(fn.name, fn.type, fn.locals, rewritten);
				}
			}
			module.functions.splice(0, module.functions.length);
			for (fn in newFunctions)
				module.functions.push(fn);
			for (i in 0...module.exports.length) {
				var exp = module.exports[i];
				if (exp.functionIndex >= 0 && oldToNew[exp.functionIndex] != exp.functionIndex)
					module.exports[i] = {name: exp.name, functionIndex: oldToNew[exp.functionIndex]};
			}
			if (module.start != null)
				module.start = oldToNew[module.start];
			for (i in 0...module.tableElements.length) {
				var target = module.tableElements[i];
				if (oldToNew[target] != target)
					module.tableElements[i] = oldToNew[target];
			}
		}
		totalRemoved += foldParameterizedFunctions(module, scratch);
		return totalRemoved;
	}

	static inline final MAX_PARAM_ICF_CONSTS = 4;

	/**
	 * Outlines defined functions that share the exact same Wasm signature, locals, and instruction skeleton
	 * except for up to `MAX_PARAM_ICF_CONSTS` distinct `i32.const` columns into one shared helper with
	 * appended `i32` parameters. Each original function stays at its existing index as a tiny forwarding stub,
	 * preserving function indices, table slots, exports, and patch metadata. `scratch` is as in `foldIdenticalFunctions`.
	 */
	public static function foldParameterizedFunctions(module:WasmModule, scratch:BytesBuffer):Int {
		var importCount = module.imports.length;
		var count = module.functions.length;
		if (count < 2)
			return 0;
		var typeIndices:Array<Int> = [for (i in 0...count) module.signatureIndex(module.functions[i])];
		// The skeleton of a function is its body with every constant written as 0; each lies in `scratch` from `starts` to `ends`.
		var starts = [for (_ in 0...count) 0], ends = [for (_ in 0...count) 0];
		scratch.reset();
		var constPositions:Array<Null<Array<Int>>> = [for (_ in 0...count) null];
		var constValues:Array<Null<Array<Int>>> = [for (_ in 0...count) null];
		var buckets:Map<Int, Array<Int>> = [];
		for (i in 0...count) {
			var fn = module.functions[i];
			if (fn.encodedBody != null || fn.body.length < 16)
				continue;
			var body = fn.body, constant = false;
			for (instruction in body)
				if (instruction.match(I32Const(_))) {
					constant = true;
					break;
				}
			if (!constant)
				continue;
			starts[i] = scratch.length;
			WasmEncoder.writeFunctionBody(scratch, fn, null, true);
			ends[i] = scratch.length;
			var hash = bodyHash(typeIndices[i], scratch.rawBytes(), starts[i], ends[i]);
			var bucket = buckets.get(hash);
			if (bucket == null)
				buckets.set(hash, [i]);
			else
				bucket.push(i);
		}
		var outlined = 0;
		var helperSerial = 0;
		for (bucket in buckets) {
			if (bucket.length < 2)
				continue;
			for (idx in bucket) {
				var body = module.functions[idx].body, positions:Array<Int> = [], values:Array<Int> = [];
				for (p in 0...body.length)
					switch body[p] {
						case I32Const(v):
							positions.push(p);
							values.push(v);
						default:
					}
				constPositions[idx] = positions;
				constValues[idx] = values;
			}
			// Split hash collisions into exact skeleton equivalence classes.
			var classes:Array<Array<Int>> = [];
			for (idx in bucket) {
				var pos = constPositions[idx];
				var fn = module.functions[idx];
				if (pos == null)
					continue;
				var placed = false;
				for (cls in classes) {
					var rep = cls[0];
					var repPos = constPositions[rep];
					if (typeIndices[rep] == typeIndices[idx]
						&& module.functions[rep].body.length == fn.body.length
						&& repPos != null && repPos.length == pos.length
						&& sameRange(scratch.rawBytes(), starts[rep], ends[rep], starts[idx], ends[idx])) {
						var samePos = true;
						for (k in 0...pos.length)
							if (repPos[k] != pos[k]) {
								samePos = false;
								break;
							}
						if (samePos) {
							cls.push(idx);
							placed = true;
							break;
						}
					}
				}
				if (!placed)
					classes.push([idx]);
			}
			for (cls in classes) {
				if (cls.length < 2)
					continue;
				var used:Array<Bool> = [for (_ in 0...cls.length) false];
				for (seedIndex in 0...cls.length) {
					if (used[seedIndex])
						continue;
					var group:Array<Int> = [cls[seedIndex]];
					used[seedIndex] = true;
					var columns = computeVaryingColumns(group, constValues);
					for (candIndex in (seedIndex + 1)...cls.length) {
						if (used[candIndex])
							continue;
						group.push(cls[candIndex]);
						var nextColumns = computeVaryingColumns(group, constValues);
						if (nextColumns.length <= MAX_PARAM_ICF_CONSTS) {
							columns = nextColumns;
							used[candIndex] = true;
						} else {
							group.pop();
						}
					}
					if (group.length < 2 || columns.length == 0 || columns.length > MAX_PARAM_ICF_CONSTS)
						continue;
					var repIdx = group[0];
					var repFn = module.functions[repIdx];
					var repPos = constPositions[repIdx];
					if (repPos == null)
						continue;
					var baseParamCount = repFn.type.parameters.length;
					var paramCount = columns.length;
					var posToCol:Map<Int, Int> = [];
					for (col in 0...paramCount)
						for (constSlot in columns[col])
							posToCol.set(repPos[constSlot], col);
					var sharedParams = repFn.type.parameters.copy();
					for (_ in 0...paramCount)
						sharedParams.push(I32);
					var sharedType:WasmFunctionType = {parameters: sharedParams, results: repFn.type.results};
					var sharedBody:Array<WasmInstruction> = [for (p in 0...repFn.body.length) {
						var col = posToCol.get(p);
						if (col != null)
							LocalGet(baseParamCount + col);
						else
							switch repFn.body[p] {
								case LocalGet(l): LocalGet(l >= baseParamCount ? l + paramCount : l);
								case LocalSet(l): LocalSet(l >= baseParamCount ? l + paramCount : l);
								case LocalTee(l): LocalTee(l >= baseParamCount ? l + paramCount : l);
								default: repFn.body[p];
							}
					}];
					var sharedIndex = importCount + module.functions.length;
					var sharedFn = new WasmFunction("$icf:" + helperSerial, sharedType, repFn.locals.copy(),
						sharedBody);
					var oldBytes = 0;
					var stubs:Array<WasmFunction> = [];
					var stubBytes = 0;
					for (memberIdx in group) {
						var memberFn = module.functions[memberIdx];
						var memberVals = constValues[memberIdx];
						if (memberVals == null)
							continue;
						oldBytes += encodedLength(scratch, memberFn);
						var stubBody:Array<WasmInstruction> = [for (p in 0...baseParamCount) LocalGet(p)];
						for (col in 0...paramCount)
							stubBody.push(I32Const(memberVals[columns[col][0]]));
						stubBody.push(Call(sharedIndex));
						var stubFn = new WasmFunction(memberFn.name, memberFn.type, [], stubBody);
						stubBytes += encodedLength(scratch, stubFn);
						stubs.push(stubFn);
					}
					var newBytes = encodedLength(scratch, sharedFn) + stubBytes + 16;
					if (newBytes >= oldBytes)
						continue;
					helperSerial++;
					module.functions.push(sharedFn);
					for (k in 0...group.length)
						module.functions[group[k]] = stubs[k];
					outlined += group.length - 1;
				}
			}
		}
		return outlined;
	}

	/**
	 * Groups `i32.const` slots whose values vary across `group` into deduplicated parameter columns
	 * (two slots that carry the same constant value in every group member share one parameter).
	 */
	static function computeVaryingColumns(group:Array<Int>,
			constValues:Array<Null<Array<Int>>>):Array<Array<Int>> {
		var firstVals = constValues[group[0]];
		if (firstVals == null)
			return [];
		var columns:Array<Array<Int>> = [];
		for (slot in 0...firstVals.length) {
			var v0 = firstVals[slot];
			var varies = false;
			for (m in 1...group.length) {
				var mv = constValues[group[m]];
				if (mv != null && mv[slot] != v0) {
					varies = true;
					break;
				}
			}
			if (!varies)
				continue;
			var matched = false;
			for (col in columns) {
				var repSlot = col[0];
				var same = true;
				for (m in 0...group.length) {
					var mv = constValues[group[m]];
					if (mv == null || mv[slot] != mv[repSlot]) {
						same = false;
						break;
					}
				}
				if (same) {
					col.push(slot);
					matched = true;
					break;
				}
			}
			if (!matched)
				columns.push([slot]);
		}
		return columns;
	}

	static function bodyHash(typeIndex:Int, bytes:std.bytes.Bytes, start:Int, end:Int):Int {
		var hash = (typeIndex * 16777619) ^ (end - start);
		for (i in start...end)
			hash = (hash ^ bytes.get(i)) * 16777619;
		return hash;
	}

	/** Whether the bytes from `leftStart` to `leftEnd` are those from `start` to `end`. */
	static function sameRange(bytes:std.bytes.Bytes, leftStart:Int, leftEnd:Int, start:Int, end:Int):Bool {
		if (leftEnd - leftStart != end - start)
			return false;
		for (i in 0...end - start)
			if (bytes.get(leftStart + i) != bytes.get(start + i))
				return false;
		return true;
	}

	/** How many bytes the body of `fn` takes, written after what `scratch` holds, which it leaves as it was. */
	static function encodedLength(scratch:BytesBuffer, fn:WasmFunction):Int {
		var start = scratch.length;
		WasmEncoder.writeFunctionBody(scratch, fn);
		var length = scratch.length - start;
		scratch.truncate(start);
		return length;
	}

	/** Whether `coalesceDataSegments(module)` would shift the index of any passive data segment (requiring decoded bodies to remap). */
	public static function wouldMovePassiveData(module:WasmModule):Bool {
		var data = module.data;
		if (data.length <= 1)
			return false;
		var mergedCount = 0, index = 0;
		while (index < data.length) {
			var first = data[index];
			if (first.passive == true) {
				if (mergedCount != index)
					return true;
				mergedCount++;
				index++;
				continue;
			}
			var end = first.offset + first.bytes.length, last = index;
			while (last + 1 < data.length) {
				var next = data[last + 1];
				if (next.passive == true)
					break;
				var gap = next.offset - end;
				if (gap < 0 || gap > 8)
					break;
				end = next.offset + next.bytes.length;
				last++;
			}
			mergedCount++;
			index = last + 1;
		}
		return false;
	}

	/**
	 * Merges adjacent active data segments (including <= 8-byte alignment gaps) even when the module also carries
	 * passive data segments, remapping passive segment indices in `memory.init`, `data.drop`, and `array.new_data`.
	 */
	public static function coalesceDataSegments(module:WasmModule):Int {
		var data = module.data;
		if (data.length <= 1)
			return 0;
		var merged:Array<compiler.backend.wasm.WasmModule.WasmDataSegment> = [],
			oldToNew:Array<Int> = [for (_ in 0...data.length) -1],
			index = 0,
			passiveMoved = false;
		while (index < data.length) {
			var first = data[index];
			if (first.passive == true) {
				var target = merged.length;
				oldToNew[index] = target;
				if (target != index)
					passiveMoved = true;
				merged.push(first);
				index++;
				continue;
			}
			var end = first.offset + first.bytes.length,
				last = index;
			while (last + 1 < data.length) {
				var next = data[last + 1];
				if (next.passive == true)
					break;
				var gap = next.offset - end;
				if (gap < 0 || gap > 8)
					break;
				end = next.offset + next.bytes.length;
				last++;
			}
			var target = merged.length;
			if (last == index) {
				oldToNew[index] = target;
				merged.push(first);
			} else {
				var combined = std.bytes.Bytes.alloc(end - first.offset);
				for (i in index...(last + 1)) {
					oldToNew[i] = target;
					var seg = data[i];
					combined.blit(seg.offset - first.offset, seg.bytes, 0, seg.bytes.length);
				}
				merged.push({offset: first.offset, bytes: combined, censusCategory: first.censusCategory});
			}
			index = last + 1;
		}
		var removed = data.length - merged.length;
		if (removed == 0)
			return 0;
		if (passiveMoved) {
			for (i in 0...module.functions.length) {
				var fn = module.functions[i];
				if (fn.encodedBody != null)
					continue;
				var body = fn.body,
					changed = false;
				for (k in 0...body.length)
					switch body[k] {
						case MemoryInit(d) | DataDrop(d) | ArrayNewData(_, d) if (oldToNew[d] != d):
							changed = true;
							break;
						default:
					}
				if (changed) {
					var rewritten = [for (ins in body) switch ins {
						case MemoryInit(d): MemoryInit(oldToNew[d]);
						case DataDrop(d): DataDrop(oldToNew[d]);
						case ArrayNewData(t, d): ArrayNewData(t, oldToNew[d]);
						default: ins;
					}];
					module.functions[i] = new WasmFunction(fn.name, fn.type, fn.locals, rewritten);
				}
			}
		}
		data.splice(0, data.length);
		for (seg in merged)
			data.push(seg);
		return removed;
	}

	/**
	 * One round of `compactLocals`' rewrites, from the body of `scratch` to its `next`; false when none applies. `count` is how many
	 * locals there are, the parameters included.
	 */
	static function forward(scratch:WasmBodyScratch, count:Int, functionType:(Int) -> WasmFunctionType,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Bool {
		var body = scratch.body,
			arena = scratch.arena,
			readCounts = arena.alloc<Int>(count),
			lastReads = arena.alloc<Int>(count),
			writes = arena.alloc<Int>(count);
		readCounts.fill(0);
		writes.fill(0);
		for (index in 0...body.length)
			switch body[index] {
				case LocalGet(local):
					readCounts.set(local, readCounts.get(local) + 1);
					lastReads.set(local, index);
				case LocalSet(local), LocalTee(local):
					writes.set(local, writes.get(local) + 1);
				default:
			}
		// What becomes of the instruction at each position: one of the constants below, or, from `MOVED` on, the read replaced by the
		// computation that starts at the rest, which ends before the write in `movedEnds`.
		var edits = arena.alloc<Int>(body.length), movedEnds = arena.alloc<Int>(body.length), changed = false;
		edits.fill(KEPT);
		// Where the values this round leaves on the stack are read, innermost last. One left there from inside such a range must be
		// read before the range ends, or the two would be read in the wrong order. A computation can move out of a range or into
		// one, as it takes nothing from the stack and leaves one value where a read did.
		var heldUntil = scratch.frames;
		heldUntil.truncate(0);
		for (index in 0...body.length) {
			while (heldUntil.length > 0 && heldUntil[heldUntil.length - 1] <= index)
				heldUntil.pop();
			if (edits.get(index) != KEPT)
				continue;
			switch body[index] {
				case LocalSet(local):
					var readCount = readCounts.get(local);
					if (readCount == 0) {
						edits.set(index, DROPPED);
						changed = true;
					} else if (readCount == 1 && writes.get(local) == 1) {
						var read = lastReads.get(local);
						if (read < index || read - index > FORWARD_WINDOW)
							continue;
						if ((heldUntil.length == 0 || read < heldUntil[heldUntil.length - 1])
							&& staysOnStack(body, index, read, functionType, structFields, callIndirectType)) {
							edits.set(index, REMOVED);
							edits.set(read, REMOVED);
							heldUntil.push(read);
							changed = true;
						} else {
							var start = computationStart(body, index, edits, functionType, structFields,
								callIndirectType);
							if (start >= 0
								&& sinksToRead(body, start, index, read, functionType, structFields,
								callIndirectType)) {
								for (position in start...index + 1)
									edits.set(position, REMOVED);
								edits.set(read, MOVED + start);
								movedEnds.set(read, index);
								changed = true;
							}
						}
					} else if (index + 1 < body.length && reads(body[index + 1], local)
						&& edits.get(index + 1) == KEPT) {
						edits.set(index, TEED);
						edits.set(index + 1, REMOVED);
						changed = true;
					}
				case LocalTee(local) if (readCounts.get(local) == 0):
					edits.set(index, REMOVED);
					changed = true;
				default:
			}
		}
		var next = scratch.clearNext();
		for (index in 0...body.length) {
			var edit = edits.get(index);
			if (edit >= MOVED) {
				for (position in edit - MOVED...movedEnds.get(index))
					next.push(body[position]);
				continue;
			}
			if (edit == REMOVED)
				continue;
			var instruction = switch body[index] {
				case LocalSet(local) if (edit == TEED): scratch.localTee(local);
				case original: edit == DROPPED ? Drop : original;
			};
			if (instruction.match(Drop) && next.length > 0 && pureProducer(next[next.length - 1])) {
				next.pop();
				changed = true;
				continue;
			}
			next.push(instruction);
		}
		return changed;
	}

	static inline final KEPT = 0;
	static inline final REMOVED = 1;
	static inline final DROPPED = 2;
	static inline final TEED = 3;
	static inline final MOVED = 4;

	/**
	 * Whether the value written at `write` can stay on the stack until its read at `read`: everything between leaves the stack as it
	 * found it without reaching below it.
	 */
	static function staysOnStack(body:Array<WasmInstruction>, write:Int, read:Int,
			functionType:(Int) -> WasmFunctionType, structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Bool {
		var height = 0;
		for (index in write + 1...read) {
			var effect = stackEffect(body[index], functionType, structFields, callIndirectType);
			if (effect < 0)
				return false;
			height -= effect >> 8;
			if (height < 0)
				return false;
			height += effect & 0xff;
		}
		return height == 0;
	}

	/**
	 * Where the computation of the value a write at `write` stores starts, when it can move: it has no side effect and this round
	 * has not changed it (`edits`). -1 otherwise.
	 */
	static function computationStart(body:Array<WasmInstruction>, write:Int, edits:ArenaSlice<Int>,
			functionType:(Int) -> WasmFunctionType, structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Int {
		var needed = 1, start = write;
		while (needed > 0) {
			start--;
			if (start < 0 || write - start > SINK_LIMIT || edits.get(start) != KEPT)
				return -1;
			var instruction = body[start];
			if (dependsOn(instruction) < 0)
				return -1;
			var effect = stackEffect(instruction, functionType, structFields, callIndirectType),
				pushes = effect & 0xff;
			if (pushes > needed)
				return -1;
			needed += (effect >> 8) - pushes;
		}
		return start;
	}

	/**
	 * Whether the computation from `start` to its write at `write` can move down to the read at `read`: the way there is a straight
	 * line, and nothing on it writes what the computation reads.
	 */
	static function sinksToRead(body:Array<WasmInstruction>, start:Int, write:Int, read:Int,
			functionType:(Int) -> WasmFunctionType, structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Bool {
		var depends = 0;
		for (input in start...write)
			depends |= dependsOn(body[input]);
		for (index in write + 1...read) {
			var instruction = body[index];
			if (stackEffect(instruction, functionType, structFields, callIndirectType) < 0)
				return false;
			switch instruction {
				case LocalSet(written) | LocalTee(written):
					for (input in start...write)
						if (reads(body[input], written))
							return false;
				case StructSet(_, field):
					// A field keeps its index in a subtype, so a write of another index is of another field.
					if (depends & STRUCTS != 0)
						for (input in start...write)
							switch body[input] {
								case StructGet(_, read) | StructGetSigned(_, read) | StructGetUnsigned(_,
									read) if (read == field):
									return false;
								default:
							}
				default:
					if (depends & changes(instruction) != 0)
						return false;
			}
		}
		return true;
	}

	// What an instruction reads besides locals and its operands, and what one changes.
	static inline final STRUCTS = 1;
	static inline final ARRAYS = 2;
	static inline final GLOBALS = 4;
	static inline final MEMORY = 8;

	/** It can trap, which must not come after what a call does: the host sees that. */
	static inline final TRAPS = 16;

	/** What the instruction depends on besides locals and its operands, or -1 when it has a side effect or cannot move. */
	static function dependsOn(instruction:WasmInstruction):Int
		return switch instruction {
			case LocalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | I32Add | I32Sub
				| I32Mul | I32And | I32Xor | I32Or | I32Shl | I32ShrS | I32ShrU | I32Eqz | I32Eq | I32LtS | I32LeS
				| I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU
				| I64Eqz | I64Eq | I64LtS | I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add
				| F64Sub | F64Mul | F64Div | F64Ceil | F64Floor | F64Trunc | F64Nearest | F64Sqrt | F64Abs
				| F32Abs | F32Ceil | F32Floor | F32Trunc | F32Nearest | F32Sqrt | Select | SelectTyped(_)
				| F64Min | F64Max | F32Eq | F32Lt
				| F32Le | F64Eq | F64Lt | F64Le | F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U
				| I64ExtendI32S | I64ExtendI32U | F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefEq | RefTest(_):
				0;
			case GlobalGet(_): GLOBALS;
			case StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _): STRUCTS | TRAPS;
			case ArrayGet(_) | ArrayGetSigned(_) | ArrayGetUnsigned(_): ARRAYS | TRAPS;
			case ArrayLen | RefCast(_): TRAPS;
			case I32Load(_) | I32Load8S(_) | I32Load8U(_) | I32Load16S(_) | I32Load16U(_) | I64Load(_) | F32Load(_)
				| F64Load(_):
				MEMORY | TRAPS;
			default: -1;
		};

	/** What a straight-line instruction changes that another may depend on; a `struct.set` is compared by its field. */
	static function changes(instruction:WasmInstruction):Int
		return switch instruction {
			case Call(_) | CallIndirect(_): STRUCTS | ARRAYS | GLOBALS | MEMORY | TRAPS;
			case ArraySet(_) | ArrayFill(_) | ArrayCopy(_, _): ARRAYS;
			case GlobalSet(_): GLOBALS;
			case I32Store(_) | I32Store8(_) | I32Store16(_) | I64Store(_) | I32ScalarStore(_) | I64ScalarStore(_)
				| F32Store(_) | F64Store(_)
				| MemoryCopy
				| MemoryFill | MemoryInit(_) | MemoryGrow:
				MEMORY;
			default: 0;
		};

	/** A straight-line instruction's operands popped (high byte) and results pushed (low byte), or -1 when unknown. */
	public static function stackEffect(instruction:WasmInstruction, functionType:(Int) -> WasmFunctionType,
			structFields:Null<(Int) -> Null<Array<WasmFieldType>>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Int {
		inline function effect(pops:Int, pushes:Int):Int
			return (pops << 8) | pushes;
		return switch instruction {
			case Nop: effect(0, 0);
			case Select, SelectTyped(_): effect(3, 1);
			case LocalGet(_) | GlobalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_)
				| MemorySize | StructNewDefault(_):
				effect(0, 1);
			case LocalSet(_) | GlobalSet(_) | Drop: effect(1, 0);
			case LocalTee(_) | MemoryGrow | I32Load(_) | I32Load8S(_) | I32Load8U(_) | I32Load16S(_) | I32Load16U(_)
				| I64Load(_) | F32Load(_) | F64Load(_) | I32Eqz | I64Eqz | F64Ceil | F64Floor | F64Trunc | F64Nearest
				| F64Sqrt | F64Abs | F32Abs | F32Ceil | F32Floor | F32Trunc | F32Nearest | F32Sqrt
				| F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U | I64ExtendI32S | I64ExtendI32U
				| F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32FromF64 | I64FromF64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefTest(_) | RefCast(_)
				| StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayNewDefault(_) | ArrayLen:
				effect(1, 1);
			case I32Store(_) | I32Store8(_) | I32Store16(_) | I64Store(_) | I32ScalarStore(_) | I64ScalarStore(_)
				| F32Store(_) | F64Store(_) | StructSet(_, _):
				effect(2, 0);
			case I32Add | I32Sub | I32Mul | I32DivS | I32RemS | I32DivU | I32RemU | I32And | I32Xor | I32Or | I32Shl
				| I32ShrS | I32ShrU | I32Eq | I32LtS | I32LeS | I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64DivS
				| I64RemS | I64DivU | I64RemU | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU | I64Eq | I64LtS
				| I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add | F64Sub | F64Mul | F64Div
				| F64Min | F64Max | F32Eq | F32Lt | F32Le | F64Eq | F64Lt | F64Le | RefEq | ArrayNew(_)
				| ArrayNewData(_, _) | ArrayGet(_) | ArrayGetSigned(_) | ArrayGetUnsigned(_):
				effect(2, 1);
			case MemoryCopy | MemoryFill | MemoryInit(_) | ArraySet(_): effect(3, 0);
			case DataDrop(_): effect(0, 0);
			case ArrayFill(_): effect(4, 0);
			case ArrayCopy(_, _): effect(5, 0);
			case StructNew(typeIndex) if (structFields != null):
				var fields = structFields(typeIndex);
				fields != null ? effect(fields.length, 1) : -1;
			case Call(index):
				var type = functionType(index);
				type.parameters.length < 256 && type.results.length < 256 ? effect(type.parameters.length,
					type.results.length) : -1;
			case CallIndirect(typeIndex) if (callIndirectType != null):
				var type = callIndirectType(typeIndex);
				type != null && type.parameters.length + 1 < 256 && type.results.length < 256
					? effect(type.parameters.length + 1, type.results.length) : -1;
			default: -1;
		};
	}

	static function reads(instruction:WasmInstruction, local:Int):Bool
		return switch instruction {
			case LocalGet(index): index == local;
			default: false;
		};

	static function pureProducer(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | LocalGet(_) | GlobalGet(_): true;
			default: false;
		};

	/** `input` after the peephole and control-flow passes, run until neither finds anything. */
	public static function optimize(input:Array<WasmInstruction>):Array<WasmInstruction> {
		var scratch = new WasmBodyScratch();
		scratch.load(input);
		return optimizeScratch(scratch) ? scratch.result() : input;
	}

	/** `optimize` of the body in `scratch`, where it leaves the result; returns whether anything changed. */
	static function optimizeScratch(scratch:WasmBodyScratch):Bool {
		var start = scratch.arena.save(), everChanged = false;
		while (true) {
			var peep = peepholePass(scratch.body, scratch.clearNext());
			if (peep) {
				scratch.swap();
				everChanged = true;
			}
			var flow = controlFlowPass(scratch);
			scratch.arena.restore(start);
			if (flow) {
				scratch.swap();
				everChanged = true;
			} else if (!peep)
				break;
		}
		return everChanged;
	}

	/** One round of rewrites of adjacent instructions, from `current` to `next`, empty; false when none applies. */
	static function peepholePass(current:Array<WasmInstruction>, next:Array<WasmInstruction>):Bool {
		var index = 0, changed = false;
		while (index < current.length) {
			if (current[index] == Nop) {
				index++;
				changed = true;
				continue;
			}
			if (index + 1 < current.length) {
				var pair = rewritePair(current[index], current[index + 1]);
				if (pair != null) {
					if (pair != Nop)
						next.push(pair);
					index += 2;
					changed = true;
					continue;
				}
			}
			if (index + 2 < current.length) {
				switch [current[index], current[index + 1], current[index + 2]] {
					case [I32Eqz, I32Eqz, If(_)]:
						next.push(current[index + 2]);
						index += 3;
						changed = true;
						continue;
					case [I32Eqz, I32Eqz, BrIf(_)]:
						next.push(current[index + 2]);
						index += 3;
						changed = true;
						continue;
					case [I32Eqz, I32Eqz, I32Eqz]:
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [producer, I32Eqz, I32Eqz] if (isBoolProducer(producer)):
						next.push(producer);
						index += 3;
						changed = true;
						continue;
					case [RefNull(_), LocalGet(_), RefEq]:
						next.push(current[index + 1]);
						next.push(RefIsNull);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), LocalGet(_), I32Eq]:
						next.push(current[index + 1]);
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), GlobalGet(_), I32Eq]:
						next.push(current[index + 1]);
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), LocalGet(_), I32Add | I32Or | I32Xor]:
						next.push(current[index + 1]);
						index += 3;
						changed = true;
						continue;
					case [I32Const(1), LocalGet(_), I32Mul]:
						next.push(current[index + 1]);
						index += 3;
						changed = true;
						continue;
					case [I32Const(-1), LocalGet(_), I32And]:
						next.push(current[index + 1]);
						index += 3;
						changed = true;
						continue;
					default:
				}
				var folded:Null<WasmInstruction> = fold(current[index], current[index + 1], current[index + 2]);
				if (folded != null) {
					next.push(folded);
					index += 3;
					changed = true;
					continue;
				}
			}
			if (index + 4 < current.length && repeatsDeadLoad(current, index)) {
				index += 3;
				changed = true;
				continue;
			}
			if (index + 5 < current.length) {
				var cleared = zeroStorePair(current, index);
				if (cleared != null) {
					next.push(current[index]);
					next.push(I64Const(std.Int64.ofInt(0)));
					next.push(cleared);
					index += 6;
					changed = true;
					continue;
				}
			}
			next.push(current[index++]);
		}
		return changed;
	}

	/** Whether the load from `index`, whose value is dropped, is followed by one through the same local that traps whenever it does. */
	static function repeatsDeadLoad(body:Array<WasmInstruction>, index:Int):Bool
		return switch [body[index], body[index + 2], body[index + 3]] {
			case [LocalGet(base), Drop, LocalGet(same)] if (base == same):
				switch [body[index + 1], body[index + 4]] {
					case [StructGet(_, _), StructGet(_, _)]: true;
					case [dead, live]:
						var end = loadEnd(dead);
						end >= 0 && end <= loadEnd(live);
				}
			default: false;
		};

	/** The offset after the last byte that a load of a whole word reads, or -1 for any other instruction. */
	static function loadEnd(instruction:WasmInstruction):Int
		return switch instruction {
			case I32Load(offset) | F32Load(offset): offset + 4;
			case I64Load(offset) | F64Load(offset): offset + 8;
			default: -1;
		};

	/** The one 64-bit store that clears what the two 32-bit stores from `index` clear, words next to each other, or null. */
	static function zeroStorePair(body:Array<WasmInstruction>, index:Int):Null<WasmInstruction>
		return switch [body[index], body[index + 1], body[index + 2], body[index + 3], body[index + 4],
			body[index + 5]] {
				case [
					LocalGet(base),
					I32Const(0),
					I32Store(first) | I32ScalarStore(first),
					LocalGet(same),
					I32Const(0),
					I32Store(second) | I32ScalarStore(second)
				]
					if (base == same && second == first + 4):
					I64Store(first);
				default: null;
			};

	/**
	 * Simplifies structured control flow emitted by lowering:
	 * - drops unreachable instructions after `br`, `br_table`, `return`, `throw`, or `unreachable` within a block;
	 * - removes fallthrough `br` instructions that jump straight to enclosing void `block`/`if` ends;
	 * - removes empty `else` branches (`else; end`);
	 * - turns `if; br d; end` and `if; br d; else <body>; end` into `br_if (d - 1)` (and the mirrored `else; br d` into
	 *   `i32.eqz; br_if (d - 1)`), eliminating the `if` scope;
	 * - folds `i32.eqz; if <then> else <else> end` by swapping the branches;
	 * - unwraps unreferenced void `block ... end` scopes;
	 * - drops a redundant `return` at the very end of a function body.
	 *
	 * One round, from the body of `scratch` to its `next`; false when none applies.
	 */
	static function controlFlowPass(scratch:WasmBodyScratch):Bool {
		var body = scratch.body,
			next = scratch.clearNext(),
			frames = scratch.frames,
			index = 0,
			length = body.length,
			elses = scratch.arena.alloc<Int>(length),
			ends = scratch.arena.alloc<Int>(length),
			changed = false;
		controlBounds(body, frames, elses, ends);
		frames.truncate(0);
		while (index < length) {
			var instruction = body[index];
			switch instruction {
				case I32Const(value) if (index + 1 < length && body[index + 1].match(If(_))):
					var ifPos = index + 1,
						elsePos = elses.get(ifPos),
						endPos = ends.get(ifPos);
					if (endPos >= 0) {
						var result = switch body[ifPos] {
							case If(r): r;
							default: null;
						};
						if (value != 0) {
							var thenEnd = elsePos >= 0 ? elsePos : endPos;
							next.push(Block(result));
							for (pos in ifPos + 1...thenEnd)
								next.push(body[pos]);
							next.push(End);
						} else if (elsePos >= 0) {
							next.push(Block(result));
							for (pos in elsePos + 1...endPos)
								next.push(body[pos]);
							next.push(End);
						}
						index = endPos + 1;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case I32Eqz if (index + 1 < length && body[index + 1].match(If(_))):
					var ifPos = index + 1,
						elsePos = elses.get(ifPos),
						endPos = ends.get(ifPos);
					if (elsePos >= 0 && endPos >= 0) {
						next.push(body[ifPos]);
						for (pos in elsePos + 1...endPos)
							next.push(body[pos]);
						next.push(Else);
						for (pos in ifPos + 1...elsePos)
							next.push(body[pos]);
						next.push(End);
						index = endPos + 1;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case Block(result):
					var endPos = ends.get(index);
					if (endPos >= 0 && !hasBranchTo(body, index + 1, endPos, 0)) {
						emitShifted(next, body, index + 1, endPos, -1);
						index = endPos + 1;
						changed = true;
						continue;
					}
					frames.push(result == null ? VOID_BLOCK : VALUED);
					next.push(instruction);
					index++;
				case Loop(_):
					var endPos = ends.get(index);
					if (endPos >= 0 && !hasBranchTo(body, index + 1, endPos, 0)) {
						emitShifted(next, body, index + 1, endPos, -1);
						index = endPos + 1;
						changed = true;
						continue;
					}
					frames.push(LOOP);
					next.push(instruction);
					index++;
				case Try(result):
					frames.push(result == null ? VOID_TRY : VALUED);
					next.push(instruction);
					index++;
				case TryTable(result, _):
					frames.push(result == null ? VOID_TRY : VALUED);
					next.push(instruction);
					index++;
				case If(null):
					var elsePos = elses.get(index),
						endPos = ends.get(index);
					// Empty `if; end` -> `drop` (condition).
					if (elsePos < 0 && endPos == index + 1) {
						next.push(Drop);
						index = endPos + 1;
						changed = true;
						continue;
					}
					// `if; else; <body>; end` -> `i32.eqz; if; <body>; end`
					if (elsePos == index + 1 && endPos > elsePos + 1) {
						next.push(I32Eqz);
						next.push(If(null));
						for (pos in elsePos + 1...endPos)
							next.push(body[pos]);
						next.push(End);
						index = endPos + 1;
						changed = true;
						continue;
					}
					// `if; i32.const 1/0; local.set $x; else; i32.const 0/1; local.set $x; end`
					// and `if; i32.const 1/0; return; else; i32.const 0/1; return; end`
					if (elsePos == index + 3 && endPos == elsePos + 3) {
						switch [body[index + 1], body[index + 2], body[elsePos + 1], body[elsePos + 2]] {
							case [I32Const(1), LocalSet(a), I32Const(0), LocalSet(b)] if (a == b):
								next.push(I32Eqz);
								next.push(I32Eqz);
								next.push(LocalSet(a));
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), LocalSet(a), I32Const(1), LocalSet(b)] if (a == b):
								next.push(I32Eqz);
								next.push(LocalSet(a));
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(1), Return, I32Const(0), Return]:
								next.push(I32Eqz);
								next.push(I32Eqz);
								next.push(Return);
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), Return, I32Const(1), Return]:
								next.push(I32Eqz);
								next.push(Return);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; br d; end` -> `br_if (d - 1)` when `d` targets a 0-arity enclosing label.
					if (elsePos < 0 && endPos == index + 2) {
						switch body[index + 1] {
							case Br(depth) if (canBranchZero(frames, depth)):
								next.push(BrIf(depth - 1));
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; br d; else <body>; end` -> `br_if (d - 1); <body>`
					if (elsePos == index + 2 && endPos >= 0) {
						switch body[index + 1] {
							case Br(depth) if (canBranchZero(frames, depth)
								&& !hasBranchTo(body, elsePos + 1, endPos, 0)):
								next.push(BrIf(depth - 1));
								emitShifted(next, body, elsePos + 1, endPos, -1);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; <body>; else; br d; end` -> `i32.eqz; br_if (d - 1); <body>` (only if `br d` is not a fallthrough).
					if (elsePos > index && endPos == elsePos + 2) {
						switch body[elsePos + 1] {
							case Br(depth) if (canBranchZero(frames, depth)
								&& !isFallthroughInIf(body, elsePos + 1, depth, frames, ends)
								&& !hasBranchTo(body, index + 1, elsePos, 0)):
								next.push(I32Eqz);
								next.push(BrIf(depth - 1));
								emitShifted(next, body, index + 1, elsePos, -1);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					frames.push(VOID_IF);
					next.push(instruction);
					index++;
				case If(I32):
					var elsePos = elses.get(index),
						endPos = ends.get(index);
					if (elsePos == index + 2 && endPos == elsePos + 2) {
						switch [body[index + 1], body[elsePos + 1]] {
							case [I32Const(1), I32Const(0)]:
								next.push(I32Eqz);
								next.push(I32Eqz);
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), I32Const(1)]:
								next.push(I32Eqz);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					frames.push(VALUED);
					next.push(instruction);
					index++;
				case If(result):
					frames.push(result == null ? VOID_IF : VALUED);
					next.push(instruction);
					index++;
				case Else:
					if (index + 1 < length && body[index + 1] == End) {
						index++;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case End:
					if (frames.length > 0)
						frames.pop();
					next.push(instruction);
					index++;
				case Br(depth):
					var afterDead = skipDeadTail(body, index + 1);
					if (afterDead > index + 1)
						changed = true;
					if (isFallthroughBr(body, afterDead - 1, depth, frames, ends)) {
						index = afterDead;
						changed = true;
						continue;
					}
					next.push(instruction);
					index = afterDead;
				case BrIf(depth) if (isFallthroughBr(body, index, depth, frames, ends)):
					next.push(Drop);
					index++;
					changed = true;
				case BrTable(_, _) | Return | Throw(_) | Unreachable:
					next.push(instruction);
					var afterDead = skipDeadTail(body, index + 1);
					if (afterDead > index + 1)
						changed = true;
					index = afterDead;
				default:
					next.push(instruction);
					index++;
			}
		}
		if (next.length > 0 && next[next.length - 1] == Return) {
			next.pop();
			changed = true;
		}
		return changed;
	}

	// An open control frame, as far as the branches to it matter: what it is, when it leaves no value.
	static inline final VALUED = 0;
	static inline final VOID_BLOCK = 1;
	static inline final VOID_IF = 2;
	static inline final VOID_TRY = 3;
	static inline final LOOP = 4;

	/** Whether `Br(depth)` inside an `If(null)` targets an outer frame in `frames` whose branch arity is 0. */
	static function canBranchZero(frames:Array<Int>, depth:Int):Bool {
		if (depth < 1 || depth > frames.length)
			return false;
		return frames[frames.length - depth] != VALUED;
	}

	/** Skips unreachable instructions following an unconditional transfer up to `Else`, `Catch`, or `End` at depth 0. */
	static function skipDeadTail(body:Array<WasmInstruction>, start:Int):Int {
		var pos = start, depth = 0;
		while (pos < body.length) {
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
					depth++;
				case Else | Catch(_) if (depth == 0):
					return pos;
				case End:
					if (depth == 0)
						return pos;
					depth--;
				default:
			}
			pos++;
		}
		return pos;
	}

	/**
	 * Fills `elses` and `ends` with the `Else` and `End` of each control opener of `body`, and the `End` of each `Else`, by position:
	 * -1 where there is none. One walk finds them all, as looking ahead from each opener costs a nested body its length times its
	 * depth. `openers` is scratch.
	 */
	static function controlBounds(body:Array<WasmInstruction>, openers:Array<Int>, elses:ArenaSlice<Int>,
			ends:ArenaSlice<Int>):Void {
		elses.fill(-1);
		ends.fill(-1);
		openers.truncate(0);
		for (pos in 0...body.length)
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
					openers.push(pos);
				case Else if (openers.length > 0 && elses.get(openers[openers.length - 1]) < 0):
					elses.set(openers[openers.length - 1], pos);
				case End if (openers.length > 0):
					var opener = openers[openers.length - 1], elsePos = elses.get(opener);
					openers.pop();
					ends.set(opener, pos);
					if (elsePos >= 0)
						ends.set(elsePos, pos);
				default:
			}
	}

	/**
	 * Whether `Br(depth)` ending at `brPos` (so the next reachable token is at `brPos + 1`) falls straight through
	 * to the `End` of its target frame without executing any intervening instruction.
	 */
	static function isFallthroughBr(body:Array<WasmInstruction>, brPos:Int, depth:Int,
			frames:Array<Int>, ends:ArenaSlice<Int>):Bool {
		if (depth < 0 || depth >= frames.length)
			return false;
		for (k in 0...depth + 1) {
			var frame = frames[frames.length - 1 - k];
			if (frame != VOID_BLOCK && frame != VOID_IF)
				return false;
		}
		var pos = brPos + 1;
		for (k in 0...depth + 1) {
			if (pos >= body.length)
				return false;
			if (frames[frames.length - 1 - k] == VOID_IF && body[pos] == Else) {
				var endPos = ends.get(pos);
				if (endPos < 0)
					return false;
				pos = endPos + 1;
			} else if (body[pos] == End)
				pos++;
			else
				return false;
		}
		return true;
	}

	/** `isFallthroughBr` of a branch inside an `if` without a value, which `frames` does not have yet. */
	static function isFallthroughInIf(body:Array<WasmInstruction>, brPos:Int, depth:Int, frames:Array<Int>,
			ends:ArenaSlice<Int>):Bool {
		frames.push(VOID_IF);
		var result = isFallthroughBr(body, brPos, depth, frames, ends);
		frames.pop();
		return result;
	}

	/** Whether any branch in `body[start...end]` targets `targetDepth` relative to `start`. */
	static function hasBranchTo(body:Array<WasmInstruction>, start:Int, end:Int, targetDepth:Int):Bool {
		var depth = 0;
		for (pos in start...end)
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_):
					depth++;
				case TryTable(_, catches):
					for (clause in catches)
						switch clause {
							case Tag(_, label) | CatchAll(label) if (label == depth + targetDepth):
								return true;
							default:
						}
					depth++;
				case End:
					depth--;
				case Br(d) | BrIf(d) if (d == depth + targetDepth):
					return true;
				case BrTable(targets, defaultDepth):
					if (defaultDepth == depth + targetDepth)
						return true;
					for (d in targets)
						if (d == depth + targetDepth)
							return true;
				default:
			}
		return false;
	}

	/** Copies `body[start...end]` into `output`, shifting every branch targeting strictly outside by `delta`. */
	static function emitShifted(output:Array<WasmInstruction>, body:Array<WasmInstruction>, start:Int, end:Int,
			delta:Int):Void {
		var depth = 0;
		for (pos in start...end) {
			var instruction = body[pos];
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					output.push(instruction);
					depth++;
				case TryTable(result, catches):
					var shifted = [for (clause in catches) switch clause {
						case Tag(tag, label): Tag(tag, label > depth ? label + delta : label);
						case CatchAll(label): CatchAll(label > depth ? label + delta : label);
					}];
					output.push(TryTable(result, shifted));
					depth++;
				case End:
					output.push(instruction);
					depth--;
				case Br(d):
					output.push(d > depth ? Br(d + delta) : instruction);
				case BrIf(d):
					output.push(d > depth ? BrIf(d + delta) : instruction);
				case BrTable(targets, defaultDepth):
					output.push(BrTable([for (d in targets) d > depth ? d + delta : d],
						defaultDepth > depth ? defaultDepth + delta : defaultDepth));
				default:
					output.push(instruction);
			}
		}
	}

	static function isBoolProducer(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Eqz | I32Eq | I32LtS | I32LeS | I32LtU | I32LeU | I64Eqz | I64Eq | I64LtS | I64LeS | I64LtU
				| I64LeU | F32Eq | F32Lt | F32Le | F64Eq | F64Lt | F64Le | RefIsNull | RefEq | RefTest(_):
				true;
			default: false;
		};

	static inline function isI64Zero(value:Int64):Bool
		return value.high == 0 && value.low == 0;

	static inline function isI64One(value:Int64):Bool
		return value.high == 0 && value.low == 1;

	static inline function isI64AllOnes(value:Int64):Bool
		return value.high == -1 && value.low == -1;

	/** What replaces the adjacent instructions `left` and `right`: one instruction, `Nop` for none at all, or null to leave them. */
	static function rewritePair(left:WasmInstruction, right:WasmInstruction):Null<WasmInstruction> {
		return switch [left, right] {
			case [_, Drop] if (pureProducer(left)): Nop;
			case [LocalGet(a), LocalSet(b)] if (a == b): Nop;
			case [LocalGet(a), LocalTee(b)] if (a == b): left;
			case [LocalSet(a), LocalGet(b)] if (a == b): LocalTee(a);
			case [LocalTee(a), Drop]: LocalSet(a);
			case [LocalTee(a), LocalSet(b)] if (a == b): right;
			case [LocalTee(a), LocalTee(b)] if (a == b): left;
			case [GlobalGet(a), GlobalSet(b)] if (a == b): Nop;
			case [I32Const(0), BrIf(_)]: Nop;
			case [I32Const(value), BrIf(depth)] if (value != 0): Br(depth);
			case [I32Const(0), I32Eq | I32LeU]: I32Eqz;
			case [I32Const(value), I32Eqz]: I32Const(value == 0 ? 1 : 0);
			case [I32Const(0), I32Add | I32Sub | I32Or | I32Xor | I32Shl | I32ShrS | I32ShrU]: Nop;
			case [I32Const(1), I32Mul | I32DivS | I32DivU]: Nop;
			case [I32Const(-1), I32And]: Nop;
			case [I64Const(value), I64Eq | I64LeU] if (isI64Zero(value)): I64Eqz;
			case [I64Const(value), I64Eqz]: I32Const(isI64Zero(value) ? 1 : 0);
			case [I64Const(value), I64Add | I64Sub | I64Or | I64Xor | I64Shl | I64ShrS | I64ShrU] if (isI64Zero(value)):
				Nop;
			case [I64Const(value), I64Mul | I64DivS | I64DivU] if (isI64One(value)): Nop;
			case [I64Const(value), I64And] if (isI64AllOnes(value)): Nop;
			case [I32Const(value), I64ExtendI32S]: I64Const(std.Int64.ofInt(value));
			case [I32Const(value), I64ExtendI32U]: I64Const(std.Int64.make(0, value));
			case [I64Const(value), I32WrapI64]: I32Const(value.low);
			case [I32Const(value), F64ConvertI32S]: F64Const(value * 1.0);
			case [RefNull(_), RefIsNull]: I32Const(1);
			case [RefNull(_), RefEq]: RefIsNull;
			case [RefNull(heap), RefCast(target)] if (target.nullable && WasmTypeEquality.heapTypes(heap, target.heap)):
				left;
			case [RefNull(Any | Eq | Struct | Array | None), RefCast(target)] if (target.nullable): RefNull(None);
			case [RefCast(a),
				RefCast(b)] if ((!a.nullable || b.nullable) && WasmTypeEquality.heapTypes(a.heap, b.heap)):
				left;
			case [
				StructNew(t) | StructNewDefault(t) | ArrayNew(t) | ArrayNewDefault(t) | ArrayNewData(t, _),
				RefCast(target)
			]:
				switch target.heap {
					case Type(targetType) if (targetType == t): left;
					default: null;
				}
			default: null;
		};
	}

	static function fold(left:WasmInstruction, right:WasmInstruction, operation:WasmInstruction):Null<WasmInstruction> {
		return switch operation {
			case I32Add | I32Sub | I32Mul | I32DivS | I32RemS | I32And | I32Xor | I32Or | I32Shl | I32ShrS | I32ShrU
				| I32Eq | I32LtS | I32LeS | I32LtU | I32LeU:
				foldI32(left, right, operation);
			case I64Add | I64Sub | I64Mul | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU | I64Eq | I64LtS
				| I64LeS | I64LtU | I64LeU:
				foldI64(left, right, operation);
			case F64Add | F64Sub | F64Mul | F64Div | F64Eq | F64Lt | F64Le:
				foldF64(left, right, operation);
			default: null;
		};
	}

	static function foldI32(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case I32Const(a):
				switch right {
					case I32Const(b):
						switch operation {
							case I32Add: I32Const(a + b);
							case I32Sub: I32Const(a - b);
							case I32Mul: I32Const(a * b);
							case I32DivS if (b != 0 && !(a == (1 << 31) && b == -1)): I32Const(Math.trunc(a / b));
							case I32RemS if (b != 0 && !(a == (1 << 31) && b == -1)): I32Const(a % b);
							case I32And: I32Const(a & b);
							case I32Xor: I32Const(a ^ b);
							case I32Or: I32Const(a | b);
							case I32Shl: I32Const(a << (b & 31));
							case I32ShrS: I32Const(a >> (b & 31));
							case I32ShrU: I32Const(a >>> (b & 31));
							case I32Eq: I32Const(a == b ? 1 : 0);
							case I32LtS: I32Const(a < b ? 1 : 0);
							case I32LeS: I32Const(a <= b ? 1 : 0);
							case I32LtU: I32Const(((a < 0) != (b < 0) ? b < 0 : a < b) ? 1 : 0);
							case I32LeU: I32Const((a == b || ((a < 0) != (b < 0) ? b < 0 : a < b)) ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}

	static function foldI64(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case I64Const(a):
				switch right {
					case I64Const(b):
						switch operation {
							case I64Add: I64Const(std.Int64.add(a, b));
							case I64Sub: I64Const(std.Int64.sub(a, b));
							case I64Mul: I64Const(std.Int64.mul(a, b));
							case I64And: I64Const(std.Int64.and(a, b));
							case I64Xor: I64Const(std.Int64.xor(a, b));
							case I64Or: I64Const(std.Int64.or(a, b));
							case I64Shl: I64Const(std.Int64.shl(a, b.low & 63));
							case I64ShrS: I64Const(std.Int64.shr(a, b.low & 63));
							case I64ShrU: I64Const(std.Int64.ushr(a, b.low & 63));
							case I64Eq: I32Const(a.high == b.high && a.low == b.low ? 1 : 0);
							case I64LtS: I32Const(std.Int64.compare(a, b) < 0 ? 1 : 0);
							case I64LeS: I32Const(std.Int64.compare(a, b) <= 0 ? 1 : 0);
							case I64LtU: I32Const(std.Int64.ucompare(a, b) < 0 ? 1 : 0);
							case I64LeU: I32Const(std.Int64.ucompare(a, b) <= 0 ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}

	static function foldF64(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case F64Const(a):
				switch right {
					case F64Const(b):
						switch operation {
							case F64Add: F64Const(a + b);
							case F64Sub: F64Const(a - b);
							case F64Mul: F64Const(a * b);
							case F64Div if (b != 0): F64Const(a / b);
							case F64Eq: I32Const(a == b ? 1 : 0);
							case F64Lt: I32Const(a < b ? 1 : 0);
							case F64Le: I32Const(a <= b ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}
}
