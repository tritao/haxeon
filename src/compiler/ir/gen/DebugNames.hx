package compiler.ir.gen;

/** Converts compiler storage names into names suitable for source-level debugging. */
@:nullSafety(Strict)
class DebugNames {
	/** Whether `name` has a source name (`sourceLocal` is not null), without making it. */
	public static function hasSourceLocal(name:String):Bool
		return StringTools.startsWith(name, "$l") ? name.indexOf(":") >= 0 : !StringTools.startsWith(name, "$");

	/** Strips a `$l<number>:` binding prefix when present, otherwise returns `name` unchanged. */
	public static function stripLocalPrefix(name:String):String {
		if (StringTools.startsWith(name, "$l")) {
			var separator = name.indexOf(":");
			if (separator >= 0)
				return name.substr(separator + 1);
		}
		return name;
	}

	public static function sourceLocal(name:String):Null<String> {
		if (StringTools.startsWith(name, "$l")) {
			var separator = name.indexOf(":");
			return separator < 0 ? null : name.substr(separator + 1);
		}
		return StringTools.startsWith(name, "$") ? null : name;
	}
}
