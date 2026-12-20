package haxeon.ui;

/** One immutable axis policy encoded into a layout transaction. */
struct LayoutAxis implements Hashable implements Diffable {
	/** How the size is chosen: fit, grow, fixed or percent. */
	public final sizing:LayoutSizing;
	/** Exact value for FIXED, or the parent fraction for PERCENT. */
	public final value:Float;
	/** Minimum size for FIT/GROW. */
	public final min:Float;
	/** Maximum size for FIT/GROW; zero means unbounded. */
	public final max:Float;
	/** Relative share of extra space for GROW; ignored by other sizing modes. */
	public final growWeight:Float;

	function new(sizing:LayoutSizing = LayoutSizing.Fit, value:Float = 0.0,
			min:Float = 0.0, max:Float = 0.0, growWeight:Float = 1.0) {
		this.sizing = sizing;
		this.value = value;
		this.min = min;
		this.max = max;
		this.growWeight = growWeight;
	}

	/** The content's size, kept within `min` and `max` (0 for no maximum). */
	public static function fit(min:Float = 0.0, max:Float = 0.0):LayoutAxis
		return LayoutAxis(LayoutSizing.Fit, 0.0, min, max);

	/** The space left over, shared by `growWeight` among growing siblings, within `min` and `max`. */
	public static function grow(min:Float = 0.0, max:Float = 0.0, growWeight:Float = 1.0):LayoutAxis
		return LayoutAxis(LayoutSizing.Grow, 0.0, min, max, growWeight);

	/** Exactly `value` logical pixels. */
	public static function fixed(value:Float):LayoutAxis
		return LayoutAxis(LayoutSizing.Fixed, value);

	/** `value` (0 to 1) of the parent's size. */
	public static function percent(value:Float):LayoutAxis
		return LayoutAxis(LayoutSizing.Percent, value);

	/** Fills the parent's available size on this axis without consuming main-axis grow space. */
	public static function stretch():LayoutAxis
		return percent(1.0);

	/**
	 * This axis with its lengths multiplied by `size`: the value of a fixed axis, and the minimum and maximum. A percentage
	 * and a grow weight are not lengths and stay.
	 */
	public function scaledLengths(size:Float):LayoutAxis
		return LayoutAxis(sizing, sizing == LayoutSizing.Fixed ? value * size : value, min * size, max * size,
			growWeight);
}

/** How one axis of a node is sized: to its content, to the room left, to a fixed size, or to a share of its parent. */
enum LayoutSizing implements Hashable {
	/** The content's size (`LayoutAxis.fit`). */
	Fit;

	/** A share of the room left (`LayoutAxis.grow`). */
	Grow;

	/** A fixed size (`LayoutAxis.fixed`). */
	Fixed;

	/** A share of the parent's size (`LayoutAxis.percent`). */
	Percent;
}
