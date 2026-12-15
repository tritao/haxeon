package compiler.backend.hl;

import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBodyBuilder;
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
 * `HlLower.lowerRuntimeFastPath`): a dozen instructions where stock Haxe writes one call, at every call site. HashLink compiles every
 * instruction of a module when it loads it, so that is start-up time paid for each site. Calls normally share a helper per runtime
 * function and signature. Byte writes inside loops keep their checked fast path at the call site to avoid a call per byte.
 *
 * It is a HashLink lowering decision, so the HashLink module assembler applies it to its own copy of the final IR (`HlModuleAssembler`):
 * the IR every backend shares keeps the runtime calls. The helpers are named under `__`, which the inliner would never inline.
 */
@:nullSafety(Strict)
class IrSharedRuntimeCalls {
	/** The runtime functions the HashLink lowering writes a fast path for. */
	static function shared(name:String):Bool
		return name == "__bytes_get" || name == "__bytes_try_set" || HlLoweringDecisions.isTypedPush(name);

	public static inline final SUFFIX = "$shared:";

	/** Whether `name` is a helper's: every runtime function it shares is named under `__`, as its helpers are. */
	public static function isHelper(name:String):Bool {
		if (name.length < 2 || StringTools.fastCodeAt(name, 0) != "_".code
			|| StringTools.fastCodeAt(name, 1) != "_".code)
			return false;
		var at = name.indexOf(SUFFIX);
		return at > 0 && shared(name.substr(0, at));
	}

	/**
	 * `program` with its runtime calls going through helpers, added after its own functions, and the helpers' names. With `queries`,
	 * a function whose IR is the object it was last time keeps the form it got then, and a helper made before is that object again;
	 * with `checks`, a kept form is made again and compared. With `consumes`, nothing but the caller reads `program` again (no
	 * session, `CompileOptions.keepIr` off): a body only one function holds is rewritten in place rather than shared by a copy.
	 */
	public static function apply(program:IrProgram, ?queries:compiler.backend.hl.incremental.HlFunctionQueries,
			checks = false, consumes = false):{
				program:IrProgram,
				helpers:Array<String>
			} {
		// A helper may follow its callers. Resolve names during the walk, then build only the missing helpers.
		var present:Map<String, Bool> = [];
		var pending:Array<{key:String, make:Void->IrFunction}> = [];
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
		// The copy already owns its function list. Only replace callers whose bodies changed.
		for (index in 0...program.functions.length) {
			var fn = program.functions[index];
			var kept = queries == null ? null : queries.sharedCalls.of(fn);
			if (kept != null && !checks) {
				for (call in kept.calls)
					helper(call.name, call.signature);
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
				claimed = sole != null && sole.get(own) == true ? own.claim() : null,
				body = claimed ?? fn.freezeBody(builder),
				calls:Array<SharedCall> = [];
			var loops:Null<IrLoopForest> = null;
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
						var call:SharedCall = {
							name: body.symbol(row).name,
							signature: IrTypeIds.id(IrType.Function([
								for (operand in 0...body.operandCount(row)) body.valueType(body.operand(row, operand))
							], body.valueType(body.output(row))))
						};
						calls.push(call);
						rows.push(row);
						targets.push(IrSymbol.of(helper(call.name, call.signature)).id);
					}
					row = body.nextRow(row);
				}
			}
			if (claimed != null) {
				for (index in 0...rows.length)
					claimed.setAux(rows[index], targets[index]);
				// Another object, as a shared copy would be: what was worked out from the function before names its old calls.
				if (rows.length != 0)
					result.functions[index] = IrFunction.ofOwnedBody(claimed);
				continue;
			}
			var made = rows.length == 0
				? SharedCalls.NONE : new SharedCalls(IrFunction.ofBody(body.withAuxes(rows, targets)),
				calls);
			if (kept != null) {
				if (!SharedCalls.same(kept, made))
					throw new compiler.core
						.InternalError('--check-reuse: the shared runtime calls kept for ${fn.name} differ from its body');
				made = kept;
			} else if (queries != null)
				made = queries.sharedCalls.keep(fn, made);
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
		return {program: result, helpers: [for (fn in added) fn.name]};
	}
}

/** A runtime call `IrSharedRuntimeCalls` sends through a helper: the runtime function and the id of its function type. */
typedef SharedCall = {
	final name:String;
	final signature:Int;
}

/** A function's form with its runtime calls through helpers, and those calls; `NONE` for a function that makes none. */
@:nullSafety(Strict)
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
				name:name, signature:compiler.ir.IrTypeIds.id(table.typeAt(input.int()))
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
		return a == b || a != null && b != null && compiler.ir.codec.IrFunctionStateEquality.same(a, b);
	}
}
