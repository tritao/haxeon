package haxeon.ui.core;

/**
 * An object a description shares with others rather than holds as a value: a controller, a model. Two are equal when they
 * hold the same instance, so a description built again around the same object equals the last one (`ValueView`). A struct
 * cannot hold a class instance in its synthesized equality otherwise: a class has no value equality.
 *
 * `T` must be a class (an interface, a function): `equals` compares through `Dynamic`, which is identity for those but
 * value equality for a struct. The bound that would say so waits for bounded generic structs (docs/design/STRUCTS.md).
 */
struct Shared<T> implements Equatable {
	/** The shared object. */
	public final value:T;

	public function new(value:T)
		this.value = value;

	/** The same instance. */
	public function equals(other:Shared<T>):Bool
		return (value:Dynamic) == (other.value:Dynamic);
}
