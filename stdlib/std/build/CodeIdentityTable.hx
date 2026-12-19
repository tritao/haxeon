package std.build;

/**
 * The code identity of every module the program was built from. The compiler rewrites the text between the markers on each
 * build ("module<TAB>identity" lines, one per module), so the table is always as current as the program; the identities
 * themselves are made by `compiler.modules.CodeIdentityTable`. Read it through `CodeIdentity`.
 */
class CodeIdentityTable {
	/** The table as the compiler wrote it: one `module<TAB>identity` line per module. */
	public static final data:String = /*IDENTITY-BEGIN*/"" /*IDENTITY-END*/;

	static var index:Null<Map<String, String>>;

	/** The code identity of the module `name`, or null when the program was not built from it. */
	public static function lookup(name:String):Null<String> {
		var known = index;
		if (known == null) {
			known = [];
			for (line in data.split("\n")) {
				var parts = line.split("\t");
				if (parts.length >= 2 && parts[0] != "")
					known.set(parts[0], parts.slice(1).join("\t"));
			}
			index = known;
		}
		return known.get(name);
	}
}
