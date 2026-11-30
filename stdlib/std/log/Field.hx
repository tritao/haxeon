package std.log;

/** A named value a record carries beside its message, written `key=value`. */
struct Field {
	/** The field's name. */
	public final key:String;

	/** The field's value, as text. */
	public final value:String;

	/** The field `key` with `value`, as interpolation writes it. */
	public function new(key:String, value:String) {
		this.key = key;
		this.value = value;
	}
}
