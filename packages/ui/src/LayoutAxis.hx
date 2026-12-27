package haxeon.ui;

/** One immutable axis policy encoded into a layout transaction. */
struct LayoutAxis implements Hashable implements Diffable {
	/** How the size is chosen: fit, grow, fixed or percent. */
	public final sizing:LayoutSizing;
	/**
	 * Exact value for FIXED, the parent fraction for PERCENT, or for GROW the basis it starts from along its parent's flow
	 * (negative: its content's size).
	 */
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

	/**
	 * The space left over, shared by `growWeight` among growing siblings, within `min` and `max`. Along its parent's flow
	 * it grows from `basis`, as CSS `flex-basis`, when that is zero or more, and from its content's size otherwise; one
	 * that would be left smaller than its content's minimum takes the minimum instead. `grow(0, 0, 1, 0)` siblings share
	 * a row equally whatever their content.
	 */
	public static function grow(min:Float = 0.0, max:Float = 0.0, growWeight:Float = 1.0,
			basis:Float = -1.0):LayoutAxis
		return LayoutAxis(LayoutSizing.Grow, basis, min, max, growWeight);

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
	 * This axis with its lengths multiplied by `size`: the value of a fixed axis, a grow basis, and the minimum and
	 * maximum. A percentage, a basis from content and a grow weight are not lengths and stay.
	 */
	public function scaledLengths(size:Float):LayoutAxis
		return LayoutAxis(sizing, sizing == LayoutSizing.Fixed || (sizing == LayoutSizing.Grow && value >= 0.0) ? value
			* size : value, min * size, max * size, growWeight);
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
