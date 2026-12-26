package std.schema.meta;

/** Marks a `String` (or `List<String>` / `Null<String>`) field as a block `#id` reference, optionally constrained to `kind`. */
@:annotation struct Reference {
	public var kind:Null<String> = null;
}
