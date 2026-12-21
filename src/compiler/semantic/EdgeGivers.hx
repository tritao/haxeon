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

	/** While the walk records, by context, the subjects of the edges taken. */
	var taken:Null<Map<String, Map<String, Bool>>> = [];

	/** By giver, the edges it gave first, context and subject in turn. */
	final firsts:Map<String, Array<String>> = [];

	public function new(reached:Map<String, Bool>)
		this.reached = reached;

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

	/** Ends the walk's record, which lets go of what it took. */
	public function done():EdgeGivers {
		taken = null;
		return this;
	}

	/** Whether the walk followed `giver`, so that the record holds the edges it gave first. */
	public inline function followed(giver:String):Bool
		return reached.exists(giver);

	/** Whether `giver` gave an edge first, which `keeps` then checks it still gives. */
	public inline function gaveFirst(giver:String):Bool
		return firsts.exists(giver);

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
		return true;
	}
}
