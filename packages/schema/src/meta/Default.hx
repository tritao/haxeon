package std.schema.meta;

/** Supplies an HXON default expression string (such as `"2400mm"` or `"#hall.width / 2"`) for a struct field. */
@:annotation struct Default {
	public var expression:String;
}
