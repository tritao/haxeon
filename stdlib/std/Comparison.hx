package std;

/** How values of a `Comparable` type are ordered. */
class Comparison {
	/**
	 * How `left` and `right` are ordered: negative when `left` comes first, positive when `right` does, 0 when they are
	 * equal. A `Float` NaN comes after every number and equals itself, so a sort is total.
	 */
	public static extern function compare<T:Comparable>(left:T, right:T):Int;

	/** The lesser of `left` and `right`; `left` when they are equal. */
	public static function min<T:Comparable>(left:T, right:T):T
		return std.Comparison.compare(right, left) < 0 ? right : left;

	/** The greater of `left` and `right`; `left` when they are equal. */
	public static function max<T:Comparable>(left:T, right:T):T
		return std.Comparison.compare(right, left) > 0 ? right : left;

	/** Sorts `values` in place in their order, keeping equal values in the order they had. */
	public static function sort<T:Comparable>(values:Array<T>):Void
		values.sort((left, right) -> std.Comparison.compare(left, right));
}
