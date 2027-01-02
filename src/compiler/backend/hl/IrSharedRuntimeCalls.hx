package compiler.backend.hl;

import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrLoopForest;

/**
 * On HashLink the lowering writes a fast path in place of a call to some runtime functions (an array push, a byte read or write; see
 * `HlCallLower.lowerRuntimeFastPath`): a dozen instructions where stock Haxe writes one call, at every call site. HashLink compiles every
 * instruction of a module when it loads it, so that is start-up time paid for each site. Calls normally share a helper per runtime
 * function and signature. Byte writes inside loops keep their checked fast path at the call site to avoid a call per byte.
 *
 * It is a HashLink lowering decision, so the HashLink module assembler applies it to its own copy of the final IR (`HlModuleAssembler`):
 * the IR every backend shares keeps the runtime calls. The helpers are named under `__`, which the inliner would never inline.
 */
class IrSharedRuntimeCalls {
	/** The runtime functions the HashLink lowering writes a fast path for. */
	static function shared(name:String):Bool
		return name == "__bytes_get" || name == "__bytes_try_set" || HlLoweringDecisions.isTypedPush(name);

	public static inline final SUFFIX = "$shared:";

	/** Whether `name` is a helper's: every runtime function it shares is named under `__`, as its helpers are. */
	public static function isHelper(name:String):Bool {
		if (name.byteLength() < 2 || name.utf8Bytes().get(0) != "_".code
			|| name.utf8Bytes().get(1) != "_".code)
			return false;
		var at = name.find(SUFFIX);
		return at != null && name.startIndex().isBefore(at) && shared(name.slice(name.startIndex(), at));
	}

