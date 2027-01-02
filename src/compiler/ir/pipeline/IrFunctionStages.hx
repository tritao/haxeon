package compiler.ir.pipeline;

import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrFunctionList;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageQueries;
import compiler.ir.reuse.IrWalkTables;
import compiler.query.NarrowColumn;

/**
 * Impact bitmask carried on `IrStageChanges` (`ProgramChange`) summarizing which whole-program
 * pass families a change can affect. Defaults to `ALL` on cold, structural, unknown, or
 * table-changing runs so pass skipping is strictly opt-in and sound.
 */
enum abstract IrChangeImpact(Int) from Int to Int {
	var NONE = 0;

	/** Program declaration tables (objects, enums, interfaces, statics, natives, cNatives) changed. */
	var TABLES = 1 << 0;

	/** A dirty function's signature or declaration metadata changed. */
	var SIGNATURES = 1 << 1;

	/** A dirty function uses enum ops/types or may affect inline enum lowering/eligibility/escapes. */
	var INLINE_ENUMS = 1 << 2;

	/** A dirty function uses closure opcodes or function-typed values. */
	var CLOSURES = 1 << 3;

	/** A dirty function uses array opcodes/factory or value-array types. */
	var VALUE_ARRAYS = 1 << 4;

	/** A dirty function performs interface/virtual/method dispatch or dynamic casts. */
	var INTERFACE_DISPATCH = 1 << 5;

	/** A dirty function writes fields or mentions nullable scalar storage. */
	var NULLABLE_FIELDS = 1 << 6;

	/** A dirty function references generic-owner erased ops, type tests, or method references. */
	var GENERIC_OWNERS = 1 << 7;

	/** Conservative mask covering every impact domain. */
	var ALL = TABLES | SIGNATURES | INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH
		| NULLABLE_FIELDS | GENERIC_OWNERS;

	/** Conservative mask covering every non-table impact domain (all body/signature passes). */
	public static inline final ALL_BODY = SIGNATURES | INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH
		| NULLABLE_FIELDS | GENERIC_OWNERS;

	public static inline function has(mask:Int, bits:Int):Bool
		return (mask & bits) != 0;

	public static inline function intersects(mask:Int, bits:Int):Bool
		return (mask & bits) != 0;

	/**
	 * Computes the conservative impact bitmask for a single changed function pair `(oldFn, newFn)`.
	 * Returns `ALL_BODY` if the declaration/signature changed, otherwise inspects only the
	 * opcodes, symbol names, and value types of `oldFn` and `newFn` (O(body) for one dirty function,
	 * never O(program)).
	 */
	public static function ofFunctionPair(oldFn:IrFunction, newFn:IrFunction):Int {
		if (!compiler.ir.reuse.IrWalkTables.sameDeclaration(oldFn, newFn))
			return ALL_BODY;
		return scanFunction(oldFn) | scanFunction(newFn);
	}

	static function scanFunction(fn:IrFunction):Int {
		var mask = NONE;
		var bodyBits = ALL_BODY & ~SIGNATURES;
		for (arg in fn.arguments)
			mask |= typeImpact(arg.type);
		mask |= typeImpact(fn.result);
		if ((mask & bodyBits) == bodyBits)
			return mask;
		var body = fn.encodedBody();
		var valueLimit = body.valueLimit();
		for (v in 0...valueLimit) {
			var id:compiler.ir.IrValueId = cast v;
			if (body.hasValue(id)) {
				mask |= typeImpact(body.valueType(id));
				if ((mask & bodyBits) == bodyBits)
					return mask;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case MakeEnum, EnumIndex, EnumField:
						mask |= INLINE_ENUMS;
					case StaticClosure, InstanceClosure:
						mask |= CLOSURES | GENERIC_OWNERS;
					case CallClosure:
						mask |= CLOSURES;
					case NewArray, ArrayGet, ArraySet, ArraySize, IteratorNew, IteratorHasNext, IteratorNext:
						mask |= VALUE_ARRAYS;
					case MethodCall, ToVirtual, Upcast, ExactCast, ClassId, ExactTypeTest:
						mask |= INTERFACE_DISPATCH;
					case FieldSet:
						mask |= NULLABLE_FIELDS;
					case StructureGet:
						mask |= INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH;
					case StructureSet:
						mask |= INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH | NULLABLE_FIELDS;
					case ToDyn, SafeCast, TypeValue, TypeDescriptor:
						mask |= INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH;
					case Call:
						var sym = body.symbol(row).name;
						if (compiler.semantic.GeneratedNames.isErasedOperation(sym)
							|| sym.startsWith(compiler.ir.passes.objects.IrGenericOwnerErasure.TYPE_TEST_PREFIX))
							mask |= GENERIC_OWNERS;
						if (compiler.ir.passes.objects.IrInterfaceDispatch.isEntry(sym))
							mask |= INTERFACE_DISPATCH;
					default:
				}
				if ((mask & bodyBits) == bodyBits)
					return mask;
				row = body.nextRow(row);
			}
		}
		return mask;
	}

	static function typeImpact(type:compiler.ir.Ir.IrType):Int
		return switch type {
			case Enum(_), EnumTag(_): INLINE_ENUMS;
			case Function(_, _): CLOSURES;
			case Array(_): VALUE_ARRAYS;
			case Virtual(_): INTERFACE_DISPATCH;
			case Dyn: INLINE_ENUMS | CLOSURES | VALUE_ARRAYS | INTERFACE_DISPATCH;
			case Nullable(inner): typeImpact(inner);
			default: NONE;
		};
}

/**
 * End-to-end change summary flowing continuously from the frontend through `IrPipeline.assembly`,
 * `IrPipeline.target`, and into the backend (`docs/design/COMPILER_FOUNDATIONS.md`, Gap 1).
 * Grows directly out of `IrStageChanges` so every stage speaks one change format.
 */
typedef ProgramChange = IrStageChanges;

/**
 * Where a stage list's functions come from, for the next per-function run: the run that produced them (`producer`), a per-function
 * run whose `finish` keeps the places of its functions (`IrFunctionPass.keepsPlaces`) or the start of the assembly
 * (`IrStageMemos.startBuild`), and, when it knows them, the positions that changed since its run of last build (`previous`). A
 * consumer whose last input was that run's output (`IrStageRunState.received`) then compares those positions alone and what was
 * appended from `prefix` on: the others hold the same function as its last input. When functions were added or removed,
 * `previousPositions` maps each current index to its index in `previous` (or `-1` if newly inserted), so consumers can splice
 * their cached state without dropping the memoized fast path. `tablesUnchanged` records whether the program's declaration tables
 * match the last build.
 */
class IrStageChanges {
	/** The producer's run (`IrStageRun.number`) of last build whose output `current` is told against; 0 when none. */
	public var previous = 0;

	/** The run whose output the functions are, which a consumer records as received; 0 when none. */
	public var producer = 0;

	/** The positions before `prefix` that changed (or were inserted) since the producer's `previous` run, in order; null when not known. */
	public var current:Null<Array<Int>> = null;

	/**
	 * When the function list length/order changed since `previous`, maps each current index `< prefix` to its previous index
	 * (or `-1` for an added function); null when the list kept the same length and indices.
	 */
	public var previousPositions:Null<Array<Int>> = null;

	/** Whether all program declaration tables match the previous build at this pipeline boundary. */
	public var tablesUnchanged = false;

	/** Conservative `IrChangeImpact` bitmask summarizing which whole-program pass families this change can affect. */
	public var impact:Int = IrChangeImpact.ALL;

	/** The producer's input length. Its finish may have appended helpers after this prefix. */
	public var prefix = 0;

	public function new() {}

	public function clear():Void {
		previous = 0;
		producer = 0;
		current = null;
		previousPositions = null;
		impact = IrChangeImpact.ALL;
	}

	/** The functions are the output of run `producer`, which changed `current` since its run `previous`. */
	public function produced(producer:Int, previous:Int, current:Null<Array<Int>>, prefix:Int):Void {
		this.producer = producer;
		this.previous = previous;
		this.current = current;
		this.previousPositions = null;
		this.prefix = prefix;
		if (previous == 0 || current == null)
			this.impact = IrChangeImpact.ALL;
		else if (tablesUnchanged && current.length == 0)
			this.impact = IrChangeImpact.NONE;
	}

	/**
	 * Calls `produced(...)` while preserving the current `impact` bitmask when `previous != 0` and
	 * `current` is non-empty. Keeps `ALL` when a cache has no prior sent run (`previous == 0`).
	 */
	public inline function producedKeepingImpact(producer:Int, previous:Int, current:Null<Array<Int>>,
			prefix:Int):Void {
		var saved = impact;
		produced(producer, previous, current, prefix);
		if (previous != 0 && current != null && current.length > 0)
			impact = saved;
	}

	/**
	 * Whether declaration tables are unchanged, the function list kept the same layout with a known
	 * dirty list (`previous != 0 && current != null && previousPositions == null`), and `impact`
	 * does not intersect `mask` (`TABLES | SIGNATURES` is always included).
	 */
	public inline function unchangedFor(mask:Int):Bool
		return tablesUnchanged && previous != 0 && current != null && previousPositions == null
			&& !IrChangeImpact.intersects(impact, IrChangeImpact.TABLES | IrChangeImpact.SIGNATURES | mask);

	/**
	 * Same as `unchangedFor(mask)`, plus checks that this change is against a cache's `received`
	 * run with matching `prefix` and `functionsLength`.
	 */
	public inline function unchangedForCache(mask:Int, cacheReceived:Int, cacheLength:Int,
			functionsLength:Int):Bool
		return unchangedFor(mask) && previous == cacheReceived && prefix == functionsLength
			&& cacheLength == functionsLength;

