package std.toml;

/** A field of a TOML table: its key and its value. */
struct TomlField {
	/** The field's key, unquoted. */
	public final name:String;

	/** The field's value. */
	public final value:TomlValue;

	/** The field named `name` with `value`. Build a table from fields with `TomlTable.of`, which refuses repeated names. */
	public function new(name:String, value:TomlValue) {
		this.name = name;
		this.value = value;
	}
}
