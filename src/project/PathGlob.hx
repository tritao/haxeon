package project;

import compiler.core.Paths;

/**
 * A path pattern of a workspace file, matched against a path relative to the workspace: `*` stands for any characters of one path
 * segment, and `**` as a whole segment for any number of segments, at least one when it comes last (`core/**` is what lies below
 * `core`, not `core` itself). Everything else is literal.
 */
class PathGlob {
	/** The pattern with `/` separators, without a leading `./` or a trailing `/`. */
	public final pattern:String;

	/** Whether the pattern names a directory (`gen/Table.hx`), rather than a name found in any (`*.gen.hx`). */
	public final hasDirectory:Bool;

	final segments:Array<String>;

	public function new(text:String) {
		pattern = Paths.removeTrailingSlashes(Paths.normalize(StringTools.trim(text)));
		hasDirectory = pattern.contains("/");
		segments = pattern.split("/");
	}

	public function matches(path:String):Bool
		return pattern != "" && matchFrom(0, path.split("/"), 0);

	/** Whether the pattern has a `*`. */
	public function isWild():Bool
		return pattern.contains("*");

	/**
	 * Orders patterns from the most specific to the least: the longer text before the first `*`, then the more text that is not a
	 * `*`, then no `*` before `*` before `**`. Zero for two that say equally much.
	 */
	public static function compareSpecificity(left:PathGlob, right:PathGlob):Int {
		var a = left.specificity(), b = right.specificity();
		for (index in 0...a.length)
			if (a[index] != b[index])
				return b[index] - a[index];
		return 0;
	}

	function specificity():Array<Int> {
		var star = pattern.splitOnce("*");
		return [
			(star == null ? pattern : star.before).codePointCount(),
			StringTools.replace(pattern, "*", "").codePointCount(),
			star == null ? 2 : segments.indexOf("**") < 0 ? 1 : 0
		];
	}

	function matchFrom(segment:Int, names:Array<String>, name:Int):Bool {
		if (segment == segments.length)
			return name == names.length;
		if (segments[segment] == "**") {
			if (segment == segments.length - 1)
				return name < names.length;
			for (next in name...names.length + 1)
				if (matchFrom(segment + 1, names, next))
					return true;
			return false;
		}
		return name < names.length && matchesSegment(segments[segment], names[name])
			&& matchFrom(segment + 1, names, name + 1);
	}

	/** `*` in one segment: the text between stars must occur in order, the first at the start and the last at the end. */
	static function matchesSegment(pattern:String, name:String):Bool {
		var parts = pattern.split("*"), last = parts.length - 1;
		if (last == 0)
			return pattern == name;
		var prefixLength = parts[0].byteLength(), suffixLength = parts[last].byteLength();
		if (name.byteLength() < prefixLength + suffixLength || !StringTools.startsWith(name, parts[0])
			|| !StringTools.endsWith(name, parts[last]))
			return false;
		var bytes = name.utf8Bytes(),
			rest = name.slice(bytes.textIndex(prefixLength), bytes.textIndex(bytes.length - suffixLength));
		for (index in 1...last) {
			var split = rest.splitOnce(parts[index]);
			if (split == null)
				return false;
			rest = split.after;
		}
		return true;
	}
}
