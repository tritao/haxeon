package haxeon.ui.core;

/**
 * A child view a description holds. Two are equal when both views are `Equatable` and equal (struct descriptions,
 * compared by value), or are the same view: a description holding a child keeps its body when the child is described
 * again alike, and a class description still only when it is the same instance.
 */
struct Child implements Equatable {
	/** The view. */
	public final view:View;

	/** `view` as a child. */
	public function new(view:View) {
		this.view = view;
	}

	/** Whether `other` holds the same child (`same`). */
	public function equals(other:Child):Bool
		return same(view, other.view);

	/** Whether `a` and `b` describe the same child: equal `Equatable` values, or one view. */
	public static function same(a:Null<View>, b:Null<View>):Bool {
		if (a == b) return true;
		if (a == null || b == null) return false;
		if (a is Equatable && b is Equatable) {
			var before:Equatable = cast a, after:Equatable = cast b;
			return before == after;
		}
		return false;
	}
}
