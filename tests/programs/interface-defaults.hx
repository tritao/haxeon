// Interface default methods (ADR 0007 section 10): a class that neither declares nor inherits a default's method is given
// it, typed as its own with the interface's type parameters bound as the class implements the interface.
interface Source<T> {
	function next():Null<T>;

	/** Every element left, through `next`. */
	function drain():Array<T> {
		var taken:Array<T> = [];
		var value = next();
		while (value != null) {
			taken.push(value);
			value = next();
		}
		return taken;
	}

	function count():Int
		return drain().length;

	function each(visit:T->Void):Void {
		for (value in drain())
			visit(value);
	}

	/** A lambda in a default, which closes over the argument. */
	function sum(weight:T->Int):Int {
		var total = 0;
		each(value -> total += weight(value));
		return total;
	}
}

interface Named {
	function name():String;

	function greeting(?punctuation:String):String
		return "hi " + name() + (punctuation == null ? "" : punctuation);
}

/** Extends `Named`, keeping its default. */
interface Titled extends Named {
	function title():String;
}

/** Redeclares `Named.greeting` without a body: an implementing class writes its own. */
interface Formal extends Named {
	function greeting(?punctuation:String):String;
}

class Countdown implements Source<Int> {
	var left:Int;

	public function new(left:Int)
		this.left = left;

	public function next():Null<Int>
		return left == 0 ? null : left--;
}

/** Inherits `Countdown`'s copies. */
class Overriding extends Countdown {
	override public function count():Int
		return 100;
}

class Person implements Titled {
	public function new() {}

	public function name():String
		return "ada";

	public function title():String
		return "dr";
}

class Stiff implements Formal {
	public function new() {}

	public function name():String
		return "bo";

	public function greeting(?punctuation:String):String
		return "good day";
}

function main():Int {
	var source:Source<Int> = new Countdown(3);
	var drained = source.drain();
	if (drained.join(",") != "3,2,1")
		return 1;
	if (new Countdown(4).count() != 4)
		return 2;
	var overriding:Source<Int> = new Overriding(2);
	if (overriding.count() != 100)
		return 3;
	var sum = 0;
	new Overriding(4).each(value -> sum += value);
	if (sum != 10)
		return 4;
	if (new Countdown(3).sum(value -> value * 10) != 60)
		return 7;
	var named:Named = new Person();
	if (named.greeting("!") != "hi ada!" || new Person().greeting() != "hi ada")
		return 5;
	if ((new Stiff():Named).greeting() != "good day")
		return 6;
	return 42;
}