	/**
	 * `program` with its runtime calls going through helpers, added after its own functions, and the helpers' names. With `queries`,
	 * a function whose IR is the object it was last time keeps the form it got then, and a helper made before is that object again;
	 * with `checks`, a kept form is made again and compared. With `consumes`, nothing but the caller reads `program` again (no
	 * session, `CompileOptions.keepIr` off): a body only one function holds is rewritten in place rather than shared by a copy.
	 */
	public static function apply(program:IrProgram, ?queries:compiler.backend.hl.incremental.HlFunctionQueries,
			checks = false, consumes = false,
			?programChange:compiler.ir.pipeline.IrFunctionStages.ProgramChange):{
				program:IrProgram,
				helpers:Array<String>,
				change:Null<compiler.ir.pipeline.IrFunctionStages.ProgramChange>
			} {
		// O(changed) fast path when `ProgramChange` identifies the few changed functions since the last `apply`.
		if (!checks && !consumes && queries != null && programChange != null
			&& programChange.previous != 0 && programChange.previousPositions == null
			&& programChange.prefix == program.functions.length) {
			var dirty = programChange.current,
				cache = dirty == null ? null : queries.sharedCallsCache.value(0);
			if (dirty != null && cache != null && cache.inputProducer == programChange.previous
				&& cache.inputFunctions.length == program.functions.length) {
				var srcFns = program.functions,
					ok = dirty.length <= 64,
					patched:Array<{index:Int, fn:IrFunction, out:IrFunction}> = [],
					deltaCounts:Map<String, Int> = [],
					graph:Null<IrBodyGraph> = null,
					builder:Null<IrBodyBuilder> = null,
					rows:Array<Int> = [],
					targets:Array<Int> = [];
				for (i in dirty) {
					if (!ok)
						break;
					var fn = srcFns[i], prev = cache.inputFunctions[i];
					if (fn == prev)
						continue;
					if (isHelper(fn.name) || isHelper(prev.name)) {
						ok = false;
						break;
					}
					var prevKept = queries.sharedCalls.of(prev);
					if (prevKept == null) {
						ok = false;
						break;
					}
					var made = queries.sharedCalls.of(fn);
					if (made == null) {
						if (graph == null)
							graph = new IrBodyGraph();
						if (builder == null)
							builder = new IrBodyBuilder();
						var body = fn.freezeBody(builder),
							calls:Array<SharedCall> = [],
							loops:Null<IrLoopForest> = null;
						rows.truncate(0);
						targets.truncate(0);
						for (block in 0...body.blockCount()) {
							var row = body.firstRow(block);
							while (row >= 0) {
								if (body.opcode(row) == IrOpcode.Call && shared(body.symbol(row).name)) {
									if (body.symbol(row).name == "__bytes_try_set") {
										if (loops == null)
											loops = new IrLoopForest(body, graph.reset(body));
										if (loops.loopOf(body.blockId(block)) >= 0) {
											row = body.nextRow(row);
											continue;
										}
									}
									var sig = IrTypeIds.id(IrType.Function([
										for (operand in 0...body.operandCount(row)) body.valueType(body.operand(row,
											operand))
									], body.valueType(body.output(row))));
									var call:SharedCall = {name: body.symbol(row).name, signature: sig};
									var key = helperKeyOf(call.name, sig);
									if (!cache.helperRefCounts.exists(key)) {
										ok = false;
										break;
									}
									calls.push(call);
									rows.push(row);
									targets.push(IrSymbol.of(key).id);
								}
								row = body.nextRow(row);
							}
							if (!ok)
								break;
						}
						if (!ok)
							break;
						var created = rows.length == 0
							? SharedCalls.NONE : new SharedCalls(IrFunction.ofBody(body.withAuxes(rows, targets)),
							calls);
						made = queries.keepSharedCalls(fn, created);
					}
					for (call in prevKept.calls) {
						var k = helperKeyOf(call.name, call.signature);
						deltaCounts.set(k, (deltaCounts.get(k) ?? 0) - 1);
					}
					for (call in made.calls) {
						var k = helperKeyOf(call.name, call.signature);
						if (!cache.helperRefCounts.exists(k)) {
							ok = false;
							break;
						}
						deltaCounts.set(k, (deltaCounts.get(k) ?? 0) + 1);
					}
					if (!ok)
						break;
					patched.push({index: i, fn: fn, out: made.result ?? fn});
				}
				if (ok) {
					for (k => delta in deltaCounts) {
						var cur = cache.helperRefCounts.get(k) ?? 0;
						if (cur + delta <= 0) {
							ok = false;
							break;
						}
					}
				}
				if (ok) {
					queries.sharedCallsCache.changeInPlace(0);
					var outDirty:Array<Int> = [];
					var nextOutput = patched.length == 0 ? cache.outputFunctions : cache.outputFunctions.copy();
					for (p in patched) {
						cache.inputFunctions[p.index] = p.fn;
						nextOutput[p.index] = p.out;
						outDirty.push(p.index);
					}
					cache.outputFunctions = nextOutput;
					for (k => delta in deltaCounts)
						if (delta != 0)
							cache.helperRefCounts.set(k, (cache.helperRefCounts.get(k) ?? 0) + delta);
					for (h in cache.helpers) {
						var slot = queries.sharedHelpers.slotOf(h.name);
						if (slot >= 0)
							queries.sharedHelpers.holdSlot(slot);
					}
					var nextOutputRun = queries.nextSharedCallsRun(),
						prevOutputRun = cache.outputProducer;
					cache.inputProducer = programChange.producer;
					cache.outputProducer = nextOutputRun;
					var outProgram = new IrProgram(program.entryPoint);
					outProgram.natives = program.natives;
					outProgram.cNatives = program.cNatives;
					outProgram.objects = program.objects;
					outProgram.interfaces = program.interfaces;
					outProgram.enums = program.enums;
					outProgram.staticFields = program.staticFields;
					outProgram.keepFacts(program);
					outProgram.functions = nextOutput;
					var outChange = new compiler.ir.pipeline.IrFunctionStages.IrStageChanges();
					outChange.produced(nextOutputRun, prevOutputRun, outDirty, nextOutput.length);
					outChange.tablesUnchanged = programChange.tablesUnchanged;
					return {program: outProgram, helpers: cache.helperNames, change: outChange};
				}
			}
		}
		// A helper may follow its callers. Resolve names during the walk, then build only the missing helpers.
		var present:Map<String, Bool> = [];
		var pending:Array<{key:String, make:() -> IrFunction}> = [];
		// The helper of each runtime function by signature id, so a call site whose helper is known spells no name.
		var named:Map<String, Map<Int, String>> = [];
		function helper(name:String, signature:Int):String {
			var bySignature = named.get(name);
			if (bySignature == null) {
				bySignature = [];
				named.set(name, bySignature);
			}
			var known = bySignature.get(signature);
			if (known != null)
				return known;
			var arguments:Array<IrType>, result:IrType;
			switch IrTypeIds.type(signature) {
				case Function(parameters, returned):
					arguments = parameters;
					result = returned;
				default:
					throw new compiler.core.InternalError('runtime call $name has no function signature');
			}
			var key = name + SUFFIX + IrTypeIdentity.listText(arguments) + "->"
				+ IrTypeIdentity.text(result);
			bySignature.set(signature, key);
			function make():IrFunction {
				var builder = new IrBuilder(),
					parameters = [for (index in 0...arguments.length) builder.argument("value" + index,
						arguments[index])];
				builder.returnValue(builder.call(name, parameters, result));
				return builder.finish(key, result, GeneratedHelper);
			}
			pending.push({key: key, make: make});
			return key;
		}
		if (consumes && queries != null)
			throw new compiler.core.InternalError("A session's program cannot be consumed: its caches read it again");
		var graph = new IrBodyGraph();
		var sole = consumes ? IrFunction.soleBodies(program.functions) : null;
		// A helper's own call always keeps the fast path.
		var result = program.copy(),
			builder = new IrBodyBuilder(),
			rows:Array<Int> = [],
			targets:Array<Int> = [];
		var helperRefCounts:Map<String, Int> = [];
		function noteHelperRef(key:String):Void
			helperRefCounts.set(key, (helperRefCounts.get(key) ?? 0) + 1);
		// Without a session every body is read, so which functions call a shared runtime function is read on the IR threads first,
		// and the rows of no other are walked below. A session's kept functions stay undecoded.
		var calling = queries == null ? callers(program.functions) : null;
		// The copy already owns its function list. Only replace callers whose bodies changed.
		for (index in 0...program.functions.length) {
			var fn = program.functions[index];
			var kept = queries == null ? null : queries.sharedCalls.of(fn);
			if (kept != null && !checks) {
				for (call in kept.calls)
					noteHelperRef(helper(call.name, call.signature));
				if (kept.result != null)
					result.functions[index] = kept.result;
				continue;
			}
			// Only ordinary callers enter sharedCalls, so a cache hit already rules out a helper.
			if (isHelper(fn.name)) {
				present.set(fn.name, true);
				continue;
			}
			// Frozen: a rewritten function shares its columns (`IrBody.withAuxes`), unless its body is the caller's alone to edit.
			var own = fn.encodedBody(),
				isSole = sole != null && sole.get(own) == true,
				body = isSole ? own : fn.freezeBody(builder),
				calls:Array<SharedCall> = [];
			var loops:Null<IrLoopForest> = null;
			rows.truncate(0);
			targets.truncate(0);
			for (block in 0...(calling == null || calling[index] ? body.blockCount() : 0)) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Call && shared(body.symbol(row).name)) {
						if (body.symbol(row).name == "__bytes_try_set") {
							if (loops == null)
								loops = new IrLoopForest(body, graph.reset(body));
							if (loops.loopOf(body.blockId(block)) >= 0) {
								row = body.nextRow(row);
								continue;
							}
						}
						var call:SharedCall = {
							name: body.symbol(row).name,
							signature: IrTypeIds.id(IrType.Function([
								for (operand in 0...body.operandCount(row)) body.valueType(body.operand(row, operand))
							], body.valueType(body.output(row))))
						};
						var helperName = helper(call.name, call.signature);
						noteHelperRef(helperName);
						calls.push(call);
						rows.push(row);
						targets.push(IrSymbol.of(helperName).id);
					}
					row = body.nextRow(row);
				}
			}
			if (isSole) {
				if (rows.length == 0)
					continue;
				var claimed = IrBodyEdit.tryClaim(own, true);
				if (claimed != null) {
					for (index in 0...rows.length)
						claimed.setAux(rows[index], targets[index]);
					// Another object, as a shared copy would be: what was worked out from the function before names its old calls.
					result.functions[index] = IrFunction.ofOwnedBody(claimed);
					continue;
				}
				body = fn.freezeBody(builder);
			}
			var made = rows.length == 0
				? SharedCalls.NONE : new SharedCalls(IrFunction.ofBody(body.withAuxes(rows, targets)),
				calls);
			if (kept != null) {
				if (!SharedCalls.same(kept, made))
					throw new compiler.core.InternalError('--check-reuse: the shared runtime calls kept for ${fn.name} differ from its body');
				made = kept;
			} else if (queries != null)
				made = queries.keepSharedCalls(fn, made);
			if (made.result != null)
				result.functions[index] = made.result;
		}
		var added:Array<IrFunction> = [];
		for (request in pending) {
			if (present.exists(request.key))
				continue;
			present.set(request.key, true);
			added.push(queries == null ? request.make() : queries.sharedHelpers.take(request.key, request.make));
		}
		added.sort((left, right) -> left.name < right.name ? -1 : left.name > right.name ? 1 : 0);
		for (fn in added)
			result.functions.push(fn);
		var helperNames = [for (fn in added) fn.name];
		var outChange:Null<compiler.ir.pipeline.IrFunctionStages.ProgramChange> = null;
		if (!checks && !consumes && queries != null && programChange != null && programChange.producer != 0) {
			var outputRun = queries.nextSharedCallsRun();
			queries.sharedCallsCache.write(0, {
				inputProducer: programChange.producer,
				outputProducer: outputRun,
				inputFunctions: program.functions.copy(),
				outputFunctions: result.functions.copy(),
				helpers: added,
				helperNames: helperNames,
				helperRefCounts: helperRefCounts
			});
			outChange = new compiler.ir.pipeline.IrFunctionStages.IrStageChanges();
			outChange.produced(outputRun, 0, null, result.functions.length);
			outChange.tablesUnchanged = programChange.tablesUnchanged;
		}
		return {program: result, helpers: helperNames, change: outChange};
	}

	static function callers(functions:Array<IrFunction>):Array<Bool> {
		var calling:Array<Bool> = [for (_ in 0...functions.length) false];
		var threads = functions.length < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS
			? 1 : compiler.ir.pipeline.IrFunctionStages.irThreads();
		compiler.core.Parallel.forEachWith(functions.length, threads, () -> 0,
			(index, _) -> calling[index] = callsShared(functions[index].encodedBody()));
		return calling;
	}

	static function callsShared(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && shared(body.symbol(row).name))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static function helperKeyOf(name:String, signature:Int):String {
		switch IrTypeIds.type(signature) {
			case Function(parameters, returned):
				return name + SUFFIX + IrTypeIdentity.listText(parameters) + "->" + IrTypeIdentity.text(returned);
			default:
				throw new compiler.core.InternalError('runtime call $name has no function signature');
		}
	}
}

