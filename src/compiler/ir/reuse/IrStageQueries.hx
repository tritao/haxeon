package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrFunction;
import compiler.ir.pipeline.IrFunctionPass.IrStageRequest;
import compiler.query.NarrowColumn;

/**
 * What one per-function stage made of each function, by its name's number (`IrSymbol.functionKey`, `IrFunctionStages.run`): the
 * memo of the rewrite, a kind of the session's database whose reads are the facts it read (`IrStageFacts`); the version of the
 * function it was made from (`IrFunction.version`), so a memo holds only while the stage is given that same object; the stage's
 * summary of it; and the helpers the rewrite asked for. Like the kind's own, the columns are by the kind's slot of the key
 * (`ComputedQueryKind.slotOf`) and as long as its, and those most stages leave empty (the summaries, the visits, the requests) are
 * empty until a slot has one.
 */
class IrStageQueries {
	public final functions:compiler.query.ComputedQueryKind<IrFunction>;

	/** By slot, the version of the function the memo was made from, `FROM_NAME` for a helper made from its name; 0 for none. */
	var inputs = new NarrowColumn();

	/** By slot, the stage's summary of the function the memo was made from, when it is not 0. */
	var summaries = new NarrowColumn();

	/** By slot, whether the rewrite asked for helpers, which `requests` holds. */
	var asks = new NarrowColumn();

	var requests:Map<Int, Array<IrStageRequest>> = [];

	/** Whether any slot in this stage has a non-zero summary. */
	public var hasSummaries(default, null):Bool = false;

	/** Whether any slot in this stage has recorded helper requests. */
	public var hasRequests(default, null):Bool = false;

	/** Which memos read a fact that changed (`IrFactVisits`). */
	public final visits:IrStageFacts.IrFactVisits<IrFunction>;

	/**
	 * A stage that runs once per part of the program (once per value array element type, `IrValueArrayProgramRewrite`) keys each
	 * function of each part apart, so that one kind holds every part and the count of parts has no limit: by part, the key of each
	 * function by its name's number, plus one (`partKey`); and by key, the name's number. A kind the stages share, of the few
	 * functions each derives or adds (`sharedKey`), keeps a part's keys in a map, not in an array as long as the names.
	 */
	final parts:SymbolMap<NarrowColumn> = new SymbolMap();

	final sharedParts:SymbolMap<Map<Int, Int>> = new SymbolMap();

	/** 1-entry cache for `readKey` on parted stages (`value-array-rewrite`, `value-array-scalar`). */
	var lastPartName:Null<String> = null;

	var lastPartKeys:Null<NarrowColumn> = null;

	final functionsByKey:Array<Int> = [];
	final partNamesByKey:Array<String> = [];

	/**
	 * Whether a function put into the kind again the same is the one kept (`settle`): a kind of what the stages make afresh every
	 * build, where a stage's own kind keeps what it made by the function it was made from. And whether the stages share the kind
	 * (`IrStageMemos.sharedStage`).
	 */
	public final settles:Bool;

	public final shared:Bool;

	/** Whether this stage keys its memos by `(part, function)` rather than by function alone. */
	public final parted:Bool;

	/** What divides a key's part from its function's name, in the name a report gives the key: no function name holds it. */
	static inline final PART_END = "\n";

