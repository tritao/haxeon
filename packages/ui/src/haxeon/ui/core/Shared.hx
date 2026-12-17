package haxeon.ui.core;

/**
 * An object a description shares with others rather than holds as a value: a controller, a model. Two are equal when they
 * hold the same instance, so a description built again around the same object equals the last one
 * (`BuildContext.sameInputs`). A struct cannot hold a class instance in its synthesized equality otherwise: a class has no
 * value equality.
 *
 * `T` is a class, or an interface only classes implement (ADR 0013): `==` on it is identity.
 */
struct Shared<T:Reference> implements Equatable {
	/** The shared object. */
	public final value:T;

	/** A share of `value`. */
	public function new(value:T)
		this.value = value;

	/** The same instance. */
	public function equals(other:Shared<T>):Bool
		return value == other.value;
}
