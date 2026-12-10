package compiler.ir.reuse;

import compiler.ir.model.Ir.IrType;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionPass.IrStageRequest;
import compiler.query.QueryDatabase;

/**
 * What a rewrite reads about the program (`IrStageFacts`) and the helpers it asks for. In a session each read is a read of the
 * query being computed, the memo of what the stage makes of the function (`IrFunctionStages.run`); a compile without a session
 * reads the same facts, computed once per run, through the same reader.
 */
@:nullSafety(Strict)
class IrFactReader {
	final facts:Null<IrStageFacts>;
	final space:Int;
	final pass:IrFunctionPass;
	final database:Null<QueryDatabase>;

	/** When true, worker threads record `(kind, key)` fact reads locally instead of touching `IrStageFacts`/`QueryDatabase`. */
	final recordFacts:Bool;

	/** When false in recording mode, `read` records the dependency and returns 0 without calling `pass.fact`. */
	final evalFactValues:Bool;

	/** The ids of the stage's facts by kind and key, as `IrStageFacts.id` gave them, so a key is interned once per run. */
	final known:Array<Map<String, Int>> = [];

	/** Worker-local fact value cache and per-function deduplication tables (used only when `recordFacts` is true). */
	final localValues:Array<Int> = [];

	final localSeen:Array<Int> = [];
	var localStamp = 0;
	var factStart = 0;

	/** Flat per-worker buffers of recorded `(kind, key)` fact reads (populated only when `recordFacts` is true). */
	public final recordedKinds:Array<Int> = [];

	public final recordedKeys:Array<String> = [];

	var asked:Null<Array<IrStageRequest>> = null;

	/** Records without making the helpers: a check-mode rewrite whose result is compared, not used. */
	var checking = false;

	/**
	 * A reader for `pass`, which computes the facts and makes the helpers its rewrites ask for: of its space in `facts` (the run
	 * `IrStageFacts.run` started), recorded in `database` when there is one; without `facts`, each read is computed at once.
	 */
	public function new(pass:IrFunctionPass, facts:Null<IrStageFacts>, database:Null<QueryDatabase>,
			recordFacts:Bool = false, evalFactValues:Bool = true) {
		this.pass = pass;
		this.facts = facts;
		this.space = pass.space;
		this.database = database;
		this.recordFacts = recordFacts;
		this.evalFactValues = evalFactValues;
	}

	/** Whether this reader is running on a parallel memoized worker thread recording fact reads locally. */
	public inline function isRecording():Bool
		return recordFacts;

	/** The value of the stage's fact of `kind` and `key` (`IrFactSource.fact`). */
	public function read(kind:Int, key:String):Int {
		if (recordFacts) {
			while (known.length <= kind)
				known.push([]);
			var table = known[kind], lid = table.get(key);
			if (lid == null) {
				lid = localSeen.length;
				localSeen.push(0);
				if (evalFactValues)
					localValues.push(pass.fact(kind, key));
				table.set(key, lid);
			}
			if (localSeen[lid] != localStamp) {
				localSeen[lid] = localStamp;
				recordedKinds.push(kind);
				recordedKeys.push(key);
			}
			return evalFactValues ? localValues[lid] : 0;
		}
		var facts = this.facts;
		if (facts == null)
			return pass.fact(kind, key);
		while (known.length <= kind)
			known.push([]);
		var table = known[kind], id = table.get(key);
		if (id == null) {
			id = facts.id(space, kind, key);
			table.set(key, id);
		}
		return facts.read(database, id);
	}

	/** Asks for the helper of `kind` for `type` and `name` (`IrFunctionPass.request`). */
	public function request(kind:Int, type:IrType, ?name:String):Void {
		var list = asked;
		if (list == null)
			asked = list = [];
		list.push(new IrStageRequest(kind, type, name));
		if (!checking)
			pass.request(kind, type, name);
	}

	/** Starts the reads of one rewrite. */
	public function begin(checks:Bool):Void {
		asked = null;
		checking = checks;
		if (recordFacts) {
			localStamp++;
			factStart = recordedKinds.length;
		}
	}

	/** The helpers asked for since `begin`, or null. */
	public function requests():Null<Array<IrStageRequest>>
		return asked;

	/** Start offset in `recordedKinds`/`recordedKeys` for the function started by the last `begin`. */
	public inline function factOffset():Int
		return factStart;

	/** Number of unique facts recorded since the last `begin`. */
	public inline function factCount():Int
		return recordedKinds.length - factStart;
}
