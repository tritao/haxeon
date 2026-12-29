package compiler.ir.gen;

/** Converts compiler storage names into names suitable for source-level debugging. */
class DebugNames {
	/** Whether `name` has a source name (`sourceLocal` is not null), without making it. */
	public static function hasSourceLocal(name:String):Bool
		return StringTools.startsWith(name, "$l") ? name.contains(":") : !StringTools.startsWith(name, "$");

	/** Strips a `$l<number>:` binding prefix when present, otherwise returns `name` unchanged. */
	public static function stripLocalPrefix(name:String):String {
		if (StringTools.startsWith(name, "$l")) {
			var parts = name.splitOnce(":");
			if (parts != null)
				return parts.after;
		}
		return name;
	}

	public static function sourceLocal(name:String):Null<String> {
		if (StringTools.startsWith(name, "$l")) {
			var parts = name.splitOnce(":");
			return parts == null ? null : parts.after;
		}
		return StringTools.startsWith(name, "$") ? null : name;
	}
}