	/** Copies the `current` dirty function references from `functions` into `prevIn` (and optionally `out`). */
	public inline function overlayDirty(functions:Array<IrFunction>, prevIn:Array<IrFunction>,
			?out:Array<IrFunction>):Void {
		var dirty = current;
		if (dirty != null)
			for (i in dirty) {
				var fn = functions[i];
				prevIn[i] = fn;
				if (out != null)
					out[i] = fn;
			}
	}

	/** The functions are the output of run `producer` with structural insertions/removals mapped by `previousPositions`. */
	public function producedStructural(producer:Int, previous:Int, current:Null<Array<Int>>,
			previousPositions:Null<Array<Int>>, prefix:Int):Void {
		this.producer = producer;
		this.previous = previous;
		this.current = current;
		this.previousPositions = previousPositions;
		this.prefix = prefix;
		this.impact = IrChangeImpact.ALL;
	}

	/**
	 * Computes exact `ProgramChange` (either same-length or structural) by comparing `curOut` against `prevOut` from run
	 * `previous`. Allows stages that fell back to a non-incremental path (or pruned functions) to restore continuous
	 * `ProgramChange` propagation for every downstream IR stage and backend consumer.
	 */
	public function diffOutputs(producer:Int, previous:Int, prevOut:Array<IrFunction>, curOut:Array<IrFunction>,
			fallbackPrefix:Int):Void
		diff(producer, previous, prevOut.length, index -> prevOut[index], from -> {
			var index = from, count = curOut.length;
			while (index < count && curOut[index] == prevOut[index])
				index++;
			index < count ? index : -1;
		}, curOut, fallbackPrefix);

	/** `diffOutputs`, against a list a stage kept (`IrStageRunState`). */
	public function diffOutputList(producer:Int, previous:Int, prevOut:IrFunctionList, curOut:Array<IrFunction>,
			fallbackPrefix:Int):Void
		diff(producer, previous, prevOut.length, index -> prevOut.at(index),
			from -> prevOut.nextDifference(curOut, from),
			curOut, fallbackPrefix);

	/** `differs` gives the first place from one on where the two outputs, of one length, differ, or -1. */
	function diff(producer:Int, previous:Int, prevLen:Int, prevAt:(Int) -> IrFunction, differs:(Int) -> Int,
			curOut:Array<IrFunction>, fallbackPrefix:Int):Void {
		if (previous == 0) {
			produced(producer, 0, null, fallbackPrefix);
			return;
		}
		var curLen = curOut.length;
		if (curLen == prevLen) {
			var sameKeys = true, dirty:Array<Int> = [];
			var i = differs(0);
			while (i >= 0) {
				if (curOut[i].symbol.functionKey() != prevAt(i).symbol.functionKey()) {
					sameKeys = false;
					break;
				}
				dirty.push(i);
				i = differs(i + 1);
			}
			if (sameKeys) {
				produced(producer, previous, dirty, curLen);
				return;
			}
		}
		var prevByKey = new Map<Int, Int>();
		for (i in 0...prevLen) {
			var key = prevAt(i).symbol.functionKey();
			if (prevByKey.exists(key)) {
				produced(producer, 0, null, fallbackPrefix);
				return;
			}
			prevByKey.set(key, i);
		}
		var prevPos:Array<Int> = [], dirty:Array<Int> = [];
		prevPos.resize(curLen);
		for (i in 0...curLen) {
			var cur = curOut[i], old = prevByKey.get(cur.symbol.functionKey());
			if (old == null) {
				prevPos[i] = -1;
				dirty.push(i);
			} else {
				prevPos[i] = old;
				if (cur != prevAt(old))
					dirty.push(i);
			}
		}
		producedStructural(producer, previous, dirty, prevPos, curLen);
	}

	/** A walk over the current output can use the producer's changes too. Its run must cover
	 * the whole list, including any helpers appended beyond the unchanged prefix. */
	public function outputRun(length:Int):IrStageRun {
		var places = current;
		if (previous == 0 || places == null || previousPositions != null)
			return new IrStageRun(producer, 0, null);
		if (prefix >= length && (places.length == 0 || places[places.length - 1] < length))
			return new IrStageRun(producer, previous, places);
		var all:Array<Int> = [];
		for (place in places) {
			if (place >= prefix || place >= length)
				break;
			all.push(place);
		}
		for (place in prefix...length)
			all.push(place);
		return new IrStageRun(producer, previous, all);
	}

	/** After a stage that may have changed the functions from `place` on: those are compared. */
	public function keepBefore(place:Int):Void
		if (place < prefix)
			prefix = place;

	/**
	 * The functions are still the producer's, but what changed in them since its `previous` run is not known: a consumer compares
	 * them all and still records the producer, so the next build can tell its changes again.
	 */
	public function forget():Void {
		previous = 0;
		current = null;
		previousPositions = null;
		impact = IrChangeImpact.ALL;
	}

	/**
	 * After a stage that set `places` of the functions it was given to `made` and appended the rest from `start` on, when `last` is
	 * what it set the build before (`IrStageOverlay`): a place either build set differently changed too. `places` is null when the
	 * stage cannot vouch for what it set (it made those functions this build, and the stage list may settle them after it).
	 */
	public function overlaid(last:Null<IrStageOverlay>, places:Null<Array<Int>>, made:Null<Array<IrFunction>>,
			start:Int):Void {
		keepBefore(start);
		var given = current;
		if (given == null || previous == 0 || previousPositions != null) {
			if (previousPositions != null)
				forget();
			return;
		}
		var lastPlaces = last == null ? null : last.places, lastMade = last == null ? null : last.made;
		if (last == null || last.received != previous || places == null || made == null || lastPlaces == null
			|| lastMade == null) {
			forget();
			return;
		}
		if (lastPlaces == places && lastMade == made)
			return;
		var before = new Map<Int, IrFunction>(), now = new Map<Int, IrFunction>(), extra:Array<Int> = [];
		for (i in 0...lastPlaces.length)
			if (lastPlaces[i] >= 0 && lastPlaces[i] < prefix)
				before.set(lastPlaces[i], lastMade[i]);
		for (i in 0...places.length) {
			var place = places[i];
			if (place < 0 || place >= prefix)
				continue;
			now.set(place, made[i]);
			if (before.get(place) != made[i])
				extra.push(place);
		}
		for (place in before.keys())
			if (!now.exists(place))
				extra.push(place);
		if (extra.length == 0)
			return;
		var merged = given.concat(extra);
		merged.sort((a, b) -> a - b);
		var unique:Array<Int> = [];
		for (place in merged)
			if (unique.length == 0 || unique[unique.length - 1] != place)
				unique.push(place);
		current = unique;
	}
}

/**
 * What a stage that sets some of the functions it is given in place set last build (`IrStageChanges.overlaid`), kept by the stage
 * memos (`IrStageMemos.stageOverlays`).
 */
class IrStageOverlay {
	/** The producer (`IrStageChanges.producer`) of the functions the stage was given. */
	public final received:Int;

	/** The places the stage set, before the functions it appended; null when it does not vouch for what it set. */
	public final places:Null<Array<Int>>;

	/** What it set at each of `places`. */
	public final made:Null<Array<IrFunction>>;

