package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageMemos.IrStageQueries;

/**
 * The driver of the per-function stages (`IrFunctionPass`), on the session's query database or, in a compile that keeps no
 * session, without it (docs/design/QUERY_ENGINE.md, the stage driver).
 */
class IrFunctionStages {
	/** An assembly stage that runs the pass `make` gives, on the assembly's functions; `done` reads the pass after the run. */
	public static function stage(name:String, @:escaping make:(IrAssembly, IrPipelineContext) -> IrFunctionPass,
			?done:(IrAssembly, IrFunctionPass) -> Void):compiler.ir.pipeline.IrStage.IrAssemblyStage {
		return new compiler.ir.pipeline.IrStage.IrAssemblyStage(name, (assembly, context) -> {
			var pass = make(assembly, context);
			assembly.functions = run(name, pass, assembly.functions, context.stageMemos,
				context.passScratch.bodyBuilder);
			if (done != null)
				done(assembly, pass);
			return assembly;
		}).memoized();
	}

	/**
	 * A stage of the program the target lowers (`IrPipeline.target`) that runs the pass `make` gives, on its functions; `done` reads
	 * the pass after the run and gives the stage's program.
	 */
	public static function programStage(name:String,
			@:escaping make:(IrProgram, IrPipelineContext) -> IrFunctionPass,
			?done:(IrProgram, IrFunctionPass) -> IrProgram):compiler.ir.pipeline.IrStage {
		return new compiler.ir.pipeline.IrStage(name, (program, context) -> {
			var pass = make(program, context);
			program.functions = run(name, pass, program.functions, context.stageMemos, context.passScratch.bodyBuilder);
			return done != null ? done(program, pass) : program;
		}).memoized();
	}

	/** `pass` on `functions` without a memo: every function is summarized and rewritten. */
	public static function apply(name:String, pass:IrFunctionPass, functions:Array<IrFunction>):Array<IrFunction>
		return run(name, pass, functions, null);

	/**
	 * `pass` on `functions`. With `memos`, each function is a key of the stage's kind (`IrStageQueries`), by its name's number
	 * (`IrSymbol.functionKey`):
	 * one whose memo was made from the same function object and whose facts are unchanged is not read, and its memo's summary,
	 * output and helper requests are this build's. What a stage makes is frozen, as the stages after it edit copies; what its
	 * `finish` adds besides the rewrites, which it makes every build, is last build's when made the same. With
	 * `--check-reuse` (`IrStageMemos.checks`) each reused memo is computed again and compared. A stage that runs once per part of
	 * the program (an element type) names the `part`: its runs share the stage's kind, each with keys of its own.
	 */
	static inline final PARALLEL_MIN_FUNCTIONS = 64;

	public static function irThreads():Int {
		var configured = Sys.getEnv("HAXEON_IR_THREADS");
		if (configured != null && configured.length > 0) {
			var parsed = Std.parseInt(configured);
			if (parsed != null && parsed >= 1)
				return parsed;
		}
		return 4;
	}

	static function runCold(name:String, pass:IrFunctionPass, functions:Array<IrFunction>,
			part:Null<String>):Array<IrFunction> {
		var count = functions.length;
		var summaries:Array<Int> = [];
		summaries.resize(count);
		var facts = new IrStageFacts();
		facts.run(null, partName(name, part), pass);
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? irThreads() : 1;
		if (threads > 1 && pass.parallelSummarize())
			compiler.core.Parallel.forEachWith(count, threads, () -> 0,
				(index, _) -> summaries[index] = pass.summarize(functions[index]));
		else
			for (index in 0...count)
				summaries[index] = pass.summarize(functions[index]);
		var names = new IrFunctionIndex(name, functions);
		pass.prepare(functions, summaries, names);
		if (threads > 1 && pass.parallel()) {
			names.materialize();
			var outputs = functions.copy();
			var requests:Array<Null<Array<IrFunctionPass.IrStageRequest>>> = [];
			requests.resize(count);
			compiler.core.Parallel.forEachWith(count, threads, () -> new IrFactReader(pass, null, null),
				(index, reader) -> {
					var fn = functions[index];
					reader.begin(true);
					outputs[index] = pass.transform(fn, summaries[index], reader);
					requests[index] = reader.requests();
				});
			var changed = false;
			for (index in 0...count) {
				if (outputs[index] != functions[index])
					changed = true;
				var asked = requests[index];
				if (asked != null)
					for (request in asked)
						pass.request(request.kind, request.type, request.name);
			}
			return pass.finish(changed ? outputs : functions);
		}
		var reader = new IrFactReader(pass, facts, null),
			output:Null<Array<IrFunction>> = null;
		for (index in 0...count) {
			var fn = functions[index];
			reader.begin(false);
			var next = pass.transform(fn, summaries[index], reader);
			if (output != null)
				output[index] = next;
			else if (next != fn) {
				output = functions.copy();
				output[index] = next;
			}
		}
		return pass.finish(output == null ? functions : output);
	}

