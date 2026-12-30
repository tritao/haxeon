import compiler.Frontend;
import runtime.ValueText;

/**
 * A generic type with a concrete argument is accepted where the same type with a Dynamic argument is expected, and no more than
 * that. A `@:generic` class's instances are classes of their own, `G<Dynamic>` included, so there it is not accepted either.
 */
class GenericDynamicArgumentMain {
	static final prelude =
		'class Box<T> { public var value:T; public function new(value:T) this.value = value; }
class IntBox extends Box<Int> { public function new(value:Int) super(value); }
interface Source<T> { function next():T; }
class Counter implements Source<Int> { public function new() {} public function next():Int return 1; }
interface Store<K, V> { function get(key:K):V; }
class Key { public function new() {} }
@:generic class Table<K, V> implements Store<K, V> {
	var key:K; var value:V;
	public function new(key:K, value:V) { this.key = key; this.value = value; }
	public function get(key:K):V return value;
}
@:generic class Cell<T> { public var value:T; public function new(value:T) this.value = value; }
class IntCell extends Cell<Int> { public function new(value:Int) super(value); }
';

	static function accepts(body:String, message:String):Void {
		try {
			Frontend.compile(prelude + "function main():Int { " + body + " return 0; }");
		} catch (error:Dynamic) {
			throw message + ": " + ValueText.of(error);
		}
	}

	static function rejects(body:String, message:String, ?explained:String, code = "E1002"):Void {
		var failure:Null<String> = null;
		try {
			Frontend.compile(prelude + "function main():Int { " + body + " return 0; }");
		} catch (error:Dynamic) {
			failure = ValueText.of(error);
		}
		if (failure == null || !failure.contains(code) || explained != null && !failure.contains(explained))
			throw message + (failure == null ? ": it compiled" : ": " + failure);
	}

	static function main():Void {
		accepts("var box:Box<Dynamic> = new Box<Int>(1);", "a primitive argument");
		accepts("var box:Box<Dynamic> = new Box<String>('a');", "a reference argument");
		accepts("var box:Box<Dynamic> = new IntBox(1);", "through a base class that supplies the argument");
		accepts("var source:Source<Dynamic> = new Counter();", "through an implemented interface");
		accepts("var box:Null<Box<Dynamic>> = new Box<Int>(1);", "into a nullable");
		accepts("function take(box:Box<Dynamic>):Void {} take(new Box<Int>(1));", "as an argument");

		// Only a whole Dynamic argument on the expected side widens.
		rejects("var box:Box<String> = new Box<Int>(1);", "different concrete arguments");
		rejects("var box:Box<Int> = new Box<Dynamic>(1);",
			"Dynamic where a concrete argument is expected needs a cast");
		rejects("var box:Box<Array<Dynamic>> = new Box<Array<Int>>([1]);", "Dynamic nested inside an argument");

		// A `@:generic` class's instance is a class of its own: only an interface it implements or Dynamic holds any of them.
		var generic = "is @:generic, so each of its instances is a class of its own";
		accepts("var table:Table<Key, Int> = new Table<Key, Int>(new Key(), 1);", "the same @:generic instance");
		accepts("var store:Store<Key, Int> = new Table<Key, Int>(new Key(), 1);",
			"a @:generic instance as its interface");
		accepts("var store:Store<Dynamic, Dynamic> = new Table<Key, Int>(new Key(), 1);",
			"a @:generic instance as its interface in Dynamic");
		accepts("var value:Dynamic = new Table<Key, Int>(new Key(), 1);", "a @:generic instance as Dynamic");
		accepts("var cell:Cell<Int> = new IntCell(1);", "a subclass as its @:generic base's instance");
		accepts("var cell:Cell<Dynamic> = new Cell<Dynamic>(1);", "a @:generic instance in Dynamic as itself");
		rejects("var table:Table<Dynamic, Dynamic> = new Table<Key, Int>(new Key(), 1);",
			"a @:generic instance where its instance in Dynamic is expected", generic);
		rejects("var table:Table<Key, Dynamic> = new Table<Key, Int>(new Key(), 1);",
			"a @:generic instance where one Dynamic argument is expected", generic);
		rejects("var cell:Cell<Dynamic> = new Cell<String>('a');", "a reference argument of a @:generic class",
			generic);
		rejects("var cell:Cell<Dynamic> = new IntCell(1);", "a subclass of a @:generic instance", generic);
		rejects("function take(cell:Cell<Dynamic>):Void {} take(new Cell<Int>(1));",
			"a @:generic instance as an argument",
			generic, "E1009");
		rejects("var cell:Null<Cell<Dynamic>> = new Cell<Int>(1);", "a @:generic instance into a nullable", generic);
		rejects("var cell:Cell<Int> = new Cell<Dynamic>(1);", "Dynamic where a @:generic instance is expected");
		println("PASS: a Dynamic type argument accepts any argument, and nothing else widens");
	}
}
