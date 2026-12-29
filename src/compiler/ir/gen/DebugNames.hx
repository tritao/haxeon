package compiler.ir.gen;

/** Converts compiler storage names into names suitable for source-level debugging. */
class DebugNames {
	/** Whether `name` has a source name (`sourceLocal` is not null), without making it. */
	public static function hasSourceLocal(name:String):Bool
		return name.startsWith("$l") ? name.contains(":") : !name.startsWith("$");

	/** Strips a `$l<number>:` binding prefix when present, otherwise returns `name` unchanged. */
	public static function stripLocalPrefix(name:String):String {
		if (name.startsWith("$l")) {
			var parts = name.splitOnce(":");
			if (parts != null)
				return parts.after;
		}
		return name;
	}

	public static function sourceLocal(name:String):Null<String> {
		if (name.startsWith("$l")) {
			var parts = name.splitOnce(":");
			return parts == null ? null : parts.after;
		}
		return name.startsWith("$") ? null : name;
	}
}