	public static function run(name:String, pass:IrFunctionPass, functions:Array<IrFunction>,
			memos:Null<IrStageMemos>, ?builder:compiler.ir.model.IrBodyBuilder, ?part:String):Array<IrFunction> {
		if (memos == null)
			return runCold(name, pass, functions, part);
		var count = functions.length;
		var database = memos.database,
			stage = memos.stage(name),
			kind = stage.functions,
			checks = memos.checks,
			partKeys = part == null ? null : stage.part(part),
			shared = !memos.columnsTaken,
			slots:Array<Int> = shared ? memos.runSlots : [],
			summaries:Array<Int> = shared ? memos.runSummaries : [];
		memos.columnsTaken = true;
		var facts = memos.stageFacts, space = facts.run(database, partName(name, part), pass);
		slots.resize(count);
		summaries.resize(count);
		kind.reserve(count, partKeys == null ? IrSymbol.functionKeysGiven() : 0);
		// The slot of each function, its complement for one whose memo was not made from it: the second loop then reads nothing
		// of a function it takes as held.
		var readSummaries = stage.hasSummaries || checks;
		for (index in 0...count) {
			var fn = functions[index],
				key = fn.symbol.functionKey(),
				slot = kind.slotFor(part == null || partKeys == null ? key : stage.partKey(part, partKeys, key));
			if (stage.madeFrom(slot, fn.version)) {
				slots[index] = slot;
				summaries[index] = readSummaries ? stage.keptSummary(slot, fn, pass, checks, name) : 0;
			} else {
				slots[index] = ~slot;
				summaries[index] = pass.summarize(fn);
			}
		}
		var names = new IrFunctionIndex(name, functions, shared ? memos.functions : null);
		pass.prepare(functions, summaries, names);
		// A held key whose memo was verified in the stage's last run and read no fact that changed since is taken without verifying
		// it: the run brings the facts its memos read up to date first, and marks the readers of those that changed.
		var anyMarked = facts.markReaders(database, space, stage.visits);
		var reader:Null<IrFactReader> = null,
			output:Null<Array<IrFunction>> = null,
			since = IrFunction.versionsGiven(),
			previous = facts.previousRun(space),
			run = facts.runOf(space),
			fastVisits = !anyMarked && !stage.visits.hasAlwaysVisited && previous != 0 && !checks,
			hasRequests = stage.hasRequests;
		function copyOutput():Array<IrFunction> {
			if (!shared)
				return functions.copy();
			var buffer = functions == memos.runOutputsA ? memos.runOutputsB : memos.runOutputsA;
			buffer.truncate(0);
			for (i in 0...count)
				buffer.push(functions[i]);
			return buffer;
		}
		for (index in 0...count) {
			var slot = slots[index], same = slot >= 0;
			if (fastVisits) {
				if (same && kind.verifiedIn(slot) == previous) {
					kind.hold(database, slot);
					var kept = kind.value(slot);
					if (kept != functions[index]) {
						if (output == null)
							output = copyOutput();
						output[index] = kept;
					} else if (output != null)
						output[index] = kept;
					if (hasRequests)
						stage.replay(slot, pass);
					continue;
				} else if (!same || !kind.current(database, slot))
					same = false;
			} else {
				if (same && previous != 0 && kind.verifiedIn(slot) == previous && stage.visits.unchanged(slot, run))
					kind.hold(database, slot);
				else if (!same || !kind.current(database, slot))
					same = false;
			}
			if (same) {
				var kept = kind.value(slot);
				if (kept != functions[index]) {
					if (output == null)
						output = copyOutput();
					output[index] = kept;
				} else if (output != null)
					output[index] = kept;
				if (hasRequests)
					stage.replay(slot, pass);
				if (checks) {
					if (reader == null)
						reader = new IrFactReader(pass, facts, database);
					check(name, pass, reader, stage, slot, functions[index], summaries[index], database);
				}
				continue;
			}
			var fn = functions[index], made = slot >= 0;
			if (!made)
				slot = ~slot;
			if (reader == null)
				reader = new IrFactReader(pass, facts, database);
			kind.begin(database, slot);
			reader.begin(false);
			var rewritten = pass.transform(fn, summaries[index], reader);
			memos.rewrote();
			if (rewritten != fn)
				rewritten.freeze(builder);
			// Only what the stage makes again of the same input is compared with what it made before: of another input it is all
			// but never the same.
			var outFn = made ? kind.end(database, slot, rewritten) : kind.endChanged(database, slot, rewritten);
			if (outFn != fn) {
				if (output == null)
					output = copyOutput();
				output[index] = outFn;
			} else if (output != null)
				output[index] = outFn;
			stage.made(slot, fn.version, summaries[index], reader.requests());
			stage.visits.readersOf(slot, facts);
		}
		if (shared)
			memos.columnsTaken = false;
		var baseline = output ?? functions,
			result = pass.finish(baseline);
		// What `finish` added (the helpers the rewrites asked for) is last build's when made the same. What the rewrites made is told
		// apart by identity, not by place: `finish` may drop functions, which moves the rest.
		if (IrFunction.versionsGiven() > since) {
			var added:Null<IrStageQueries> = null;
			for (index in 0...result.length) {
				var fn = result[index];
				// Compared by place first, so a function the stage handed on is not read.
				if ((index >= count || baseline[index] != fn) && fn.version > since && !stage.keeps(partKeys, fn)) {
					if (added == null)
						added = memos.sharedStage(ADDED, true);
					result[index] = added.settle(database, partName(name, part), fn, builder);
				}
			}
		}
		return result;
	}

