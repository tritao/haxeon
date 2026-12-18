package compiler.backend.hl.incremental;

/**
 * The index of each native and function of a plain build. A name keeps its index from build to build and a new one takes the next,
 * so what a build keeps of another calls its functions as it did. The indices of functions the build has no more stay unused:
 * sections name functions by key (`HlSectionWriter`), and what they write does not depend on the indices.
 */
@:nullSafety(Strict)
class HlFunctionSlots {
	/** The index of each name of this build. */
	public final indices:Map<String, Int>;

	final run:HlSlotRun;

	function new(indices:Map<String, Int>, run:HlSlotRun) {
		this.indices = indices;
		this.run = run;
	}

	/** Slots for `names`, which go on from `previous` unless most of the names it knows are gone. */
	public static function of(names:Array<String>, ?previous:HlFunctionSlots):HlFunctionSlots {
		var run = previous == null || previous.run.count > 2 * names.length ? new HlSlotRun() : previous.run;
		return new HlFunctionSlots([for (name in names) name => run.indexOf(name)], run);
	}

	/** Whether these slots and `other` give every name either has the same index. */
	public function continues(other:HlFunctionSlots):Bool
		return run == other.run;

	/** The names that only one of these slots and `other` has. */
	public function difference(other:HlFunctionSlots):Array<String> {
		if (indices == other.indices)
			return [];
		var names = [for (name in indices.keys()) if (!other.indices.exists(name)) name];
		for (name in other.indices.keys())
			if (!indices.exists(name))
				names.push(name);
		return names;
	}
}

/** Every name a run of slots gave an index. Its slots share it and it only grows, so a build that fails leaves nothing to undo. */
@:nullSafety(Strict)
private class HlSlotRun {
	final given:Map<String, Int> = [];

	public var count(default, null) = 0;

	public function new() {}

	public function indexOf(name:String):Int {
		var known = given.get(name);
		if (known != null)
			return known;
		var index = count++;
		given.set(name, index);
		return index;
	}
}