	/**
	 * The kind of the stage `name` in `database`, persisted (ADR 0025, the step 3 plan's slice 3.3): a key by its function's name
	 * and part, a value by its number in `table`, with what the memo was made from (`made`) beside it: a function by its version,
	 * which the table maps to the function's number (`IrFunctionTable.version`).
	 */
	public function new(database:compiler.query.QueryDatabase, name:String, settles:Bool, shared:Bool,
			table:compiler.ir.codec.IrFunctionTable, runs:IrWarmCache<IrStageRunState>,
			@:escaping siteOf:(String) -> Int) {
		this.settles = settles;
		this.shared = shared;
		this.runs = runs;
		this.siteOf = siteOf;
		runName = name;
		unpartedSite = siteOf(name);
		this.parted = shared || name == compiler.ir.passes.arrays.IrValueArrayProgramRewrite.STAGE
			|| name == compiler.ir.passes.arrays.IrValueArrayScalarLowering.STAGE;
		// Locals, so that naming a key does not read the queries before they are made.
		var byKey = functionsByKey, partNames = partNamesByKey;
		function keyName(key:Int):String
			return byKey.length > 0
				? partNames[key] + PART_END + IrStageMemos.functionName(byKey[key]) : IrStageMemos.functionName(key);
		// A store holds a key as its part and its function's name for parted stages (`readKey`), or directly as
		// `IrStageMemos.functionKeyIdentity` for every unparted stage (no per-key flag).
		function writeKey(key:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
			output.flag(byKey.length > 0);
			if (byKey.length == 0) {
				output.writeNamed(IrStageMemos.functionKeys, key, IrStageMemos.functionName);
				return;
			}
			output.text(partNames[key]);
			output.writeNamed(IrStageMemos.functionKeys, byKey[key], IrStageMemos.functionName);
		}
		this.database = database;
		functions = database.register(new compiler.query.ComputedQueryKind<IrFunction>(name,
			settles ? compiler.ir.codec.IrFunctionStateEquality.same : IrStageMemos.sameObject, null, keyName),
			Recomputable);
		visits = new IrStageFacts.IrFactVisits<IrFunction>(functions);
		functions.persistAs(parted ? new compiler.query.QueryStore.QueryKeyIdentity(writeKey,
			readKey) : IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, slot, output) -> write(table, fn, slot,
			output),
			(input, slot) -> read(table, input, slot)), table);
	}

	/** The key a store holds as `writeKey` wrote it: its function's name is resolved once per segment (`functionKeys`). */
	function readKey(input:compiler.query.QueryStore.QueryStoreReader):Int {
		if (!input.flag())
			return input.named(IrStageMemos.functionKeys);
		var part = input.text(), named = input.named(IrStageMemos.functionKeys);
		if (shared)
			return sharedKey(part, named);
		var partKeys = part == lastPartName ? lastPartKeys : null;
		if (partKeys == null) {
			partKeys = this.part(part);
			lastPartName = part;
			lastPartKeys = partKeys;
		}
		return partKey(part, partKeys, named);
	}

	/** What a memo was made from, packed with flags for a non-zero summary or helper requests (a pass-through writes two Ints). */
	static inline final INPUT_FUNCTION = 0;

	static inline final INPUT_NAME = 1;
	static inline final INPUT_NONE = 2;
	static inline final INPUT_SAME = 3;
	static inline final HAS_SUMMARY = 4;
	static inline final HAS_ASKED = 8;

	function write(table:compiler.ir.codec.IrFunctionTable, fn:IrFunction, slot:Int,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(table.numberOf(fn));
		var input = slot < inputs.length ? inputs[slot] : 0,
			summary = slot < summaries.length ? summaries[slot] : 0,
			asked = asked(slot);
		var inputTag = (input == fn.version
			&& input > 0) ? INPUT_SAME : input == FROM_NAME ? INPUT_NAME : input == 0 ? INPUT_NONE : INPUT_FUNCTION;
		var flags = inputTag | (summary != 0 ? HAS_SUMMARY : 0) | (asked != null && asked.length > 0 ? HAS_ASKED : 0);
		output.int(flags);
		if (inputTag == INPUT_FUNCTION)
			table.version(input, output);
		if (summary != 0)
			output.int(summary);
		if (asked != null && asked.length > 0) {
			output.int(asked.length);
			for (request in asked) {
				output.int(request.kind);
				output.int(table.typeIndex(request.type));
				var name = request.name;
				output.int(name == null ? 0 : 1);
				if (name != null)
					output.text(name);
			}
		}
	}

	function read(table:compiler.ir.codec.IrFunctionTable, input:compiler.query.QueryStore.QueryStoreReader,
			slot:Int):IrFunction {
		var fn = table.loadedAt(input.int()), flags = input.int(), from = switch (flags & 3) {
			case INPUT_SAME: fn.version;
			case INPUT_NAME: FROM_NAME;
			case INPUT_FUNCTION: table.loadedVersion(input);
			default: 0;
		}, summary = (flags & HAS_SUMMARY) != 0 ? input.int() : 0;
		var asked:Null<Array<IrStageRequest>> = (flags & HAS_ASKED) == 0 ? null : [for (_ in 0...input.int()) {
			var kind = input.int(), type = table.typeAt(input.int()), named = input.int() != 0;
			new IrStageRequest(kind, type, named ? input.text() : null);
		}];
		if (slot >= 0) {
			if (summary == 0 && asked == null && slot < inputs.length && !hasSummaries && !hasRequests)
				inputs[slot] = from;
			else
				made(slot, from, summary, asked);
		}
		return fn;
	}

	/** The keys of the functions of part `name` (`partKey`). */
	public function part(name:String):NarrowColumn {
		if (!parted)
			throw new compiler.core.InternalError('stage "${functions.kindName}" is not marked parted');
		var id = SymbolTable.intern(name), known = parts.get(id);
		if (known == null) {
			known = new NarrowColumn();
			var named = compiler.ir.IrSymbol.functionKeysGiven();
			known.extend(named + (named >> 4));
			parts.set(id, known);
		}
		return known;
	}

	/** The key of the function whose name's number is `named` in the part `name`, whose keys are `keys` (`part`). */
	public inline function partKey(name:String, keys:NarrowColumn, named:Int):Int
		return named < keys.length && keys[named] != 0 ? keys[named] - 1 : givePartKey(name, keys, named);

	function givePartKey(name:String, keys:NarrowColumn, named:Int):Int {
		var key = functionsByKey.length;
		functionsByKey.push(named);
		partNamesByKey.push(name);
		if (named >= keys.length)
			keys.extend(named + 1 + (named >> 1));
		keys[named] = key + 1;
		return key;
	}

	/**
	 * In a kind that settles, `fn`, made by part `name` this build: last build's function of its name there when that is the same,
	 * else `fn`, frozen.
	 */
	public function settle(database:compiler.query.QueryDatabase, name:String, fn:IrFunction,
			builder:Null<compiler.ir.IrBodyBuilder>):IrFunction {
		fn.freeze(builder);
		return functions.put(database, sharedKey(name, fn.symbol.functionKey()), fn);
	}

	/** The key of the function whose name's number is `named` in part `name` of a kind the stages share. */
	public function sharedKey(name:String, named:Int):Int {
		var id = SymbolTable.intern(name), keys = sharedParts.get(id);
		if (keys == null)
			sharedParts.set(id, keys = []);
		var known = keys.get(named);
		if (known != null)
			return known;
		var key = functionsByKey.length;
		functionsByKey.push(named);
		partNamesByKey.push(name);
		keys.set(named, key);
		return key;
	}

	/** Whether `fn` is what the stage's memo holds for its name in the part whose keys are `keys` (`part`), or with no part. */
	public function keeps(keys:Null<NarrowColumn>, fn:IrFunction):Bool {
		var named = fn.symbol.functionKey(), key = keys == null ? named : named < keys.length ? keys[named] - 1 : -1;
		return key >= 0 && functions.kept(key) == fn;
	}

	/** The input of a function made from nothing but its name, such as a helper its name describes (`made`). */
	public static inline final FROM_NAME = -1;

	/** Whether the memo in `slot` was made from the input of version `input`: it holds while nothing it read changed (`current`). */
	public inline function madeFrom(slot:Int, input:Int):Bool
		return slot < inputs.length && inputs[slot] == input && input != 0;

	/**
	 * The stage's summary of `fn`, whose slot is `slot` and whose memo was made from `fn` (`madeFrom`): the one `made` kept. With
	 * `checks` it is compared with `summarize`'s.
	 */
	public inline function keptSummary(slot:Int, fn:IrFunction, pass:compiler.ir.pipeline.IrFunctionPass, checks:Bool,
			stage:String):Int {
		var kept = slot < summaries.length ? summaries[slot] : 0;
		if (checks)
			checkSummary(kept, fn, pass, stage);
		return kept;
	}

	function checkSummary(kept:Int, fn:IrFunction, pass:compiler.ir.pipeline.IrFunctionPass, stage:String):Void
		if (pass.summarize(fn) != kept)
			throw new compiler.core.InternalError('--check-reuse: stage $stage reused the summary of ${fn.name}, which differs from what it summarizes now');

	/** Records that the memo in `slot` was made from the input of version `input`, summarized as `summary`, asking for `asked`. */
	public function made(slot:Int, input:Int, summary:Int, asked:Null<Array<IrStageRequest>>):Void {
		if (slot >= inputs.length)
			inputs.extend(functions.capacity());
		inputs[slot] = input;
		if (summary != 0) {
			hasSummaries = true;
			if (slot >= summaries.length)
				summaries.extend(functions.capacity());
			summaries[slot] = summary;
		} else if (slot < summaries.length)
			summaries[slot] = 0;
		if (asked != null) {
			hasRequests = true;
			if (slot >= asks.length)
				asks.extend(functions.capacity());
			asks[slot] = 1;
			requests.set(slot, asked);
		} else if (slot < asks.length && asks[slot] != 0) {
			asks[slot] = 0;
			requests.remove(slot);
		}
	}

	/** Asks `pass` again for the helpers the memo in `slot` asked for, in order. */
	public inline function replay(slot:Int, pass:compiler.ir.pipeline.IrFunctionPass):Void
		if (slot < asks.length && asks[slot] != 0)
			replayAt(slot, pass);

	function replayAt(slot:Int, pass:compiler.ir.pipeline.IrFunctionPass):Void {
		var asked = requests.get(slot);
		if (asked != null)
			for (request in asked)
				pass.request(request.kind, request.type, request.name);
	}

	/** The helpers the memo in `slot` asked for, or null. */
	public function asked(slot:Int):Null<Array<IrStageRequest>>
		return slot < asks.length && asks[slot] != 0 ? requests.get(slot) : null;

	/**
	 * The states of the stage's runs for `O(changed)` incremental propagation (`IrFunctionStages.run`), one per part and one for an
	 * unparted run, kept by the stage memos (`IrStageMemos.stageRuns`): when the next run receives the same function count and keys
	 * with only a few changed indices and no fact changes, only those indices are visited.
	 */
	final runs:IrWarmCache<IrStageRunState>;

	final siteOf:(String) -> Int;
	final runName:String;
	final unpartedSite:Int;
	final partSites:SymbolMap<Int> = new SymbolMap();

	function runSite(part:Null<String>):Int {
		if (part == null)
			return unpartedSite;
		var id = SymbolTable.intern(part), known = partSites.get(id);
		if (known == null) {
			known = siteOf(runName + PART_END + part);
			partSites.set(id, known);
		}
		return known;
	}

	/**
	 * The state of the run on `part` (null for an unparted run), made when there is none: the run changes it in place
	 * (`WrittenQueryKind.changeInPlace`).
	 */
	public function runState(part:Null<String>):IrStageRunState {
		var site = runSite(part), known = runs.get(site);
		if (known == null) {
			known = new IrStageRunState();
			runs.setAt(site, known);
		} else
			runs.changeInPlace(site);
		return known;
	}

	/** The state the last run on `part` left (null for an unparted run), without taking it; null for none. */
	public function lastRunState(part:Null<String>):Null<IrStageRunState>
		return runs.get(runSite(part));

	var lastFactTables:Null<IrWalkTables> = null;
	var lastFactObjects:Null<Array<compiler.ir.Ir.IrObject>> = null;
	var lastFactInterfaces:Null<Array<compiler.ir.Ir.IrInterface>> = null;
	var lastFactFlag:Bool = false;
	var hasFactFlag:Bool = false;
	var lastFactExtra:Null<Dynamic> = null;
	var lastLayoutPrint:Null<String> = null;

	public function sameTables(program:compiler.ir.Ir.IrProgram):Bool {
		var known = lastFactTables;
		if (known != null && known.holds(program))
			return true;
		lastFactTables = IrWalkTables.of(program);
		return false;
	}

	public function sameObjects(objects:Array<compiler.ir.Ir.IrObject>):Bool {
		var known = lastFactObjects;
		if (known != null && IrWalkTables.sameObjectList(known, objects))
			return true;
		lastFactObjects = objects.copy();
		return false;
	}

	public function sameInterfaces(interfaces:Array<compiler.ir.Ir.IrInterface>):Bool {
		var known = lastFactInterfaces;
		if (known != null && IrWalkTables.sameInterfaceList(known, interfaces))
			return true;
		lastFactInterfaces = interfaces.copy();
		return false;
	}

	public function sameFlag(value:Bool):Bool {
		if (hasFactFlag && lastFactFlag == value)
			return true;
		hasFactFlag = true;
		lastFactFlag = value;
		return false;
	}

	public function sameExtra(value:Dynamic):Bool {
		if (lastFactExtra != null && lastFactExtra == value)
			return true;
		lastFactExtra = value;
		return false;
	}

	/** Returns whether `layoutText` matches the previously observed layout print for this stage. */
	public function sameLayoutPrint(layoutText:String):Bool {
		if (lastLayoutPrint == layoutText)
			return true;
		lastLayoutPrint = layoutText;
		return false;
	}

	public function samePartFact(part:String, value:Int):Bool {
		var state = runState(part);
		if (state.hasPartFact && state.lastPartFact == value)
			return true;
		state.hasPartFact = true;
		state.lastPartFact = value;
		return false;
	}

	public function samePartFunctions(part:String, functions:Array<IrFunction>):Bool {
		var state = runState(part), known = state.lastPartFunctions;
		if (known != null && known.length == functions.length) {
			var allSame = true;
			for (i in 0...known.length)
				if (known[i] != functions[i]) {
					allSame = false;
					break;
				}
			if (allSame)
				return true;
		}
		state.lastPartFunctions = functions.copy();
		return false;
	}

	/** Holds the columns in as few bytes as their values fit, between builds. */
	public function narrow():Void {
		inputs.narrowTo(IrFunction.versionsGiven());
		summaries.narrow();
		asks.narrow();
		visits.narrow();
		for (keys in parts)
			keys.narrow();
	}

	/** The kinds' database: with `--check-reuse` a skipped scan still reads the slots, and fails on metadata it would clear. */
	final database:compiler.query.QueryDatabase;

	/** `functions.drops` when `pruneDroppedSlots` last ran: with no memo dropped since, it has nothing to clear. */
	var prunedDrops = 0;

	/**
	 * Clears slot metadata (`inputs`, `summaries`, `asks`, `requests`) for slots dropped by `sweep()` or rollback. It reads every
	 * slot of the stage, and runs for every stage after each build, so it does nothing when no memo was dropped since it last ran.
	 * A rollback asks for the scan whatever was dropped (`rolledBack`): a failed build may have recorded a slot it never
	 * verified.
	 */
	public function pruneDroppedSlots(rolledBack = false):Void {
		var limit = inputs.length;
		if (limit == 0)
			return;
		// `capacity` loads what a store holds lazily, which drops the memos it cannot keep: the count is read after it.
		var cap = functions.capacity(), drops = functions.drops;
		if (limit > cap)
			limit = cap;
		if (drops == prunedDrops && !rolledBack) {
			if (database.checkReuse)
				for (slot in 0...limit)
					if (functions.verifiedIn(slot) == 0
						&& (inputs[slot] != 0 || (slot < asks.length && asks[slot] != 0)))
						throw new compiler.core.InternalError('--check-reuse: ${functions.kindName} holds metadata of slot $slot, which has no memo and was not dropped');
			return;
		}
		prunedDrops = drops;
		for (slot in 0...limit)
			if (functions.verifiedIn(slot) == 0) {
				inputs[slot] = 0;
				if (slot < summaries.length)
					summaries[slot] = 0;
				if (slot < asks.length && asks[slot] != 0) {
					asks[slot] = 0;
					requests.remove(slot);
				}
			}
	}

	/** Clears non-transactional fact snapshots on rollback so a failed build's tables do not stay pinned. */
	public function clearFactSnapshot():Void {
		lastFactTables = null;
		lastFactObjects = null;
		lastFactInterfaces = null;
		lastFactFlag = false;
		hasFactFlag = false;
		lastFactExtra = null;
		lastLayoutPrint = null;
	}

	/** Lets go of every memo (`IrStageMemos.clear`). */
	public function clear():Void {
		functions.clear();
		inputs = new NarrowColumn();
		summaries = new NarrowColumn();
		hasSummaries = false;
		visits.clear();
		asks = new NarrowColumn();
		requests = [];
		hasRequests = false;
		parts.clear();
		sharedParts.clear();
		lastPartName = null;
		lastPartKeys = null;
		functionsByKey.truncate(0);
		lastFactTables = null;
		lastFactObjects = null;
		lastFactInterfaces = null;
		lastFactFlag = false;
		hasFactFlag = false;
		lastFactExtra = null;
		lastLayoutPrint = null;
	}
}
