package compiler.ir.reuse;

import compiler.ir.IrFunction;
import compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;
import compiler.ir.reuse.IrStageMemos.IrKeptKey;

/** What a walk found of one function. */
enum IrLivenessState {
	/** Nothing the walk follows reaches the function: the prune removes it. */
	Unreached;

	/** The walk reaches the function, which keeps its body. */
	Reached;

	/**
	 * Only a call on a class nothing creates names the method: it keeps its class-table entry with a stub body
	 * (`IrEntryPrune.declarationStub`).
	 */
	DeclarationOnly;
}

/**
 * Whether each function is live after one whole-program walk, one value per function of the session's database
 * (docs/design/REACHABILITY_WALK.md, "Liveness per function"). The walk stays exact and whole-program (`IrTypeAwareWalk`, a kind
 * of its own, `IrWalkMemo`); what the stages after it read of it per function is this value: reached, kept as a declaration only,
 * or unreached. A walk that ran again puts every function's value (`publish`), and the database keeps last build's value and the
 * revision it changed at for each one put the same (early cutoff), so a walk that ran again because a reached body's edges
 * changed changes the liveness of no function, and an edit that makes a function live or dead changes the liveness of the
 * functions whose reach it changed and of no other.
 *
 * The whole-program readers (the entry prune, the dispatch walk's unreached set, the enum dispatch's filtered input) keep what they
 * made while no function's liveness changed since (`changedIn`), not while the walk's result is the same object.
 */
class IrLiveness {
	/** The declaration of the liveness after the walk `walkName`, a kind of the session's database. */
	public static function declaration(walkName:String):IrKeptKey<IrLivenessState>
		return new IrKeptKey<IrLivenessState>("ir-liveness " + walkName, (left, right) -> left == right,
			(state, _, output) -> output.int(switch state {
				case Unreached: 0;
				case Reached: 1;
				case DeclarationOnly: 2;
			}), (_, input) -> switch input.int() {
			case 1: Reached;
			case 2: DeclarationOnly;
			default: Unreached;
		});

	/** The liveness in `walk` of the function whose name is `sym`. */
	static function of(walk:IrWalkResult, sym:compiler.core.Symbol.SymbolId):IrLivenessState {
		return walk.reached.exists(sym) ? Reached : walk.declarationOnly.exists(sym) ? DeclarationOnly : Unreached;
	}

	final memos:IrStageMemos;
	final key:IrKeptKey<IrLivenessState>;

	/**
	 * Where the walk's last publish is kept (`IrStageMemos.livenessPublished`): a warm cache, as the functions' keys name values of
	 * the kind, so a rollback that drops memos leaves none, and a build not taken leaves the last taken build's or none.
	 */
	final site:Int;

	/**
	 * The revision of the last publish that changed the liveness of a function, or the functions it is of: a reader that kept what it
	 * made from the liveness at this revision keeps it while it is the same.
	 */
	public var changedIn(get, never):Int;

	function get_changedIn():Int {
		var last = memos.livenessPublished.get(site);
		return last == null ? 0 : last.changedIn;
	}

	/** The functions whose liveness the last publish changed, made live or dead, or that joined or left the program, in order. */
	public var changed(default, null):Array<String> = [];

	/** Whether the last publish put the functions' liveness, rather than finding the walk held over the same functions. */
	public var put(default, null) = false;

	public function new(memos:IrStageMemos, key:IrKeptKey<IrLivenessState>) {
		this.memos = memos;
		this.key = key;
		site = memos.warmSite(key.name());
	}

