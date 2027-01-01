package genericnull;

/** Strict generics, specialized from `generic-null-safety-boundary.hx`: their bodies are checked as this module declares. */
class Node {
	public var value:Int = 1;
	public var next:Node;

	public function new()
		this.next = this;
}

interface Sized {
	function size():Int;
}

class One implements Sized {
	public function new() {}

	public function size():Int
		return 1;
}

class Box<T> {
	public function new() {}

	public function checked(value:T, found:Dynamic):Node
		return cast found;

	public static function statically<U>(value:U, found:Dynamic):Node
		return cast found;
}

function checked<T>(value:T, found:Dynamic):Node
	return cast found;

/** Typed again for its type argument, whose members the bound reaches, rather than elaborated. */
function constrained<T:Sized>(value:T, found:Dynamic):Node
	return cast found;

/** Typed again for the collection passed, whose loop takes its form. */
function iterated<T>(values:Iterable<T>, found:Dynamic):Node
	return cast found;
