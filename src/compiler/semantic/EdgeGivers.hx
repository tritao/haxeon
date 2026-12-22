package compiler.semantic;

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

	/** The record made afresh that this one adds to, or null for one made afresh. */
	public final base:Null<EdgeGivers>;

	/** The record this one was made over, whose own part joins this one when the walk ends; null once it has. */
	var over:Null<EdgeGivers>;

	/** While the walk records, by context, the subjects of the edges taken. */
	var taken:Null<Map<String, Map<String, Bool>>> = [];

	/** By giver, the edges it gave first, context and subject in turn. */
	final firsts:Map<String, Array<String>> = [];

	public function new(reached:Map<String, Bool>, ?over:EdgeGivers) {
		this.reached = reached;
		this.over = over;
		base = over == null ? null : over.base ?? over;
	}

	/** Notes that `giver` gives the edge of `subject` in `context`; whether none gave it before, so the walk follows it now. */
	public function take(context:String, subject:String, giver:String):Bool {
		var all = taken;
		if (all == null)
			throw new compiler.core.InternalError("an edge was taken after its walk ended");
		var subjects = all.get(context);
		if (subjects == null) {
			subjects = [];
			all.set(context, subjects);
		} else if (subjects.exists(subject))
			return false;
		subjects.set(subject, true);
		if (giver != "") {
			var list = firsts.get(giver);
			if (list == null) {
				list = [];
				firsts.set(giver, list);
			}
			list.push(context);
			list.push(subject);
		}
		return true;
	}

	/** Ends the walk's record, which lets go of what it took and takes in what the one it was made over adds to `base`. */
	public function done():EdgeGivers {
		taken = null;
		var before = over;
		over = null;
		if (before != null && before != base) {
			for (name in before.reached.keys())
				reached.set(name, true);
			for (name in before.types.keys())
				types.set(name, true);
			for (name in before.statics.keys())
				statics.set(name, true);
			for (giver => list in before.firsts) {
				var mine = firsts.get(giver);
				firsts.set(giver, mine == null ? list : list.concat(mine));
			}
		}
		return this;
	}

	/** Whether the walk followed `giver`, so that the record holds the edges it gave first. */
	public function followed(giver:String):Bool
		return reached.exists(giver) || base != null && base.reached.exists(giver);

	/** Whether the walk followed the declaration of the type `name`. */
	public function followedType(name:String):Bool
		return types.exists(name) || base != null && base.types.exists(name);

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
	public function gaveFirst(giver:String):Bool
		return firsts.exists(giver) || base != null && base.firsts.exists(giver);

	/** Whether `giver` still gives each edge it gave first, `gives` telling whether it gives an edge, by its context and subject. */
	public function keeps(giver:String, gives:(String, String) -> Bool):Bool {
		var list = firsts.get(giver);
		if (list != null) {
			var index = 0;
			while (index < list.length) {
				if (!gives(list[index], list[index + 1]))
					return false;
				index += 2;
			}
		}
		return base == null || base.keeps(giver, gives);
	}
}
