package haxeon.ui;

/** Immutable radii of a box's four corners, in logical pixels. */
struct CornerRadii implements Hashable implements Diffable {
	/** The top-left corner's radius. */
	public final topLeft:Float;

	/** The top-right corner's radius. */
	public final topRight:Float;

	/** The bottom-right corner's radius. */
	public final bottomRight:Float;

	/** The bottom-left corner's radius. */
	public final bottomLeft:Float;

	/** Radii of the four corners, clockwise from the top left. */
	public function new(topLeft:Float, topRight:Float, bottomRight:Float, bottomLeft:Float) {
		this.topLeft = topLeft;
		this.topRight = topRight;
		this.bottomRight = bottomRight;
		this.bottomLeft = bottomLeft;
	}

	/** Every corner rounded by `radius`. */
	public static function all(radius:Float):CornerRadii return CornerRadii(radius, radius, radius, radius);

	/** The top corners rounded by `radius`, the bottom ones square. */
	public static function top(radius:Float):CornerRadii return CornerRadii(radius, radius, 0.0, 0.0);

	/** The bottom corners rounded by `radius`, the top ones square. */
	public static function bottom(radius:Float):CornerRadii return CornerRadii(0.0, 0.0, radius, radius);

	/** The left corners rounded by `radius`, the right ones square. */
	public static function left(radius:Float):CornerRadii return CornerRadii(radius, 0.0, 0.0, radius);

	/** The right corners rounded by `radius`, the left ones square. */
	public static function right(radius:Float):CornerRadii return CornerRadii(0.0, radius, radius, 0.0);

	/** Whether every corner is square. */
	public function isSquare():Bool return topLeft <= 0.0 && topRight <= 0.0 && bottomRight <= 0.0 && bottomLeft <= 0.0;

	/** The radii `amount` of the way from these to `target`, corner by corner. */
	public function interpolate(target:CornerRadii, amount:Float):CornerRadii
		return CornerRadii(topLeft + (target.topLeft - topLeft) * amount,
			topRight + (target.topRight - topRight) * amount, bottomRight + (target.bottomRight - bottomRight) * amount,
			bottomLeft + (target.bottomLeft - bottomLeft) * amount);
}