	/**
	 * Puts the liveness of each of `functions` (the walk's input, in order) that `walk` found. A walk held over the same functions
	 * puts nothing: its result is last build's, and so is every function's liveness.
	 */
	public function publish(functions:Array<IrFunction>, walk:IrWalkResult):Void {
		var database = memos.database,
			kind = key.of(memos),
			count = functions.length,
			last = memos.livenessPublished.get(site);
		var keys:Array<Int> = last == null ? [] : last.keys;

		var sameKeys = last != null && keys.length == count;
		if (sameKeys)
			for (index in 0...count)
				if (keys[index] != functions[index].symbol.functionKey()) {
					sameKeys = false;
					break;
				}
		if (sameKeys && last != null && walk == last.walk && !memos.checks) {
			put = false;
			changed = [];
			return;
		}
		if (!sameKeys && last != null && walk == last.walk && !memos.checks
			&& (count == keys.length + 1 || keys.length == count + 1)) {
			var prevLen = keys.length,
				prefixLen = 0,
				minLen = count < prevLen ? count : prevLen;
			while (prefixLen < minLen && functions[prefixLen].symbol.functionKey() == keys[prefixLen])
				prefixLen++;
			var suffixLen = 0, maxSuffix = minLen - prefixLen;
			while (suffixLen < maxSuffix
				&& functions[count - 1 - suffixLen].symbol.functionKey() == keys[prevLen - 1 - suffixLen])
				suffixLen++;
			var midCur = count - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
			if (midCur == 1 && midPrev == 0) {
				var added = functions[prefixLen],
					id = added.symbol.functionKey(),
					state = of(walk, added.symbol.symbolId());
				kind.put(database, id, state);
				if (kind.hasGrown())
					for (k in keys)
						kind.hold(database, kind.slotOf(k));
				var now = keys.copy();
				now.insert(prefixLen, id);
				memos.livenessPublished.setAt(site, {
					walk: walk,
					keys: now,
					changedIn: database.revision
				});
				put = true;
				changed = [added.name];
				return;
			} else if (midCur == 0 && midPrev == 1) {
				var removedId = keys[prefixLen];
				kind.put(database, removedId, Unreached);
				var now = keys.copy();
				now.splice(prefixLen, 1);
				if (kind.hasGrown())
					for (k in now)
						kind.hold(database, kind.slotOf(k));
				memos.livenessPublished.setAt(site, {
					walk: walk,
					keys: now,
					changedIn: database.revision
				});
				put = true;
				changed = [IrStageMemos.functionName(removedId)];
				return;
			}
		}
		// The functions published last, when this process published them over the database as it is: a function that joins the
		// program is new to its readers even when the kind still holds a value of it from before.
		var previous:Null<Map<Int, Bool>> = null;
		if (!sameKeys && last != null)
			previous = [for (known in keys) known => true];
		var made:Array<String> = [], now:Array<Int> = [];
		now.resize(count);
		for (index in 0...count) {
			var fn = functions[index],
				id = fn.symbol.functionKey(),
				state = of(walk, fn.symbol.symbolId()),
				before = kind.kept(id);
			now[index] = id;
			var known = sameKeys || (previous == null ? before != null : previous.exists(id));
			if (!known || before == null || before != state)
				made.push(fn.name);
			kind.put(database, id, state);
		}
		// A function that left the program is unreached, as it is to a build that never had it.
		if (previous != null) {
			var present:Map<Int, Bool> = [for (id in now) id => true];
			for (id in keys)
				if (!present.exists(id)) {
					made.push(IrStageMemos.functionName(id));
					kind.put(database, id, Unreached);
				}
		}
		if (memos.checks && sameKeys && last != null && walk == last.walk && made.length > 0)
			throw new compiler.core.InternalError('--check-reuse: the walk ${key.name()} was held, yet the liveness of '
				+ made.join(", ") + ' changed');
		memos.livenessPublished.setAt(site, {
			walk: walk,
			keys: now,
			changedIn: made.length > 0 || !sameKeys || last == null ? database.revision : last.changedIn
		});
		put = true;
		changed = made;
	}

	/** The liveness last put for the function `name`, or `Unreached` for one never put. */
	public function stateOf(name:String):IrLivenessState
		return key.of(memos).kept(compiler.ir.IrSymbol.of(name).functionKey()) ?? Unreached;

	/** The revision the liveness of the function `name` last changed at, 0 for one never put. */
	public function changedAt(name:String):Int {
		var kind = key.of(memos);
		return kind.valueChangedRevision(kind.slotOf(compiler.ir.IrSymbol.of(name).functionKey()));
	}
}

/** What a walk's last publish of the liveness left (`IrLiveness.publish`): its result, the functions' keys in order, and `changedIn`. */
typedef IrLivenessPublished = {
	final walk:IrWalkResult;
	final keys:Array<Int>;
	final changedIn:Int;
}
