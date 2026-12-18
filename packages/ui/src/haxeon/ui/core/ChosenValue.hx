package haxeon.ui.core;

/**
 * The state of a control whose caller gives its value: it shows the user's last choice until the caller gives a value
 * other than the one it last gave.
 */
class ChosenValue<T> implements Observable {
	/** What the control shows. */
	internal var value:T;

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:T;

	internal function new(value:T) {
		this.value = value;
		given = value;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:T):Void {
		if (haxeon.Equality.sameForChange(given, value)) return;
		given = value;
		this.value = value;
	}
}