	public function new(received:Int, places:Null<Array<Int>>, made:Null<Array<IrFunction>>) {
		this.received = received;
		this.places = places;
		this.made = made;
	}
}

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
			var after = done;
			if (after != null)
				after(assembly, pass);
			return assembly;
		}).withPass(make, done).memoized();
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
			var after = done;
			return after != null ? after(program, pass) : program;
		}).withPass(make, done).memoized();
	}

	/** Copies `src` with `extra` slots of trailing capacity so single-element warm insertions avoid 2x array doubling. */
	public static function copyWithHeadroom<T>(src:Array<T>, extra:Int = 16):Array<T> {
		var out:Array<T> = [];
		out.reserve(src.length + extra);
		for (item in src)
			out.push(item);
		return out;
	}

	/** Copies `src[0...count]` with `extra` slots of trailing capacity. */
	public static function sliceWithHeadroom<T>(src:Array<T>, count:Int, extra:Int = 16):Array<T> {
		var out:Array<T> = [];
		out.reserve(count + extra);
		for (i in 0...count)
			out.push(src[i]);
		return out;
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
	public static inline final PARALLEL_MIN_FUNCTIONS = 600;
	static inline final PARALLEL_MEMOIZED_MIN_FUNCTIONS = 600;

	public static function irThreads():Int
		return compiler.core.Parallel.configuredThreads("HAXEON_IR_THREADS");

	static function runCold(name:String, pass:IrFunctionPass, functions:Array<IrFunction>,
			part:Null<String>):Array<IrFunction> {
		var count = functions.length, opcodes = pass.rewrites();
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? irThreads() : 1;
		var hasSummary = pass.hasSummary();
		var summaries:Array<Int> = [];
		if (hasSummary) {
			summaries.resize(count);
			if (threads > 1 && pass.parallelSummarize())
				compiler.core.Parallel.forEachWith(count, threads, () -> 0,
					(index, _) -> summaries[index] = rewritten(functions[index], opcodes)
					? pass.summarize(functions[index]) : 0);
			else
				for (index in 0...count)
					summaries[index] = rewritten(functions[index], opcodes) ? pass.summarize(functions[index]) : 0;
		}
		var names = new IrFunctionIndex(name, functions);
		pass.prepare(functions, summaries, names);
		if (threads > 1 && pass.parallel()) {
			if (pass.usesParallelIndex())
				names.materialize();
			pass.prepareParallel();
			var outputs = functions.copy();
			var makesRequests = pass.makesRequests();
			var requests:Null<Array<Null<Array<IrFunctionPass.IrStageRequest>>>> = makesRequests ? [] : null;
			if (requests != null)
				requests.resize(count);
			compiler.core.Parallel.forEachWith(count, threads, () -> new IrFactReader(pass, null, null),
				(index, reader) -> {
					var fn = functions[index];
					if (!rewritten(fn, opcodes))
						return;
					reader.begin(true);
					outputs[index] = pass.transform(fn, hasSummary ? summaries[index] : 0, reader);
					var asked = requests;
					if (asked != null)
						asked[index] = reader.requests();
				});
			var changed = false;
			for (index in 0...count) {
				if (outputs[index] != functions[index])
					changed = true;
				if (requests != null) {
					var asked = requests[index];
					if (asked != null)
						for (request in asked)
							pass.request(request.kind, request.type, request.name);
				}
			}
			return changed ? finished(pass, outputs, true) : finished(pass, functions, false);
		}
		var facts = new IrStageFacts();
		facts.run(null, partName(name, part), pass);
		var reader = new IrFactReader(pass, facts, null),
			output:Null<Array<IrFunction>> = null;
		for (index in 0...count) {
			var fn = functions[index];
			if (!rewritten(fn, opcodes))
				continue;
			reader.begin(false);
			var next = pass.transform(fn, hasSummary ? summaries[index] : 0, reader);
			if (output != null)
				output[index] = next;
			else if (next != fn) {
				output = functions.copy();
				output[index] = next;
			}
		}
		return output == null ? finished(pass, functions, false) : finished(pass, output, true);
	}

	/**
	 * `pass`'s `finish` of `functions` outside a session: what a pass that only appends (`IrFunctionPass.finishAppends`) adds goes onto
	 * `functions` itself when the run `owns` them, as the copy it wrote of its input.
	 */
	static function finished(pass:IrFunctionPass, functions:Array<IrFunction>, owns:Bool):Array<IrFunction> {
		if (!owns || !pass.finishAppends())
			return pass.finish(functions);
		for (fn in pass.finishAppended(functions, null))
			functions.push(fn);
		return functions;
	}

	/**
	 * Runs a cold (`stageMemos == null`) window of a leader `IrFunctionPass` followed by zero or more no-prepare
	 * parallel follower passes in a single per-function loop, optionally pre-summarizing the next pass in the same
	 * loop so the following window skips its `summarize` sweep and thread barrier.
	 */
	public static function runColdWindow(leaderName:String, leader:IrFunctionPass,
			followers:Array<IrFunctionPass>, preSummarizeNext:Null<IrFunctionPass>,
			precomputedSummaries:Null<Array<Int>>, functions:Array<IrFunction>,
			?onLeaderDone:(Array<IrFunction>) -> Void,
			?onFollowerDone:Array<Null<(Array<IrFunction>) -> Void>>):{
				functions:Array<IrFunction>,
				nextSummaries:Null<Array<Int>>
			} {
		var followerCount = followers.length;
		if (followerCount == 0 && preSummarizeNext == null && precomputedSummaries == null) {
			var result = runCold(leaderName, leader, functions, null);
			if (onLeaderDone != null)
				onLeaderDone(result);
			return {functions: result, nextSummaries: null};
		}
		var count = functions.length;
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? irThreads() : 1;
		var hasSummary = leader.hasSummary();
		var leaderOpcodes = leader.rewrites();
		var summaries:Array<Int>;
		if (precomputedSummaries != null) {
			summaries = precomputedSummaries;
		} else if (!hasSummary) {
			summaries = [];
		} else {
			summaries = [];
			summaries.resize(count);
			if (threads > 1 && leader.parallelSummarize())
				compiler.core.Parallel.forEachWith(count, threads, () -> 0,
					(index, _) -> summaries[index] = rewritten(functions[index], leaderOpcodes)
					? leader.summarize(functions[index]) : 0);
			else
				for (index in 0...count)
					summaries[index] = rewritten(functions[index], leaderOpcodes)
						? leader.summarize(functions[index]) : 0;
		}
		var names = new IrFunctionIndex(leaderName, functions);
		leader.prepare(functions, summaries, names);

		if (followerCount == 0 && preSummarizeNext == null) {
			// Pre-summarized standalone pass (no followers, no next pre-summarize).
			var result:Array<IrFunction>;
			if (threads > 1 && leader.parallel()) {
				if (leader.usesParallelIndex())
					names.materialize();
				leader.prepareParallel();
				var outputs = functions.copy();
				var makesRequests = leader.makesRequests();
				var requests:Null<Array<Null<Array<IrFunctionPass.IrStageRequest>>>> = makesRequests ? [] : null;
				if (requests != null)
					requests.resize(count);
				compiler.core.Parallel.forEachWith(count, threads, () -> new IrFactReader(leader, null, null),
					(index, reader) -> {
						var fn = functions[index];
						if (!rewritten(fn, leaderOpcodes))
							return;
						reader.begin(true);
						outputs[index] = leader.transform(fn, hasSummary ? summaries[index] : 0, reader);
						var asked = requests;
						if (asked != null)
							asked[index] = reader.requests();
					});
				var changed = false;
				for (index in 0...count) {
					if (outputs[index] != functions[index])
						changed = true;
					if (requests != null) {
						var asked = requests[index];
						if (asked != null)
							for (request in asked)
								leader.request(request.kind, request.type, request.name);
					}
				}
				result = changed ? finished(leader, outputs, true) : finished(leader, functions, false);
			} else {
				var facts = new IrStageFacts();
				facts.run(null, leaderName, leader);
				var reader = new IrFactReader(leader, facts, null),
					output:Null<Array<IrFunction>> = null;
				for (index in 0...count) {
					var fn = functions[index];
					if (!rewritten(fn, leaderOpcodes)) {
						if (output != null)
							output[index] = fn;
						continue;
					}
					reader.begin(false);
					var next = leader.transform(fn, hasSummary ? summaries[index] : 0, reader);
					if (output != null)
						output[index] = next;
					else if (next != fn) {
						output = functions.copy();
						output[index] = next;
					}
				}
				result = output == null ? finished(leader, functions, false) : finished(leader, output, true);
			}
			if (onLeaderDone != null)
				onLeaderDone(result);
			return {functions: result, nextSummaries: null};
		}

		// Fused window: run leader + followers (+ optional pre-summarize of next pass) in one sweep.
		var outputs = functions.copy();
		var leaderRequests:Null<Array<Null<Array<IrFunctionPass.IrStageRequest>>>> = leader.makesRequests() ? [] : null;
		if (leaderRequests != null)
			leaderRequests.resize(count);
		var followerHasSummary:Array<Bool> = [for (f in followers) f.hasSummary()];
		var followerOpcodes:Array<Null<Array<IrOpcode>>> = [for (f in followers) f.rewrites()];
		var nextOpcodes = preSummarizeNext != null ? preSummarizeNext.rewrites() : null;
		var followerRequests:Array<Null<Array<Null<Array<IrFunctionPass.IrStageRequest>>>>> = [for (f in followers)
			if (f.makesRequests()) {
				var r:Array<Null<Array<IrFunctionPass.IrStageRequest>>> = [];
				r.resize(count);
				r;
			} else null];
		var nextSummaries:Null<Array<Int>> = preSummarizeNext != null ? [] : null;
		if (nextSummaries != null)
			nextSummaries.resize(count);

		if (threads > 1 && leader.parallel()) {
			if (leader.usesParallelIndex())
				names.materialize();
			leader.prepareParallel();
			for (follower in followers)
				follower.prepareParallel();
			compiler.core.Parallel.forEachWith(count, threads, () -> new ColdWindowReaders(leader, followers),
				(index, readers) -> {
					var fn = functions[index];
					if (rewritten(fn, leaderOpcodes)) {
						var leaderReader = readers.leader;
						leaderReader.begin(true);
						fn = leader.transform(fn, hasSummary ? summaries[index] : 0, leaderReader);
						var asked = leaderRequests;
						if (asked != null)
							asked[index] = leaderReader.requests();
					}
					for (fIndex in 0...followerCount) {
						if (!rewritten(fn, followerOpcodes[fIndex]))
							continue;
						var follower = followers[fIndex];
						var fSummary = followerHasSummary[fIndex] ? follower.summarize(fn) : 0;
						var fReader = readers.followers[fIndex];
						fReader.begin(true);
						fn = follower.transform(fn, fSummary, fReader);
						var fReqs = followerRequests[fIndex];
						if (fReqs != null)
							fReqs[index] = fReader.requests();
					}
					outputs[index] = fn;
					var summarized = nextSummaries, next = preSummarizeNext;
					if (summarized != null && next != null)
						summarized[index] = rewritten(fn, nextOpcodes) ? next.summarize(fn) : 0;
				});
		} else {
			var readers = new ColdWindowReaders(leader, followers);
			for (index in 0...count) {
				var fn = functions[index];
				if (rewritten(fn, leaderOpcodes)) {
					var leaderReader = readers.leader;
					leaderReader.begin(true);
					fn = leader.transform(fn, hasSummary ? summaries[index] : 0, leaderReader);
					if (leaderRequests != null)
						leaderRequests[index] = leaderReader.requests();
				}
				for (fIndex in 0...followerCount) {
					if (!rewritten(fn, followerOpcodes[fIndex]))
						continue;
					var follower = followers[fIndex];
					var fSummary = followerHasSummary[fIndex] ? follower.summarize(fn) : 0;
					var fReader = readers.followers[fIndex];
					fReader.begin(true);
					fn = follower.transform(fn, fSummary, fReader);
					var fReqs = followerRequests[fIndex];
					if (fReqs != null)
						fReqs[index] = fReader.requests();
				}
				outputs[index] = fn;
				if (nextSummaries != null && preSummarizeNext != null)
					nextSummaries[index] = rewritten(fn, nextOpcodes) ? preSummarizeNext.summarize(fn) : 0;
			}
		}

		var changed = false;
		for (index in 0...count) {
			if (outputs[index] != functions[index])
				changed = true;
			if (leaderRequests != null) {
				var asked = leaderRequests[index];
				if (asked != null)
					for (request in asked)
						leader.request(request.kind, request.type, request.name);
			}
		}
		var current = changed ? finished(leader, outputs, true) : finished(leader, functions, false);
		if (onLeaderDone != null)
			onLeaderDone(current);

		for (fIndex in 0...followerCount) {
			var follower = followers[fIndex];
			var fReqs = followerRequests[fIndex];
			if (fReqs != null)
				for (index in 0...count) {
					var asked = fReqs[index];
					if (asked != null)
						for (request in asked)
							follower.request(request.kind, request.type, request.name);
				}
			if (current.length > count) {
				var tailReader = new IrFactReader(follower, null, null);
				var tailCopied = false;
				var fHasSum = followerHasSummary[fIndex];
				var fOpcodes = followerOpcodes[fIndex];
				for (index in count...current.length) {
					var fn = current[index];
					if (!rewritten(fn, fOpcodes))
						continue;
					var fSummary = fHasSum ? follower.summarize(fn) : 0;
					tailReader.begin(false);
					var next = follower.transform(fn, fSummary, tailReader);
					if (next != fn) {
						if (!tailCopied) {
							current = current.copy();
							tailCopied = true;
						}
						current[index] = next;
					}
				}
			}
			current = follower.finish(current);
			if (onFollowerDone != null) {
				var done = onFollowerDone[fIndex];
				if (done != null)
					done(current);
			}
		}

		if (preSummarizeNext != null && nextSummaries != null && current.length > count) {
			nextSummaries.resize(current.length);
			for (index in count...current.length)
				nextSummaries[index] = rewritten(current[index], nextOpcodes)
					? preSummarizeNext.summarize(current[index]) : 0;
		}

		return {functions: current, nextSummaries: nextSummaries};
	}

	public static function run(name:String, pass:IrFunctionPass, functions:Array<IrFunction>,
			memos:Null<IrStageMemos>, ?builder:compiler.ir.IrBodyBuilder, ?part:String,
			?changes:IrStageChanges):Array<IrFunction>
		return memos == null ? runCold(name, pass, functions, part) : runMemoized(name, pass, functions, memos, builder,
			part, changes);

	/** `run` on the session's database (`memos`). */
	static function runMemoized(name:String, pass:IrFunctionPass, functions:Array<IrFunction>, memos:IrStageMemos,
			builder:Null<compiler.ir.IrBodyBuilder>, part:Null<String>,
			changes:Null<IrStageChanges>):Array<IrFunction> {
		var count = functions.length, opcodes = pass.rewrites();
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
		var stageRev = database.revision;
		var hasSummary = pass.hasSummary(),
			hasPrepare = pass.hasPrepare(),
			previous = facts.previousRun(space),
			run = facts.runOf(space),
			since = IrFunction.versionsGiven();
		var skipEmpty = hasSummary && pass.skipsEmptySummary() && !checks;
		// Record a changed input even when its summary rules out a rewrite. This replaces any old reads
		// and helper requests, and a restart can reuse the summary without decoding the body.
		function keepInput(slot:Int, fn:IrFunction, summary:Int):Void {
			kind.begin(database, slot);
			kind.endChanged(database, slot, fn);
			stage.made(slot, fn.version, summary, null);
			stage.visits.readersOf(slot, facts);
		}
		var copies = 0;
		function copyFrom(source:Array<IrFunction>):Array<IrFunction> {
			// Only a run on the chain's functions writes a buffer (`IrStageMemos.runChain`): a run on a selection of them would write the
			// one the program holds.
			if (!shared || functions != memos.runChain) {
				copies += source.length;
				return source.copy();
			}
			copies += count;
			var buffer = functions == memos.runOutputsA ? memos.runOutputsB : memos.runOutputsA;
			memos.runChain = buffer;
			var existing = buffer.length;
			if (existing >= count) {
				if (existing > count)
					buffer.truncate(count);
				for (i in 0...count)
					buffer[i] = source[i];
			} else {
				for (i in 0...existing)
					buffer[i] = source[i];
				for (i in existing...count)
					buffer.push(source[i]);
			}
			return buffer;
		}
		function copyFromList(source:IrFunctionList):Array<IrFunction> {
			if (!shared || functions != memos.runChain) {
				copies += count;
				var out:Array<IrFunction> = [];
				out.reserve(count);
				source.copyInto(out, count);
				return out;
			}
			copies += count;
			var buffer = functions == memos.runOutputsA ? memos.runOutputsB : memos.runOutputsA;
			memos.runChain = buffer;
			source.copyInto(buffer, count);
			return buffer;
		}
		// `owned`: `baseline` is the output this run wrote (`copyFrom`), which no one else holds, so what `finish` appends goes onto it.
		// `borrowAppends`: `baseline` is this stage's own `prevBaseline` (already truncated to `count`), so `finishAppends` pushes onto it directly.
		// `compared`: how many of the functions given were compared with last run's.
		inline function finishMemoized(baseline:Array<IrFunction>, owned:Bool, borrowAppends:Bool,
				finishRun:IrStageRun, compared:Int):Array<IrFunction> {
			if (shared)
				memos.columnsTaken = false;
			var result = if (pass.finishAppends()) {
				var added = pass.finishAppended(baseline, finishRun);
				if (added.length == 0)
					baseline;
				else {
					var into = owned || borrowAppends ? baseline : copyFrom(baseline);
					for (fn in added)
						into.push(fn);
					into;
				}
			} else pass.finishRun(baseline, finishRun),
				keeps = pass.keepsPlaces(),
				first = result == baseline || keeps ? count : 0;
			// What `finish` added (the helpers the rewrites asked for) is last build's when made the same. What the rewrites made is told
			// apart by identity, not by place: `finish` may drop functions, which moves the rest.
			// When finish returns the same array, or a new one from a pass that keeps the places, only an appended suffix can differ
			// from the baseline. Checking reuse, such a pass must hand the baseline on before it.
			if (checks && keeps && result != baseline) {
				if (result.length < count)
					throw new InternalError('--check-reuse: stage $name keeps the places of its functions, but its finish dropped some');
				for (index in 0...count)
					if (result[index] != baseline[index])
						throw new InternalError('--check-reuse: stage $name keeps the places of its functions, but its finish replaced '
							+ baseline[index].name);
			}
			memos.visits.add(partName(name, part), count, compared, copies);
			if (pass.preparedUntold)
				memos.visits.untold.push(name);
			if (first < result.length && IrFunction.versionsGiven() > since) {
				var added:Null<IrStageQueries> = null;
				for (index in first...result.length) {
					var fn = result[index];
					// Compared by place first, so a function the stage handed on is not read.
					if ((index >= count || baseline[index] != fn) && fn.version > since && !stage.keeps(partKeys, fn)) {
						if (added == null)
							added = memos.sharedStage(ADDED, true);
						var settled = added.settle(database, partName(name, part), fn, builder);
						if (settled == fn)
							memos.packFunction(settled);
						result[index] = settled;
					}
				}
			}
			return result;
		}
		// O(changed) fast path for warm runs (both unparted and per-part) when only a small fraction of functions changed at
		// existing indices and no stage fact moved.
		var runState = stage.runState(part),
			runNumber = memos.nextRun(),
			prevInput = runState.lastInput,
			prevSlots = runState.lastSlots,
			prevSummaries = runState.lastSummaries,
			prevBaseline = runState.lastBaseline,
			prevReqIndices = runState.lastRequestIndices,
			preparedFast = false,
			preparedNames:Null<IrFunctionIndex> = null,
			anyMarkedFast = false;
		// A different predecessor, skipped run or plain run must never inherit the old positions.
		var receivedMatch = changes != null && changes.previous != 0 && changes.previous == runState.received;
		var candidates = receivedMatch && changes != null ? changes.current : null;
		var toldPrevPositions = receivedMatch && changes != null ? changes.previousPositions : null;
		var scanFrom = changes != null && candidates != null ? changes.prefix : 0;
		var received = changes == null || part != null ? 0 : changes.producer, previousOutput = runState.sent;
		runState.sent = 0;
		runState.received = 0;
		runState.toldChanges = candidates != null && toldPrevPositions == null;
		if (changes != null)
			changes.clear();
		// When functions were added or removed (e.g. a private method edit), align `prevInput`/`prevSlots`/
		// `prevSummaries`/`prevBaseline`/`prevReqIndices` to the new list by `functionKey` so the O(changed) fast
		// path still handles all unchanged functions without falling back to a whole-program rebuild.
		var structuralPrevPos:Null<Array<Int>> = null;
		var structuralAdded:Null<Array<Int>> = null;
		var structuralRemoved = false;
		var origPrevOutput:Null<IrFunctionList> = part == null && !checks ? prevBaseline : null,
			origPrevInput:Null<IrFunctionList> = part == null && !checks && prevBaseline == null ? prevInput : null;
		var splicedInsertAt = -1;
		var splicedRemoveAt = -1;
		var splicedRemovedFn:Null<IrFunction> = null;
		if (!checks && part == null && count > 0 && prevInput != null && prevSlots != null
			&& (prevInput.length != count || toldPrevPositions != null) && runState.lastRunRevision == previous
			&& previous != 0
			&& (!hasSummary || (prevSummaries != null && prevSummaries.length == prevInput.length))
			&& (prevBaseline == null || prevBaseline.length >= prevInput.length)) {
			var prevLen = prevInput.length,
				maxStructDirty = count >> 3;
			if (maxStructDirty < 16)
				maxStructDirty = 16;
			var lenDiff = count > prevLen ? count - prevLen : prevLen - count;
			if (lenDiff <= maxStructDirty) {
				var mapPos:Null<Array<Int>> = null;
				var prefixLen = 0, minLen = count < prevLen ? count : prevLen;
				while (prefixLen < minLen
					&& functions[prefixLen].symbol.functionKey() == prevInput.at(prefixLen).symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[count - 1 - suffixLen].symbol.functionKey() == prevInput.at(prevLen - 1 - suffixLen)
					.symbol.functionKey())
					suffixLen++;
				var midCur = count - prefixLen - suffixLen,
					midPrev = prevLen - prefixLen - suffixLen;
				if (midCur == 1 && midPrev == 0) {
					// Fast zero-allocation single insertion: splice in place without allocating full-size shadow arrays.
					var insertAt = prefixLen, fn = functions[insertAt];
					splicedInsertAt = insertAt;
					prevInput.insert(insertAt, fn);
					prevSlots.insert(insertAt, rewritten(fn, opcodes) ? kind.slotFor(fn.symbol.functionKey())
						: SKIPPED);
					if (prevSummaries != null)
						prevSummaries.insert(insertAt, 0);
					if (prevBaseline != null)
						prevBaseline.insert(insertAt, fn);
					if (runState.borrowedArray != null) {
						if (runState.borrowedArray != functions)
							runState.borrowedArray.insert(insertAt, fn);
						else
							runState.borrowedArray = null;
					}
					if (prevReqIndices != null)
						for (k in 0...prevReqIndices.length)
							if (prevReqIndices[k] >= insertAt)
								prevReqIndices[k]++;
					runState.positions = null;
					structuralPrevPos = [];
					structuralAdded = [insertAt];
				} else if (midCur == 0 && midPrev == 1) {
					// Fast zero-allocation single removal: splice in place without allocating full-size shadow arrays.
					var removeAt = prefixLen;
					splicedRemoveAt = removeAt;
					splicedRemovedFn = origPrevOutput != null && removeAt < origPrevOutput.length
						? origPrevOutput[removeAt] : origPrevInput != null ? origPrevInput[removeAt] : null;
					prevInput.removeAt(removeAt);
					prevSlots.removeAt(removeAt);
					if (prevSummaries != null)
						prevSummaries.splice(removeAt, 1);
					if (prevBaseline != null)
						prevBaseline.removeAt(removeAt);
					if (runState.borrowedArray != null) {
						if (runState.borrowedArray != functions)
							runState.borrowedArray.splice(removeAt, 1);
						else
							runState.borrowedArray = null;
					}
					if (prevReqIndices != null) {
						var keptReq = 0;
						for (k in 0...prevReqIndices.length) {
							var idx = prevReqIndices[k];
							if (idx < removeAt)
								prevReqIndices[keptReq++] = idx;
							else if (idx > removeAt)
								prevReqIndices[keptReq++] = idx - 1;
						}
						prevReqIndices.truncate(keptReq);
					}
					runState.positions = null;
					structuralPrevPos = [];
					structuralAdded = [];
					structuralRemoved = true;
				} else if (toldPrevPositions != null && toldPrevPositions.length >= scanFrom && scanFrom <= count) {
					var validMap = true;
					mapPos = [];
					mapPos.resize(count);
					for (i in 0...scanFrom) {
						var old = toldPrevPositions[i];
						if (old >= prevLen || (old >= 0
							&& functions[i].symbol.functionKey() != prevInput.at(old).symbol.functionKey())) {
							validMap = false;
							break;
						}
						mapPos[i] = old;
					}
					if (validMap && scanFrom < count) {
						var prevByKey = new Map<Int, Int>();
						for (old in 0...prevLen)
							prevByKey.set(prevInput.at(old).symbol.functionKey(), old);
						for (i in scanFrom...count) {
							var old = prevByKey.get(functions[i].symbol.functionKey());
							mapPos[i] = old == null ? -1 : old;
						}
					}
					if (!validMap)
						mapPos = null;
				}
				if (structuralPrevPos == null && mapPos == null) {
					mapPos = [];
					mapPos.resize(count);
					for (i in 0...prefixLen)
						mapPos[i] = i;
					var dupPrev = false;
					if (midCur > 0) {
						var midPrevByKey = new Map<Int, Int>();
						for (old in prefixLen...prefixLen + midPrev) {
							var key = prevInput.at(old).symbol.functionKey();
							if (midPrevByKey.exists(key)) {
								dupPrev = true;
								break;
							}
							midPrevByKey.set(key, old);
						}
						if (!dupPrev)
							for (i in prefixLen...prefixLen + midCur) {
								var old = midPrevByKey.get(functions[i].symbol.functionKey());
								mapPos[i] = old == null ? -1 : old;
							}
					}
					if (dupPrev)
						mapPos = null;
					else {
						var shift = prevLen - count;
						for (i in (count - suffixLen)...count)
							mapPos[i] = i + shift;
					}
				}
				if (mapPos != null) {
					var addedList:Array<Int> = [],
						usedOldCount = 0,
						seenOld:Array<Bool> = [],
						dupOld = false;
					seenOld.resize(prevLen);
					for (i in 0...count) {
						var old = mapPos[i];
						if (old < 0)
							addedList.push(i);
						else if (seenOld[old]) {
							dupOld = true;
							break;
						} else {
							seenOld[old] = true;
							usedOldCount++;
						}
					}
					if (!dupOld && addedList.length <= maxStructDirty) {
						var alignedInput = new IrFunctionList(),
							alignedSlots = new NarrowColumn(),
							alignedSummaries:Null<Array<Int>> = hasSummary ? [] : null,
							alignedBaseline:Null<IrFunctionList> = prevBaseline != null ? new IrFunctionList() : null;
						alignedSlots.resize(count);
						if (alignedSummaries != null)
							alignedSummaries.resize(count);
						for (i in 0...count) {
							var old = mapPos[i];
							if (old >= 0) {
								alignedInput.push(prevInput[old]);
								alignedSlots[i] = prevSlots[old];
								if (alignedSummaries != null && prevSummaries != null)
									alignedSummaries[i] = prevSummaries[old];
								if (alignedBaseline != null && prevBaseline != null)
									alignedBaseline.push(prevBaseline[old]);
							} else {
								var fn = functions[i];
								alignedInput.push(fn);
								alignedSlots[i] = rewritten(fn, opcodes) ? kind.slotFor(fn.symbol.functionKey())
									: SKIPPED;
								if (alignedSummaries != null)
									alignedSummaries[i] = 0;
								if (alignedBaseline != null)
									alignedBaseline.push(fn);
							}
						}
						var alignedReq:Null<IntColumn> = null;
						if (prevReqIndices != null && prevReqIndices.length > 0) {
							var oldToNew:Array<Int> = [];
							oldToNew.resize(prevLen);
							for (old in 0...prevLen)
								oldToNew[old] = -1;
							for (i in 0...count) {
								var old = mapPos[i];
								if (old >= 0)
									oldToNew[old] = i;
							}
							var mapped:Array<Int> = [];
							for (old in prevReqIndices) {
								var nextIdx = old < prevLen ? oldToNew[old] : -1;
								if (nextIdx >= 0)
									mapped.push(nextIdx);
							}
							mapped.sort((a, b) -> a - b);
							alignedReq = IntColumn.of(mapped);
						} else if (prevReqIndices != null) {
							alignedReq = new IntColumn();
						}
						runState.lastInput = alignedInput;
						runState.lastSlots = alignedSlots;
						runState.lastSummaries = alignedSummaries;
						runState.lastBaseline = alignedBaseline;
						runState.borrowedArray = null;
						runState.lastRequestIndices = alignedReq;
						runState.positions = null;
						prevInput = alignedInput;
						prevSlots = alignedSlots;
						prevSummaries = alignedSummaries;
						prevBaseline = alignedBaseline;
						prevReqIndices = alignedReq;
						structuralPrevPos = mapPos;
						structuralAdded = addedList;
						structuralRemoved = usedOldCount < prevLen;
					}
				}
			}
		}
		if (!checks && count > 0 && prevInput != null && prevSlots != null && prevInput.length == count
			&& runState.lastRunRevision == previous && previous != 0
			&& (!hasSummary || (prevSummaries != null && prevSummaries.length == count))) {
			var dirty:Array<Int> = [], maxDirty = count >> 3;
			if (maxDirty < 16)
				maxDirty = 16;
			var canFast = true;
			// Filter rewrites that settled back to their previous output. Always compare any
			// appended helpers, or the whole list when the input's provenance is unknown. A stage after the producer may have
			// lowered the prefix (`IrStageChanges.keepBefore`): the scan then compares the changed positions from there on.
			if (structuralPrevPos != null) {
				if (candidates != null && toldPrevPositions != null) {
					var addedCursor = 0, addedLen = structuralAdded == null ? 0 : structuralAdded.length;
					for (index in candidates) {
						if (index >= scanFrom)
							break;
						while (structuralAdded != null && addedCursor < addedLen
							&& structuralAdded[addedCursor] < index)
							dirty.push(structuralAdded[addedCursor++]);
						if (structuralAdded != null && addedCursor < addedLen
							&& structuralAdded[addedCursor] == index) {
							dirty.push(index);
							addedCursor++;
						} else if (functions[index] != prevInput[index])
							dirty.push(index);
					}
					while (structuralAdded != null && addedCursor < addedLen && structuralAdded[addedCursor] < scanFrom)
						dirty.push(structuralAdded[addedCursor++]);
					for (index in scanFrom...count) {
						var isAdded = structuralPrevPos.length == count ? structuralPrevPos[index] < 0
							: (structuralAdded != null && structuralAdded.length == 1 && structuralAdded[0] == index);
						if (isAdded || functions[index] != prevInput[index]) {
							if (dirty.length >= maxDirty) {
								canFast = false;
								break;
							}
							dirty.push(index);
						}
					}
				} else {
					for (index in 0...count) {
						var isAdded = structuralPrevPos.length == count ? structuralPrevPos[index] < 0
							: (structuralAdded != null && structuralAdded.length == 1 && structuralAdded[0] == index);
						if (isAdded || functions[index] != prevInput[index]) {
							if (dirty.length >= maxDirty) {
								canFast = false;
								break;
							}
							dirty.push(index);
						}
					}
				}
			} else {
				var plainScanFrom = toldPrevPositions == null ? scanFrom : 0;
				if (candidates != null && toldPrevPositions == null)
					for (index in candidates) {
						if (index >= plainScanFrom)
							break;
						if (functions[index] != prevInput[index])
							dirty.push(index);
					}
				for (index in plainScanFrom...count)
					if (functions[index] != prevInput[index]) {
						if (dirty.length >= maxDirty) {
							canFast = false;
							break;
						}
						dirty.push(index);
					}
			}
			if (canFast)
				for (index in dirty)
					if (functions[index].symbol.functionKey() != prevInput.at(index).symbol.functionKey()
						|| (part != null && opcodes != null
						&& (prevSlots[index] == SKIPPED) == rewritten(functions[index], opcodes))) {
						canFast = false;
						break;
					}
			if (canFast) {
				var summariesChanged = structuralRemoved || (structuralAdded != null && structuralAdded.length > 0);
				if (part == null && opcodes != null)
					for (index in dirty) {
						var fn = functions[index], wants = rewritten(fn, opcodes), had = prevSlots[index] != SKIPPED;
						if (wants != had) {
							if (wants) {
								prevSlots[index] = kind.slotFor(fn.symbol.functionKey());
							} else {
								prevSlots[index] = SKIPPED;
								if (hasSummary && prevSummaries != null && prevSummaries[index] != 0) {
									prevSummaries[index] = 0;
									summariesChanged = true;
								}
							}
						}
					}
				if (hasSummary && prevSummaries != null)
					for (index in dirty) {
						var fn = functions[index], slot = prevSlots[index];
						if (slot == SKIPPED)
							continue;
						var nextSummary = stage.madeFrom(slot, fn.version) ? stage.keptSummary(slot, fn, pass,
							false, name) : pass.summarize(fn);
						if (nextSummary != prevSummaries[index]) {
							prevSummaries[index] = nextSummary;
							summariesChanged = true;
						}
					}
				var signaturesChanged = structuralRemoved || (structuralAdded != null && structuralAdded.length > 0);
				if (!signaturesChanged)
					for (index in dirty)
						if (!IrWalkTables.sameDeclaration(functions[index], prevInput.at(index))) {
							signaturesChanged = true;
							break;
						}
				if (hasPrepare) {
					// Every dirty position passed the function-key check. Keep one lazy index per whole-program
					// stage, never a dense column per part. The functions themselves come from this run.
					if (part == null && runState.positions == null)
						runState.positions = new IntColumn();
					preparedNames = new IrFunctionIndex(name, functions, shared ? memos.functions : null,
						runState.positions);
					pass.prepareRun(functions, prevSummaries ?? [], preparedNames,
						structuralPrevPos != null ? new IrStageRun(runNumber, 0, null)
						: new IrStageRun(runNumber, runState.lastRun, dirty));
				}
				preparedFast = true;
				anyMarkedFast = pass.factsUnchanged(stage, summariesChanged, signaturesChanged)
					? facts.markReadersUnchanged(database, space, stage.visits)
					: facts.markReaders(database, space, stage.visits);
				if (anyMarkedFast && !stage.visits.hasAlwaysVisited) {
					var markedExtra:Array<Int> = [],
						markedOk = true,
						dirtyCursor = 0,
						dirtyLen = dirty.length;
					for (i in 0...count) {
						while (dirtyCursor < dirtyLen && dirty[dirtyCursor] < i)
							dirtyCursor++;
						if (dirtyCursor < dirtyLen && dirty[dirtyCursor] == i)
							continue;
						var s = prevSlots[i];
						if (s != SKIPPED && !stage.visits.unchanged(s, run)) {
							if (dirtyLen + markedExtra.length >= maxDirty) {
								markedOk = false;
								break;
							}
							markedExtra.push(i);
						}
					}
					if (markedOk) {
						if (markedExtra.length > 0) {
							var mergedDirty:Array<Int> = [];
							mergedDirty.reserve(dirtyLen + markedExtra.length);
							var a = 0, b = 0, bLen = markedExtra.length;
							while (a < dirtyLen && b < bLen)
								if (dirty[a] < markedExtra[b])
									mergedDirty.push(dirty[a++]);
								else
									mergedDirty.push(markedExtra[b++]);
							while (a < dirtyLen)
								mergedDirty.push(dirty[a++]);
							while (b < bLen)
								mergedDirty.push(markedExtra[b++]);
							dirty = mergedDirty;
						}
						anyMarkedFast = false;
					}
				}
				if (!anyMarkedFast && !stage.visits.hasAlwaysVisited) {
					if (prevBaseline != null && prevBaseline.length > count)
						prevBaseline.resize(count);
					var prevBorrowed = runState.borrowedArray;
					if (prevBorrowed != null && prevBorrowed.length > count)
						prevBorrowed.truncate(count);
					if (prevBorrowed != null && prevBorrowed.length != count) {
						prevBorrowed = null;
						runState.borrowedArray = null;
					}
					var reader:Null<IrFactReader> = null,
						borrowPrev = prevBaseline != null && prevBorrowed != null && prevBorrowed != functions
							&& shared && functions == memos.runChain && pass.finishReadsOnly(),
						output:Null<Array<IrFunction>> = prevBaseline == null ? null
							: (borrowPrev ? prevBorrowed : copyFromList(prevBaseline)),
						hasRequests = stage.hasRequests;
					inline function processDirty(index:Int):Bool {
						var fn = functions[index], slot = prevSlots[index];
						if (slot == SKIPPED) {
							prevInput[index] = fn;
							if (output != null)
								output[index] = fn;
							if (prevBaseline != null)
								prevBaseline[index] = fn;
							if (prevBorrowed != null && output != prevBorrowed)
								prevBorrowed[index] = fn;
							return false;
						}
						var made = stage.madeFrom(slot, fn.version);
						var outFn:IrFunction;
						var askedNow:Null<Array<IrFunctionPass.IrStageRequest>>;
						if (made && kind.current(database, slot)) {
							stage.visits.verified(slot, facts);
							outFn = kind.value(slot);
							if (hasRequests)
								stage.replay(slot, pass);
							askedNow = stage.asked(slot);
						} else if (!made && skipEmpty && prevSummaries != null
							&& pass.skipsSummary(prevSummaries[index])) {
							keepInput(slot, fn, prevSummaries[index]);
							outFn = fn;
							askedNow = null;
						} else {
							if (reader == null)
								reader = new IrFactReader(pass, facts, database);
							kind.begin(database, slot);
							reader.begin(false);
							var summary = hasSummary && prevSummaries != null ? prevSummaries[index] : 0;
							var rewritten = pass.transform(fn, summary, reader);
							memos.rewrote();
							if (rewritten != fn)
								rewritten.freeze(builder);
							outFn = made ? kind.end(database, slot, rewritten) : kind.endChanged(database, slot,
								rewritten);
							memos.kept(stage, fn, outFn);
							askedNow = reader.requests();
							stage.made(slot, fn.version, summary, askedNow);
							stage.visits.readersOf(slot, facts);
							hasRequests = stage.hasRequests;
						}
						prevInput[index] = fn;
						if (outFn != fn) {
							if (output == null)
								output = copyFrom(functions);
							output[index] = outFn;
						} else if (output != null)
							output[index] = outFn;
						if (prevBaseline != null)
							prevBaseline[index] = outFn;
						if (prevBorrowed != null && output != prevBorrowed)
							prevBorrowed[index] = outFn;
						return askedNow != null && askedNow.length > 0;
					}
					// Merge dirty functions with the previous requesters in program order. Keep the list itself
					// until the first function that starts or stops asking for helpers.
					var nextReq:Null<IntColumn> = null, pos = 0;
					for (index in dirty) {
						if (prevReqIndices != null)
							while (pos < prevReqIndices.length && prevReqIndices[pos] < index) {
								var unchanged = prevReqIndices[pos++];
								stage.replay(prevSlots[unchanged], pass);
								if (nextReq != null)
									nextReq.push(unchanged);
							}
						var was = prevReqIndices != null && pos < prevReqIndices.length && prevReqIndices[pos] == index;
						var asks = processDirty(index);
						if (was != asks && nextReq == null) {
							nextReq = new IntColumn();
							if (prevReqIndices != null && pos > 0)
								nextReq.assignSlice(prevReqIndices, 0, pos);
						}
						if (was)
							pos++;
						if (asks && nextReq != null)
							nextReq.push(index);
					}
					if (prevReqIndices != null)
						for (i in pos...prevReqIndices.length) {
							var unchanged = prevReqIndices[i];
							stage.replay(prevSlots[unchanged], pass);
							if (nextReq != null)
								nextReq.push(unchanged);
						}
					if (nextReq != null)
						runState.lastRequestIndices = nextReq;
					// A newly-activated slot (`SKIPPED -> active` or newly inserted function) sets `kind.grown`, which would
					// cause `QueryDatabase.sweep()` to drop every unchanged slot whose `verifiedAt` predates this build.
					// Conversely, a structural removal with no new slot must explicitly trigger `sweep()` so removed slots drop.
					if (part == null && (kind.hasGrown() || structuralRemoved)) {
						for (s in prevSlots)
							if (s != SKIPPED)
								kind.hold(database, s);
						if (structuralRemoved)
							kind.markSweepNeeded();
					}
					if (prevBaseline == null && output != null) {
						runState.lastBaseline = IrFunctionList.of(output, prevInput);
						if (pass.finishReadsOnly())
							runState.borrowedArray = copyWithHeadroom(output);
					}
					var prevRun = runState.lastRun;
					runState.lastRun = runNumber;
					runState.lastRunRevision = stageRev;
					var result = finishMemoized(output ?? functions, output != null && !borrowPrev,
						borrowPrev && output == prevBorrowed && pass.finishAppends(),
						structuralPrevPos != null ? new IrStageRun(runNumber, 0, null)
						: new IrStageRun(runNumber, prevRun, dirty),
						structuralPrevPos != null ? (candidates != null && toldPrevPositions != null
						? candidates.length + count - scanFrom : count)
						: (candidates == null ? count : candidates.length + count - scanFrom));
					if (prevBaseline == null && output == null && part == null && pass.finishAppends()
						&& result != functions) {
						runState.lastBaseline = IrFunctionList.of(result, prevInput);
						if (pass.finishReadsOnly())
							runState.borrowedArray = copyWithHeadroom(result);
					}
					if (borrowPrev && result == prevBorrowed)
						memos.borrowedBaseline = prevBorrowed;
					else if (result != functions && result != memos.borrowedBaseline)
						memos.borrowedBaseline = null;
					runState.received = received;
					if (changes != null) {
						if (pass.keepsPlaces() && result.length >= count) {
							if (structuralPrevPos != null)
								changes.producedStructural(runNumber, previousOutput, dirty,
									structuralPrevPos.length == count ? structuralPrevPos : null, count);
							else
								changes.produced(runNumber, previousOutput, dirty, count);
							runState.sent = runNumber;
						} else if (pass.finishTracksOutput()) {
							var prevOut = runState.lastOutput;
							var outChanged = pass.finishChanged();
							if (outChanged != null) {
								if (prevOut != null && prevOut.length == result.length) {
									for (idx in outChanged)
										prevOut[idx] = result[idx];
								} else
									runState.holdOutput(result);
								changes.produced(runNumber, previousOutput, outChanged, result.length);
							} else if (!checks && part == null && previousOutput != 0 && prevOut != null) {
								changes.diffOutputList(runNumber, previousOutput, prevOut, result, result.length);
								runState.holdOutput(result);
							} else {
								runState.holdOutput(result);
								changes.produced(runNumber, 0, null, result.length);
							}
							runState.sent = runNumber;
						} else if (!checks && part == null) {
							var prevOut = runState.lastOutput;
							if (previousOutput != 0 && prevOut != null)
								changes.diffOutputList(runNumber, previousOutput, prevOut, result, result.length);
							else
								changes.produced(runNumber, 0, null, result.length);
							runState.holdOutput(result);
							runState.sent = runNumber;
						}
					}
					return result;
				}
			}
		}
		slots.resize(count);
		summaries.resize(count);
		// Remember the opcode filter while sizing the stage. A skipped function
		// needs neither a slot nor another look at its body.
		var reserveSlots = count;
		if (opcodes != null) {
			reserveSlots = 0;
			for (index in 0...count) {
				if (rewritten(functions[index], opcodes)) {
					slots[index] = 0;
					reserveSlots++;
				} else {
					slots[index] = SKIPPED;
					summaries[index] = 0;
				}
			}
		}
		kind.reserve(reserveSlots, partKeys == null ? IrSymbol.functionKeysGiven() : 0);
		var threads = !checks && count >= PARALLEL_MIN_FUNCTIONS ? irThreads() : 1;
		var readSummaries = stage.hasSummaries || checks,
			parallelSummary = threads > 1 && hasSummary && pass.parallelMemoizedSummarize();
		// The two parallel sweeps never overlap. Reuse the summary worklist for
		// transforms, which may have different misses after checking facts.
		var pending:Array<Int> = [];
		if (previous == 0 && parallelSummary)
			pending.reserve(reserveSlots);
		for (index in 0...count) {
			if (opcodes != null && slots[index] == SKIPPED)
				continue;
			var fn = functions[index],
				key = fn.symbol.functionKey(),
				slot = kind.slotFor(part == null || partKeys == null ? key : stage.partKey(part, partKeys, key));
			if (stage.madeFrom(slot, fn.version)) {
				slots[index] = slot;
				summaries[index] = readSummaries ? stage.keptSummary(slot, fn, pass, checks, name) : 0;
			} else {
				slots[index] = ~slot;
				if (parallelSummary) {
					memos.unpack(fn);
					pending.push(index);
				} else
					summaries[index] = hasSummary || checks ? pass.summarize(fn) : 0;
			}
		}
		if (pending.length >= PARALLEL_MIN_FUNCTIONS)
			compiler.core.Parallel.forEachWith(pending.length, threads, () -> 0, (pos, _) -> {
				var idx = pending[pos];
				summaries[idx] = pass.summarize(functions[idx]);
			});
		else
			for (idx in pending)
				summaries[idx] = pass.summarize(functions[idx]);
		if (!preparedFast) {
			runState.positions = null;
			if (hasPrepare) {
				preparedNames = new IrFunctionIndex(name, functions, shared ? memos.functions : null);
				// Checking reuse, which takes no fast path, the pass is still told what changed, so it checks what it keeps by it.
				pass.prepareRun(functions, summaries, preparedNames,
					checks && prevInput != null ? changedSince(runNumber, runState.lastRun,
					prevInput, functions) : new IrStageRun(runNumber, 0, null));
			}
		}
		// A held key whose memo was verified in the stage's last run and read no fact that changed since is taken without verifying
		// it: the run brings the facts its memos read up to date first, and marks the readers of those that changed.
		var anyMarked = preparedFast ? anyMarkedFast : facts.markReaders(database, space, stage.visits);
		if (!preparedFast && !checks)
			pass.factsUnchanged(stage, true, true);
		var reader:Null<IrFactReader> = null,
			output:Null<Array<IrFunction>> = null,
			fastVisits = !anyMarked && !stage.visits.hasAlwaysVisited && previous != 0 && !checks,
			hasRequests = stage.hasRequests;
		function copyOutput():Array<IrFunction>
			return copyFrom(functions);
		if (threads > 1 && pass.parallelMemoized()) {
			var misses = pending;
			misses.truncate(0);
			if (previous == 0 && !parallelSummary && !skipEmpty)
				misses.reserve(reserveSlots);
			for (index in 0...count) {
				var slot = slots[index], same = slot >= 0;
				if (slot == SKIPPED)
					continue;
				if (!same && skipEmpty && pass.skipsSummary(summaries[index])) {
					keepInput(~slot, functions[index], summaries[index]);
					continue;
				}
				if (fastVisits) {
					if (same && kind.verifiedIn(slot) == previous && stage.visits.unchanged(slot, run)) {
						kind.hold(database, slot);
						var kept = kind.value(slot);
						if (kept != functions[index]) {
							if (output == null)
								output = copyOutput();
							output[index] = kept;
						} else if (output != null)
							output[index] = kept;
						continue;
					}
					if (!same || !kind.current(database, slot))
						same = false;
					else
						stage.visits.verified(slot, facts);
				} else {
					if (same && previous != 0 && kind.verifiedIn(slot) == previous && stage.visits.unchanged(slot, run))
						kind.hold(database, slot);
					else if (!same || !kind.current(database, slot))
						same = false;
					else
						stage.visits.verified(slot, facts);
				}
				if (same) {
					var kept = kind.value(slot);
					if (kept != functions[index]) {
						if (output == null)
							output = copyOutput();
						output[index] = kept;
					} else if (output != null)
						output[index] = kept;
					continue;
				}
				misses.push(index);
			}
			var missCount = misses.length;
			if (missCount < PARALLEL_MEMOIZED_MIN_FUNCTIONS) {
				for (missPos in 0...missCount) {
					var index = misses[missPos], fn = functions[index], slot = slots[index], made = slot >= 0;
					if (!made)
						slot = ~slot;
					if (reader == null)
						reader = new IrFactReader(pass, facts, database);
					kind.begin(database, slot);
					reader.begin(true);
					var rewritten = pass.transform(fn, summaries[index], reader);
					memos.rewrote();
					if (rewritten != fn)
						rewritten.freeze(builder);
					var outFn = made ? kind.end(database, slot, rewritten) : kind.endChanged(database, slot, rewritten);
					memos.kept(stage, fn, outFn);
					if (outFn != fn) {
						if (output == null)
							output = copyOutput();
						output[index] = outFn;
					} else if (output != null)
						output[index] = outFn;
					stage.made(slot, fn.version, summaries[index], reader.requests());
					stage.visits.readersOf(slot, facts);
				}
			} else {
				for (idx in misses)
					memos.unpack(functions[idx]);
				if (pass.usesParallelIndex() && preparedNames != null)
					preparedNames.materialize();
				pass.prepareParallel();
				var missOutputs:Array<Null<IrFunction>> = [];
				missOutputs.resize(missCount);
				var missReaders:Array<Null<IrFactReader>> = [];
				missReaders.resize(missCount);
				var missFactStart:Array<Int> = [];
				missFactStart.resize(missCount);
				var missFactCount:Array<Int> = [];
				missFactCount.resize(missCount);
				var makesRequests = pass.makesRequests();
				var missRequests:Null<Array<Null<Array<IrFunctionPass.IrStageRequest>>>> = makesRequests ? [] : null;
				if (missRequests != null)
					missRequests.resize(missCount);
				var evalFactValues = pass.readsFactValues();
				compiler.core.Parallel.forEachWith(missCount, threads,
					() -> new IrFactReader(pass, null, null, true, evalFactValues), (missPos, workerReader) -> {
						var idx = misses[missPos];
						var fn = functions[idx];
						workerReader.begin(true);
						var rewritten = pass.transform(fn, hasSummary ? summaries[idx] : 0, workerReader);
						// A rewrite's body is its own, so the thread that made it compacts and freezes it.
						if (rewritten != fn)
							rewritten.freeze(compiler.ir.IrBodyBuilder.worker());
						missOutputs[missPos] = rewritten;
						var fCount = workerReader.factCount();
						if (fCount > 0) {
							missReaders[missPos] = workerReader;
							missFactStart[missPos] = workerReader.factOffset();
							missFactCount[missPos] = fCount;
						}
						var asked = missRequests;
						if (asked != null)
							asked[missPos] = workerReader.requests();
					});
				var mainReader = new IrFactReader(pass, facts, database);
				for (missPos in 0...missCount) {
					var idx = misses[missPos], fn = functions[idx], slot = slots[idx], made = slot >= 0;
					if (!made)
						slot = ~slot;
					kind.begin(database, slot);
					var fCount = missFactCount[missPos];
					if (fCount > 0) {
						var wr = missReaders[missPos];
						if (wr != null) {
							var start = missFactStart[missPos], kinds = wr.recordedKinds, keys = wr.recordedKeys;
							for (fi in start...start + fCount)
								mainReader.read(kinds[fi], keys[fi]);
						}
					}
					var rewritten = missOutputs[missPos] ?? fn;
					memos.rewrote();
					var outFn = made ? kind.end(database, slot, rewritten) : kind.endChanged(database, slot, rewritten);
					memos.kept(stage, fn, outFn);
					if (outFn != fn) {
						if (output == null)
							output = copyOutput();
						output[idx] = outFn;
					} else if (output != null)
						output[idx] = outFn;
					var asked = missRequests == null ? null : missRequests[missPos];
					stage.made(slot, fn.version, hasSummary ? summaries[idx] : 0, asked);
					stage.visits.readersOf(slot, facts);
				}
			}
			if (stage.hasRequests)
				for (index in 0...count) {
					var s = slots[index];
					if (s == SKIPPED)
						continue;
					stage.replay(s < 0 ? ~s : s, pass);
				}
		} else {
			for (index in 0...count) {
				var slot = slots[index], same = slot >= 0;
				// A function the pass does not rewrite is in the output as it is, as one a memo gives back unchanged is.
				if (slot == SKIPPED)
					continue;
				if (!same && skipEmpty && pass.skipsSummary(summaries[index])) {
					keepInput(~slot, functions[index], summaries[index]);
					continue;
				}
				if (fastVisits) {
					if (same && kind.verifiedIn(slot) == previous && stage.visits.unchanged(slot, run)) {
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
					}
					if (!same || !kind.current(database, slot))
						same = false;
					else
						stage.visits.verified(slot, facts);
				} else {
					if (same && previous != 0 && kind.verifiedIn(slot) == previous && stage.visits.unchanged(slot, run))
						kind.hold(database, slot);
					else if (!same || !kind.current(database, slot))
						same = false;
					else
						stage.visits.verified(slot, facts);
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
				memos.kept(stage, fn, outFn);
				if (outFn != fn) {
					if (output == null)
						output = copyOutput();
					output[index] = outFn;
				} else if (output != null)
					output[index] = outFn;
				stage.made(slot, fn.version, summaries[index], reader.requests());
				stage.visits.readersOf(slot, facts);
			}
		}
		if (origPrevOutput != null) {
			if (splicedInsertAt >= 0 && splicedInsertAt < origPrevOutput.length)
				origPrevOutput.removeAt(splicedInsertAt);
			else if (splicedRemoveAt >= 0 && splicedRemovedFn != null && splicedRemoveAt <= origPrevOutput.length)
				origPrevOutput.insert(splicedRemoveAt, splicedRemovedFn);
		} else if (origPrevInput != null) {
			if (splicedInsertAt >= 0 && splicedInsertAt < origPrevInput.length)
				origPrevInput.removeAt(splicedInsertAt);
			else if (splicedRemoveAt >= 0 && splicedRemovedFn != null && splicedRemoveAt <= origPrevInput.length)
				origPrevInput.insert(splicedRemoveAt, splicedRemovedFn);
		}
		if (part == null && !checks) {
			var cachedSlots = new NarrowColumn();
			cachedSlots.reserve(count + 16);
			cachedSlots.resize(count);
			var reqIndices:Null<IntColumn> = stage.hasRequests ? new IntColumn() : null;
			for (index in 0...count) {
				var s = slots[index];
				if (s == SKIPPED) {
					cachedSlots[index] = SKIPPED;
					continue;
				}
				if (s < 0)
					s = ~s;
				cachedSlots[index] = s;
				if (reqIndices != null && stage.asked(s) != null)
					reqIndices.push(index);
			}
			copies += output == null ? count : 2 * count;
			var nextInput = IrFunctionList.of(functions, prevInput ?? memos.lastStageList);
			var nextBaseline = output == null ? null : IrFunctionList.of(output, nextInput);
			runState.lastInput = nextInput;
			runState.lastBaseline = nextBaseline;
			memos.lastStageList = nextBaseline ?? nextInput;
			runState.borrowedArray = output == null || !pass.finishReadsOnly() ? null : copyWithHeadroom(output);
			runState.lastSlots = cachedSlots;
			runState.lastSummaries = hasSummary ? sliceWithHeadroom(summaries, count) : null;
			runState.lastRequestIndices = reqIndices;
			runState.lastRun = runNumber;
			runState.lastRunRevision = stageRev;
		} else {
			runState.reset();
			// Checking reuse, the input is kept for `changedSince` alone: a check never takes the fast path.
			if (part == null) {
				runState.lastInput = IrFunctionList.of(functions, prevInput);
				runState.lastRun = runNumber;
			}
		}
		var result = finishMemoized(output ?? functions, output != null, false, new IrStageRun(runNumber, 0, null),
			count);
		if (part == null && !checks && pass.finishAppends() && runState.lastBaseline == null && result != functions) {
			var appendedBaseline = IrFunctionList.of(result, runState.lastInput);
			runState.lastBaseline = appendedBaseline;
			memos.lastStageList = appendedBaseline;
			if (pass.finishReadsOnly())
				runState.borrowedArray = copyWithHeadroom(result);
		}
		if (result != functions && result != memos.borrowedBaseline)
			memos.borrowedBaseline = null;
		// Not knowing what changed, the run still names its output, which the next build's run tells its changes against.
		runState.received = received;
		if (changes != null && part == null) {
			if (pass.keepsPlaces() && result.length >= count) {
				if (!checks && previousOutput != 0 && origPrevOutput != null)
					changes.diffOutputList(runNumber, previousOutput, origPrevOutput, result, count);
				else if (!checks && previousOutput != 0 && origPrevInput != null)
					changes.diffOutputList(runNumber, previousOutput, origPrevInput, result, count);
				else
					changes.produced(runNumber, 0, null, count);
				runState.sent = runNumber;
			} else if (pass.finishTracksOutput()) {
				var prevOut = runState.lastOutput;
				if (!checks && previousOutput != 0 && prevOut != null)
					changes.diffOutputList(runNumber, previousOutput, prevOut, result, result.length);
				else
					changes.produced(runNumber, 0, null, result.length);
				runState.holdOutput(result);
				runState.sent = runNumber;
			} else if (!checks) {
				var prevOut = runState.lastOutput;
				if (previousOutput != 0 && prevOut != null)
					changes.diffOutputList(runNumber, previousOutput, prevOut, result, result.length);
				else
					changes.produced(runNumber, 0, null, result.length);
				runState.holdOutput(result);
				runState.sent = runNumber;
			}
		}
		return result;
	}

	/**
	 * Run `number`, whose input `functions` is compared with run `since`'s, `before`: the positions that differ, when the two have
	 * the same length and each differs by a function of the same name number; else a run with no known predecessor.
	 */
	static function changedSince(number:Int, since:Int, before:IrFunctionList,
			functions:Array<IrFunction>):IrStageRun {
		if (since == 0 || before.length != functions.length)
			return new IrStageRun(number, 0, null);
		var changed:Array<Int> = [];
		var index = before.nextDifference(functions, 0);
		while (index >= 0) {
			if (functions[index].symbol.functionKey() != before.at(index).symbol.functionKey())
				return new IrStageRun(number, 0, null);
			changed.push(index);
			index = before.nextDifference(functions, index + 1);
		}
		return new IrStageRun(number, since, changed);
	}

	/** Whether a pass that rewrites `opcodes` (`IrFunctionPass.rewrites`; null: any) may rewrite `fn`. */
	static function rewritten(fn:IrFunction, opcodes:Null<Array<compiler.ir.IrOpcode>>):Bool {
		if (opcodes == null)
			return true;
		for (opcode in opcodes)
			if (fn.mayContain(opcode))
				return true;
		return false;
	}

	/**
	 * The kinds of the functions the stages derive (`derived`) and of those their `finish` adds: one each, every stage a part of it,
	 * as a stage derives or adds a few functions where it rewrites them all.
	 */
	static inline final DERIVED = "ir-derived";

	/** The kinds the stages share (`derived`, the functions a stage's `finish` adds). */
	public static function sharedStages():Array<compiler.ir.reuse.IrMemoDeclarations.IrSharedStage>
		return [{name: DERIVED, settles: true}, {name: ADDED, settles: true}];

	/** The slot of a function the run hands on without a memo (`IrFunctionPass.rewrites`): no slot's complement is. */
	static inline final SKIPPED = 0x80000000;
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
			memos:Null<IrStageMemos>, builder:Null<compiler.ir.IrBodyBuilder>,
			make:(IrFactReader) -> IrFunction, ?part:String):IrFunction {
		if (memos == null) {
			var reader = new IrFactReader(pass, null, null);
			reader.begin(false);
			return make(reader);
		}
		var database = memos.database,
			queries = memos.sharedStage(DERIVED, true),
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
		// A function made anew is kept as the memo's when the same, even of another input: the stage settles what it makes against
		// last build's (`IrStageMemos.settle`, `run`'s `finish`), so the memo holds the function the stages after it are given, or
		// each of them makes its form of it again in the next build. A function handed on as it was given is its input itself.
		var compared = same || made.version != input,
			kept = compared ? kind.end(database, slot, made) : kind.endChanged(database, slot, made);
		if (kept == made && kept.version != input)
			memos.packFunction(kept);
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

private class ColdWindowReaders {
	public final leader:IrFactReader;
	public final followers:Array<IrFactReader>;

	public function new(leader:IrFunctionPass, followers:Array<IrFunctionPass>) {
		this.leader = new IrFactReader(leader, null, null);
		this.followers = [for (follower in followers) new IrFactReader(follower, null, null)];
	}
}
