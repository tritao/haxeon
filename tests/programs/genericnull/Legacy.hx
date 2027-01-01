package genericnull;

import genericnull.Strict.Node;
import genericnull.Strict.Sized;

/** Unchecked generics that give null where a node is declared (ADR 0041). */
@:nullSafety(Off)
class Legacy<T> {
	public function new() {}

	public function absent(value:T):Node
		return null;

	public static function statically<U>(value:U):Node
		return null;

	public function generic<U>(value:U):Node
		return null;
}

class Partly<T> {
	public function new() {}

	@:nullSafety(Off)
	public function absent(value:T):Node
		return null;
}

@:nullSafety(Off)
function moduleAbsent<T>(value:T):Node
	return null;

@:nullSafety(Off)
function bounded<T:Sized>(value:T):Node
	return null;
