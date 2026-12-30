// Release Wasm GC drops the class id of a class only ever used as itself (`WasmGcHeaderElision`). Each class here but
// `Plain` is taken as something more general in one way, and must still be what it was; `Plain` and `Tree` never are.
import runtime.DynamicAccess;
import runtime.ValueText;

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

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
	if ((value is Tree))
		return "tree";
	if ((value is Plain))
		return "plain";
	if ((value is AsDynamic))
		return "asDynamic";
	if ((value is Element))
		return "element";
	if ((value is Generic))
		return "generic";
	if ((value is Named))
		return "named";
	if ((value is Base))
		return "base";
	return "other";
}

function main() {
	var tree = new Tree(new Tree(null, null), new Tree(new Tree(null, null), null));
	println("tree " + tree.count() + " " + (tree.left == tree.right) + " " + (tree.left != null));
	var list:Null<Plain> = null;
	for (index in 0...100)
		list = new Plain(index, list);
	var sum = 0;
	while (list != null) {
		sum += list.value;
		list = list.next;
	}
	println("plain " + sum);

	var dynamicValue:Dynamic = new AsDynamic();
	println(describe(dynamicValue) + " " + dynamicValue.value);
	var type:Null<Class<Dynamic>> = cast runtime.ClassOf.classOf(dynamicValue);
	if (type != null)
		println(type.name);

	var keys = new Map<AsKey, String>(), first = new AsKey(1), second = new AsKey(1);
	keys.set(first, "first");
	keys.set(second, "second");
	println(keys.get(first) + " " + keys.get(second) + " " + first.value);

	var reflected = new Reflected();
	println(DynamicAccess.field(reflected, "name"));
	var inner:Dynamic = DynamicAccess.field(reflected, "inner");
	println((inner is Inner) + " " + inner.depth);

	try {
		throw new Thrown();
	} catch (error:Thrown) {
		println("caught " + error.code);
	}

	var elements:Array<Element> = [new Element()];
	var loose:Array<Dynamic> = cast elements;
	println(describe(loose[0]) + " " + elements[0].value);

	var bound = new Bound(), read:Void->Int = bound.read;
	println("bound " + read());
	println(ValueText.of(new Printed()));
	println(describe(identity(new Generic())) + " " + identity(new Generic()).value);
	var named:Named = new Implementor();
	println(describe(named) + " " + named.name());
	var base:Base = new Derived();
	println(describe(base) + " " + base.id() + " " + (base is Derived));
	println(describe(null) + " " + describe(3));
	exit(42);
}