/** Warm cache for O(changed) `IrSharedRuntimeCalls.apply` driven by `ProgramChange`. */
typedef SharedCallsCache = {
	var inputProducer:Int;
	var outputProducer:Int;
	final inputFunctions:Array<IrFunction>;
	var outputFunctions:Array<IrFunction>;
	final helpers:Array<IrFunction>;
	final helperNames:Array<String>;
	final helperRefCounts:Map<String, Int>;
}

/** A runtime call `IrSharedRuntimeCalls` sends through a helper: the runtime function and the id of its function type. */
typedef SharedCall = {
	final name:String;
	final signature:Int;
}

/** A function's form with its runtime calls through helpers, and those calls; `NONE` for a function that makes none. */
class SharedCalls {
	@:processWide("the form of a function that makes no shared runtime call: the function itself, never changed")
	public static final NONE = new SharedCalls(null, []);

	/** The rewritten function; null for the function itself. */
	public final result:Null<IrFunction>;

	public final calls:Array<SharedCall>;

	public function new(result:Null<IrFunction>, calls:Array<SharedCall>) {
		this.result = result;
		this.calls = calls;
	}

	/**
	 * Writes `form` to a store, its rewritten function by its number in `table` and each call's signature through the segment's
	 * identities: a restart takes the form, and the function it rewrote to, without reading the body (ADR 0025 decision 9).
	 */
	public static function write(form:SharedCalls, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var result = form.result;
		output.int(result == null ? -1 : table.numberOf(result));
		output.int(form.calls.length);
		for (call in form.calls) {
			output.text(call.name);
			output.int(table.typeIndex(compiler.ir.IrTypeIds.type(call.signature)));
		}
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):SharedCalls {
		var number = input.int(), count = input.count();
		if (number < 0 && count == 0)
			return NONE;
		var calls:Array<SharedCall> = [for (_ in 0...count) {
			var name = input.text();
			{
				name: name, signature: compiler.ir.IrTypeIds.id(table.typeAt(input.int()))
			};
		}];
		return new SharedCalls(number < 0 ? null : table.loadedAt(number), calls);
	}

	/** Whether two forms of one function make the same calls and have the same IR (`--check-reuse`). */
	public static function same(left:SharedCalls, right:SharedCalls):Bool {
		if (left == right)
			return true;
		if (left.calls.length != right.calls.length)
			return false;
		for (index in 0...left.calls.length)
			if (left.calls[index].name != right.calls[index].name
				|| left.calls[index].signature != right.calls[index].signature)
				return false;
		var a = left.result, b = right.result;
		return a == b || (a != null && b != null && compiler.ir.codec.IrFunctionStateEquality.same(a, b));
	}
}
