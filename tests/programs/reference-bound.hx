// ADR 0013: a class, an interface extending Reference, and a type parameter bounded by either satisfy T:Reference, and
// == on a T:Reference value is identity: two holders of one object are equal, of two equal-looking objects are not.

class Controller {
	public final id:Int;

	public function new(id:Int)
		this.id = id;
}

interface Model extends Reference {}

class ModelImpl implements Model {
	public function new() {}
}

struct Shared<T:Reference> implements Equatable {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function equals(other:Shared<T>):Bool
		return value == other.value;
}

class Box<T:Reference> {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function same(other:Box<T>):Bool
		return value == other.value;
}

function wrap<U:Reference>(value:U):Shared<U>
	return new Shared(value);

function main():Int {
	var a = new Controller(1), b = new Controller(1);
	if (!(new Shared(a) == new Shared(a)))
		return 1;
	if (new Shared(a) == new Shared(b))
		return 2;
	var model:Model = new ModelImpl();
	if (!(new Shared(model) == new Shared(model)))
		return 3;
	if (!new Box(a).same(new Box(a)) || new Box(a).same(new Box(b)))
		return 4;
	if (!(wrap(a) == wrap(a)) || wrap(a) == wrap(b))
		return 5;
	return 42;
}
