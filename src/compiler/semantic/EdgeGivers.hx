package compiler.semantic;

import compiler.core.NameIndex;
import std.Hashing;

/**
 * What gave first each edge a walk before lowering followed (docs/design/REACHABILITY_REUSE.md), which `DemandedBodies` and
 * `ProgramUnits` keep from their last walk afresh. Each walk is a least fixpoint over edges that only add, and what gives an edge
 * was reached before the edge was followed. So while everything the record lists as a giver is reached and still gives each edge it
 * gave first, the walk reaches all it reached, by induction over the order it reached them: an edit whose changed givers keep the
 * edges they gave first takes nothing out, whatever other edges it takes away.
 *
 * An edge is a subject read in a context (`take`): its kind, and what its meaning depends on besides the subject, such as the module
 * a name is read in. The giver `""` stands for a root that only an edit that makes the walk start afresh changes: its edges are
 * taken, so that no function counts as giving them first, but not listed. A walk that follows declarations names them as givers
 * too, and tells which of them it followed (`types`, `statics`). Made by one walk (`done`), never written after.
 *
 * A walk that only adds to what another reached makes a record over that one's (`base`), of the edges none gave before: what it
 * reached has its reason in what the first record's walk reached or in what this one did before, so the induction goes on. A
 * record stands on one made afresh, never on another: it takes in what that one adds (`done`).
 */
class EdgeGivers {
	/** What the walk reached, each of which it followed: the walk's own set. */
	public final reached:Map<String, Bool>;

	/**
	 * The types whose declarations the walk followed, and the static fields it read: givers that are no functions, which the walk
	 * notes as it follows them. A type is under the name its declaration holds, so that the record keeps no text of its own for it.
	 */
	public final types:Map<String, Bool> = [];

	public final statics:Map<String, Bool> = [];

	/** `@:using` extension owner names reached during a whole demand walk (`DemandedBodies`), seeded on incremental walks. */
	public final typeExtensions:Map<String, Bool> = [];

	/** The record made afresh that this one adds to, or null for one made afresh. */
	public final base:Null<EdgeGivers>;

	/** The record this one was made over, whose own part joins this one when the walk ends; null once it has. */
	var over:Null<EdgeGivers>;

	/** While the walk records, flat deduplication set of `(contextId, subject)` pairs already taken. */
	var taken:Null<EdgeTakenSet> = null;

	var ended = false;

	/** Context string table; index lookup `contextIndex` is cleared once `done()` finishes. */
	final contextNames:Array<String> = [];

	var contextIndex:Null<StringTableIndex> = null;

	/** By giver, the head edge index in the flat intrusive linked list below. */
	final giverNames:Array<String> = [];

	final giverHeads:Array<Int> = [];
	var giverIndex:Null<StringTableIndex> = null;

	/** Flat edge storage: `edgeContexts[i]` indexes `contextNames`, `edgePrev[i]` links to the giver's previous edge (-1 ends). */
	final edgeContexts:Array<Int> = [];

	final edgeSubjects:Array<String> = [];
	final edgePrev:Array<Int> = [];

	/**
	 * Units/functions cleanly removed from an extended record after verifying none of them gave an edge first. Immutable once
	 * `done()` completes so earlier records stay intact for transactional rollback.
	 */
	var pruned:Null<Map<String, Bool>> = null;

	public function new(reached:Map<String, Bool>, ?over:EdgeGivers, ?removed:Map<String, Bool>) {
		this.reached = reached;
		this.over = over;
		base = over == null ? null : over.base ?? over;
		if ((over != null && over.pruned != null) || removed != null) {
			var merged:Map<String, Bool> = [];
			if (over != null && over.pruned != null)
				for (name in over.pruned.keys())
					merged.set(name, true);
			if (removed != null)
				for (name in removed.keys())
					merged.set(name, true);
			pruned = merged;
		}
	}

	/**
	 * Returns a new record over this one's base with `added` functions joined to `reached` and `removed` non-giver functions
	 * dropped from `reached` (for `DemandedBodies`), sharing `types`, `statics`, `typeExtensions`, and firsts without mutating
	 * this record.
	 */
	public function withDemandedChanges(added:Null<Array<String>>, removed:Null<Map<String, Bool>>):EdgeGivers {
		var nextReached = reached.copy();
		if (added != null)
			for (name in added)
				nextReached.set(name, true);
		if (removed != null)
			for (name in removed.keys())
				nextReached.remove(name);
		var next = new EdgeGivers(nextReached, this, removed);
		for (name in types.keys())
			next.types.set(name, true);
		for (name in statics.keys())
			next.statics.set(name, true);
		for (name in typeExtensions.keys())
			next.typeExtensions.set(name, true);
		next.taken = null;
		next.ended = true;
		next.over = null;
		var mask = next.pruned;
		if (mask != null && added != null)
			for (name in added)
				mask.remove(name);
		return next;
	}

	function internContext(context:String):Int {
		var index = contextIndex;
		if (index == null)
			contextIndex = index = new StringTableIndex(contextNames);
		var id = index.find(context);
		if (id >= 0)
			return id;
		id = contextNames.length;
		contextNames.push(context);
		index.add(context, id);
		return id;
	}

	function addFirst(giver:String, contextId:Int, subject:String):Void {
		var index = giverIndex;
		if (index == null)
			giverIndex = index = new StringTableIndex(giverNames);
		var slot = index.find(giver);
		var prev = -1;
		if (slot < 0) {
			slot = giverNames.length;
			giverNames.push(giver);
			giverHeads.push(-1);
			index.add(giver, slot);
		} else
			prev = giverHeads[slot];
		var edge = edgeSubjects.length;
		edgeContexts.push(contextId);
		edgeSubjects.push(subject);
		edgePrev.push(prev);
		giverHeads[slot] = edge;
	}

