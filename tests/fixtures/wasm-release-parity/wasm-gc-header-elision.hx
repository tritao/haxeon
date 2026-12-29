// Release Wasm GC drops the class id of a class only ever used as itself (`WasmGcHeaderElision`). Each class here but
// `Plain` is taken as something more general in one way, and must still be what it was; `Plain` and `Tree` never are.
import haxe.ds.ObjectMap;

class Tree {
	public var left:Null<Tree>;
	public var right:Null<Tree>;
	public var weight:Int;

	public function new(left:Null<Tree>, right:Null<Tree>) {
		this.left = left;
		this.right = right;
		weight = 1;
	}

	public function count():Int
		return weight + (left?.count() ?? 0) + (right?.count() ?? 0);
}

class Plain {
	public var next:Null<Plain>;
	public var value:Int;

	public function new(value:Int, next:Null<Plain>) {
		this.value = value;
		this.next = next;
	}
}

class AsDynamic {
	public var value:Int = 7;

	public function new() {}
}

class AsKey {
	public var value:Int;

	public function new(value:Int)
		this.value = value;
}

class Reflected {
	public var name:String = "reflected";
	public var inner:Inner = new Inner();

	public function new() {}
}

class Inner {
	public var depth:Int = 3;

	public function new() {}
}

class Thrown {
	public var code:Int = 11;

	public function new() {}
}

class Element {
	public var value:Int = 5;

	public function new() {}
}

class Bound {
	public var value:Int = 13;

	public function new() {}

	public function read():Int
		return value;
}

class Printed {
	public function new() {}

	public function toString():String
		return "printed!";
}

class Generic {
	public var value:Int = 17;

	public function new() {}
}

interface Named {
	function name():String;
}

class Implementor implements Named {
	public function new() {}

	public function name():String
		return "implementor";
}

class Base {
	public function new() {}

	public function id():Int
		return 1;
}

class Derived extends Base {
	override public function id():Int
		return 2;
}

function identity<T>(value:T):T
	return value;

function describe(value:Dynamic):String {
	if (Std.isOfType(value, Tree))
		return "tree";
	if (Std.isOfType(value, Plain))
		return "plain";
	if (Std.isOfType(value, AsDynamic))
		return "asDynamic";
	if (Std.isOfType(value, Element))
		return "element";
	if (Std.isOfType(value, Generic))
		return "generic";
	if (Std.isOfType(value, Named))
		return "named";
	if (Std.isOfType(value, Base))
		return "base";
	return "other";
}

function main() {
	var tree = new Tree(new Tree(null, null), new Tree(new Tree(null, null), null));
	Sys.println("tree " + tree.count() + " " + (tree.left == tree.right) + " " + (tree.left != null));
	var list:Null<Plain> = null;
	for (index in 0...100)
		list = new Plain(index, list);
	var sum = 0;
	while (list != null) {
		sum += list.value;
		list = list.next;
	}
	Sys.println("plain " + sum);

	var dynamicValue:Dynamic = new AsDynamic();
	Sys.println(describe(dynamicValue) + " " + dynamicValue.value);
	var type = Type.getClass(dynamicValue);
	if (type != null)
		Sys.println(Type.getClassName(type));

	var keys = new ObjectMap<AsKey, String>(), first = new AsKey(1), second = new AsKey(1);
	keys.set(first, "first");
	keys.set(second, "second");
	Sys.println(keys.get(first) + " " + keys.get(second) + " " + first.value);

	var reflected = new Reflected();
	Sys.println(Reflect.field(reflected, "name"));
	var inner:Dynamic = Reflect.field(reflected, "inner");
	Sys.println(Std.isOfType(inner, Inner) + " " + inner.depth);

	try {
		throw new Thrown();
	} catch (error:Thrown) {
		Sys.println("caught " + error.code);
	}

	var elements:Array<Element> = [new Element()];
	var loose:Array<Dynamic> = cast elements;
	Sys.println(describe(loose[0]) + " " + elements[0].value);

	var bound = new Bound(), read:Void->Int = bound.read;
	Sys.println("bound " + read());
	Sys.println(Std.string(new Printed()));
	Sys.println(describe(identity(new Generic())) + " " + identity(new Generic()).value);
	var named:Named = new Implementor();
	Sys.println(describe(named) + " " + named.name());
	var base:Base = new Derived();
	Sys.println(describe(base) + " " + base.id() + " " + Std.isOfType(base, Derived));
	Sys.println(describe(null) + " " + describe(3));
	Sys.exit(42);
}
