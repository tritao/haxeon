package std.json;

/** A field of a JSON object: its name and its value. */
struct JsonField {
	/** The field's name. */
	public final name:String;

	/** The field's value. */
	public final value:JsonValue;

	/** The field named `name` with `value`. Build an object from fields with `JsonObject.of`, which refuses repeated names. */
	public function new(name:String, value:JsonValue) {
		this.name = name;
		this.value = value;
	}
}