	/** Notes that `giver` gives the edge of `subject` in `context`; whether none gave it before, so the walk follows it now. */
	public function take(context:String, subject:String, giver:String):Bool {
		if (ended)
			throw new compiler.core.InternalError("an edge was taken after its walk ended");
		var all = taken;
		if (all == null)
			taken = all = new EdgeTakenSet();
		var contextId = internContext(context);
		if (!all.insert(contextId, subject))
			return false;
		if (giver != "")
			addFirst(giver, contextId, subject);
		return true;
	}

	/** Ends the walk's record, which lets go of what it took and takes in what the one it was made over adds to `base`. */
	public function done():EdgeGivers {
		ended = true;
		taken = null;
		var before = over;
		over = null;
		var mask = pruned;
		if (mask != null)
			for (name in reached.keys())
				mask.remove(name);
		if (before != null && before != base) {
			for (name in before.reached.keys())
				if (mask == null || !mask.exists(name))
					reached.set(name, true);
			for (name in before.types.keys())
				types.set(name, true);
			for (name in before.statics.keys())
				statics.set(name, true);
			for (name in before.typeExtensions.keys())
				typeExtensions.set(name, true);
			for (slot in 0...before.giverNames.length) {
				var giver = before.giverNames[slot];
				if (mask != null && mask.exists(giver))
					continue;
				var edge = before.giverHeads[slot];
				while (edge >= 0) {
					var contextId = internContext(before.contextNames[before.edgeContexts[edge]]);
					addFirst(giver, contextId, before.edgeSubjects[edge]);
					edge = before.edgePrev[edge];
				}
			}
		}
		contextIndex = null;
		return this;
	}

	/** Whether the walk followed `giver`, so that the record holds the edges it gave first. */
	public function followed(giver:String):Bool {
		if (pruned != null && pruned.exists(giver))
			return false;
		return reached.exists(giver) || (base != null && base.followed(giver));
	}

	/** Whether the walk followed the declaration of the type `name`. */
	public function followedType(name:String):Bool
		return types.exists(name) || (base != null && base.types.exists(name));

	/** Whether the walk read the static field `name`. */
	public function followedStatic(name:String):Bool
		return statics.exists(name) || (base != null && base.statics.exists(name));

	/** The types whose declarations the walk followed. */
	public function typeNames():Array<String> {
		var names = [for (name in types.keys()) name];
		if (base != null)
			for (name in base.types.keys())
				if (!types.exists(name))
					names.push(name);
		return names;
	}

	/** Whether `giver` gave an edge first, which `keeps` then checks it still gives. */
	public function gaveFirst(giver:String):Bool {
		if (pruned != null && pruned.exists(giver))
			return false;
		var index = giverIndex;
		return (index != null && index.find(giver) >= 0) || (base != null && base.gaveFirst(giver));
	}

	/** Whether `giver` still gives each edge it gave first, `gives` telling whether it gives an edge, by its context and subject. */
	public function keeps(giver:String, gives:(String, String) -> Bool):Bool
		return keepsFiltered(giver, gives, pruned);

	function keepsFiltered(giver:String, gives:(String, String) -> Bool,
			ignored:Null<Map<String, Bool>>):Bool {
		var index = giverIndex;
		if (index != null) {
			var slot = index.find(giver);
			if (slot >= 0) {
				var edge = giverHeads[slot];
				while (edge >= 0) {
					var context = contextNames[edgeContexts[edge]], subject = edgeSubjects[edge];
					if ((ignored == null || context != "" || !ignored.exists(subject)) && !gives(context, subject))
						return false;
					edge = edgePrev[edge];
				}
			}
		}
		return base == null || base.keepsFiltered(giver, gives, ignored);
	}
}

private class StringTableIndex extends NameIndex {
	final strings:Array<String>;

	public function new(strings:Array<String>) {
		super();
		this.strings = strings;
	}

	function text(number:Int):String
		return strings[number];
}

private class EdgeTakenSet {
	static inline final INITIAL_CAPACITY = 64;

	var contextIds:Array<Int> = [];
	var subjects:Array<Null<String>> = [];
	var count = 0;

	public function new() {
		contextIds.resize(INITIAL_CAPACITY);
		subjects.resize(INITIAL_CAPACITY);
	}

	static inline function hash(contextId:Int, subject:String):Int {
		var mixed = (Hashing.hash(subject) ^ (contextId * 0x9e3779b1)) * -1640531535;
		return mixed ^ (mixed >>> 16);
	}

	public function insert(contextId:Int, subject:String):Bool {
		var mask = subjects.length - 1, at = hash(contextId, subject) & mask;
		while (true) {
			var existing = subjects[at];
			if (existing == null)
				break;
			if (contextIds[at] == contextId && existing == subject)
				return false;
			at = (at + 1) & mask;
		}
		if ((count + 1) * 3 > subjects.length * 2) {
			grow(subjects.length << 1);
			mask = subjects.length - 1;
			at = hash(contextId, subject) & mask;
			while (subjects[at] != null)
				at = (at + 1) & mask;
		}
		contextIds[at] = contextId;
		subjects[at] = subject;
		count++;
		return true;
	}

	function grow(newSize:Int):Void {
		var oldContexts = contextIds, oldSubjects = subjects;
		contextIds = [];
		contextIds.resize(newSize);
		subjects = [];
		subjects.resize(newSize);
		var mask = newSize - 1;
		for (i in 0...oldSubjects.length) {
			var subject = oldSubjects[i];
			if (subject == null)
				continue;
			var contextId = oldContexts[i], at = hash(contextId, subject) & mask;
			while (subjects[at] != null)
				at = (at + 1) & mask;
			contextIds[at] = contextId;
			subjects[at] = subject;
		}
	}
}