	/**
	 * The kinds of the functions the stages derive (`derived`) and of those their `finish` adds: one each, every stage a part of it,
	 * as a stage derives or adds a few functions where it rewrites them all.
	 */
	static inline final DERIVED = "ir-derived";

	/** The kinds the stages share (`derived`, the functions a stage's `finish` adds). */
	public static function sharedStages():Array<compiler.ir.reuse.IrStageMemos.IrSharedStage>
		return [{name: DERIVED, settles: false}, {name: ADDED, settles: true}];

	static inline final ADDED = "ir-added";

	/** The input of a function `derived` makes from nothing but its name, such as a helper its name describes. */
	public static inline final FROM_NAME = IrStageQueries.FROM_NAME;

	/**
	 * A function `stage` makes besides the functions' own forms, named `name`: a specialization or a rewrite of the function of
	 * version `input` (`IrFunction.version`; `make` returns that function to keep it), or a helper made from its name alone
	 * (`FROM_NAME`). With `memos`, last build's when it was made from the same input and the facts it read are unchanged (its requests are asked for again); else `make` makes it with
	 * a reader that records what it reads and asks for, of the facts of `pass`'s run (`IrStageFacts.run`, which the caller starts),
	 * and frozen. Call it while the stage runs, after `prepare`; `part` as `run`'s.
	 */
	public static function derived(stage:String, name:String, pass:IrFunctionPass, input:Int,
			memos:Null<IrStageMemos>, builder:Null<compiler.ir.model.IrBodyBuilder>,
			make:IrFactReader->IrFunction, ?part:String):IrFunction {
		if (memos == null) {
			var reader = new IrFactReader(pass, null, null);
			reader.begin(false);
			return make(reader);
		}
		var database = memos.database,
			queries = memos.sharedStage(DERIVED, false),
			kind = queries.functions,
			slot = kind.slotFor(queries.sharedKey(partName(stage, part), IrSymbol.of(name).functionKey()));
		var same = queries.madeFrom(slot, input);
		if (same && kind.current(database, slot)) {
			var kept = kind.value(slot);
			queries.replay(slot, pass);
			if (memos.checks) {
				var reader = new IrFactReader(pass, memos.stageFacts, database);
				kind.begin(database, slot);
				reader.begin(true);
				var now = make(reader);
				kind.cancel(database, slot);
				if (!IrFunctionStateEquality.same(now, kept)
					|| !IrFunctionPass.IrStageRequest.same(reader.requests(), queries.asked(slot)))
					throw new InternalError('--check-reuse: stage $stage reused $name, which differs from what it makes now');
			}
			return kept;
		}
		var reader = new IrFactReader(pass, memos.stageFacts, database);
		kind.begin(database, slot);
		reader.begin(false);
		var made = make(reader);
		memos.rewrote();
		// What the memo keeps is frozen, so the stages after this one edit copies.
		if (made.version != input) {
			made.encodedBody();
			made.freezeBody(builder);
		}
		var kept = same ? kind.end(database, slot, made) : kind.endChanged(database, slot, made);
		queries.made(slot, input, 0, reader.requests());
		return kept;
	}

	/** The name of `stage`'s run on `part`, when it runs per part. */
	static inline function partName(stage:String, part:Null<String>):String
		return part == null ? stage : stage + ":" + part;

	/** `--check-reuse`: the memo in `slot`, reused for `fn`, is what the stage makes of it now. */
	static function check(name:String, pass:IrFunctionPass, reader:IrFactReader, stage:IrStageQueries, slot:Int,
			fn:IrFunction, summary:Int, database:compiler.query.QueryDatabase):Void {
		var kind = stage.functions;
		kind.begin(database, slot);
		reader.begin(true);
		var made = pass.transform(fn, summary, reader);
		kind.cancel(database, slot);
		if (!IrFunctionStateEquality.same(made, kind.value(slot)))
			throw new InternalError('--check-reuse: stage $name reused what it made of ${fn.name}, which differs from what it makes now');
		if (!IrFunctionPass.IrStageRequest.same(reader.requests(), stage.asked(slot)))
			throw new InternalError('--check-reuse: stage $name reused the helper requests of ${fn.name}, which differ from what it asks for now');
	}
}
