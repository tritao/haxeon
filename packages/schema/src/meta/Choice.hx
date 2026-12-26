package std.schema.meta;

/** Lists comma-separated allowed string values for a `String` or `List<String>` field. */
@:annotation struct Choice {
	public var values:String;
}
