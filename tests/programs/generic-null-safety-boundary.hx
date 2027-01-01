/**
 * A specialization of a generic is null-checked as its declaring module states, whichever module asks for it: a null from an
 * unchecked one, passed on by this strict code to a place declared non-null, traps where it is read (ADR 0041), and a strict
 * one rejects a null Dynamic where its result is declared non-null.
 */
import genericnull.Legacy;
import genericnull.Strict;
import genericnull.Strict.Node;
import genericnull.Strict.One;

function parameter(node:Node):Int
	return node.value;

function present(node:Node):Int
	return node.next.value;

function traps(action:() -> Int):Bool {
	#if wasm
	return true;
	#else
	try {
		action();
		return false;
	} catch (_:Dynamic) {
		return true;
	}
	#end
}

function main():Int {
	final node = new Node(), found:Dynamic = node, nothing:Dynamic = null;
	if (parameter(Strict.checked(1, found)) != 1 || new Box<Int>().checked(1, found).value != 1) return 1;
	if (!traps(() -> parameter(Legacy.moduleAbsent(1)))) return 2;
	if (!traps(() -> present(new Legacy<Int>().absent(1)))) return 3;
	if (!traps(() -> parameter(Legacy.statically(1)))) return 4;
	if (!traps(() -> parameter(new Legacy<String>().generic(1)))) return 5;
	if (!traps(() -> present(new Partly<Int>().absent(1)))) return 6;
	// The strict specializations check the Dynamic themselves: nothing here reads what they return.
	if (!traps(() -> {
		Strict.checked(1, nothing);
		0;
	})) return 7;
	if (!traps(() -> {
		new Box<Int>().checked(1, nothing);
		0;
	})) return 8;
	if (!traps(() -> {
		Box.statically(1, nothing);
		0;
	})) return 9;
	if (parameter(Strict.constrained(new One(), found)) != 1 || parameter(Strict.iterated([1], found)) != 1) return 10;
	if (!traps(() -> parameter(Legacy.bounded(new One())))) return 11;
	if (!traps(() -> {
		Strict.constrained(new One(), nothing);
		0;
	})) return 12;
	if (!traps(() -> {
		Strict.iterated([1], nothing);
		0;
	})) return 13;
	return 42;
}
