package std.schema.meta;

/** Declares inclusive numeric bounds (`min` and/or `max`, in base units for quantities) on a numeric field. */
@:annotation struct Range {
	public var min:Null<Float> = null;
	public var max:Null<Float> = null;
}
