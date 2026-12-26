package std.schema.meta;

/** Marks a `Float`, `Quantity`, or `Float`-backed scalar abstract field as a dimensioned HXON quantity. */
@:annotation struct Quantity {
	public var dimension:String;
	public var unit:Null<String> = null;
}
