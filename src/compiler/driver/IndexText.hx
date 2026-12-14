package compiler.driver;

/**
 * A text made from a map of names to numbers (a module's function indices or stable ids), kept while the map reads the same: a
 * session writes these side files after every build, and an edit seldom changes them. The maps it is given are not changed once
 * made, so it keeps the last one rather than a copy, and a build that gives that map again is found by identity.
 */
@:nullSafety(Strict)
class IndexText {
	var last:Null<Map<String, Int>> = null;
	var lastCount = 0;
	var text = "";

	public function new() {}

	/** `make(indices)`, or the text made last when `indices` has the same entries as the map it was made from. */
	public function of(indices:Map<String, Int>, make:Map<String, Int>->String):String {
		var previous = last;
		if (indices == previous)
			return text;
		var count = 0, same = previous != null;
		for (name => index in indices) {
			count++;
			if (same && previous != null && previous.get(name) != index)
				same = false;
		}
		last = indices;
		if (same && count == lastCount)
			return text;
		lastCount = count;
		text = make(indices);
		return text;
	}
}
