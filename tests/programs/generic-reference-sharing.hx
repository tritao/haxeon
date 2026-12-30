import runtime.ValueText;
import std.collections.HashMap;

/** A value stored by value in the map's value array: its specialization is its own. */
struct Cell {
	public final x:Int;
	public final y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

class Apple {
	public final weight:Int;

	public function new(weight:Int)
		this.weight = weight;
}

class Pear {
	public final name:String;

	public function new(name:String)
		this.name = name;

	public function toString():String
		return 'Pear($name)';
}

/** A key a `Map` keeps in a `HashMap`: that map's storage keeps its exact value type, which the map's lowering reads. */
enum Shelf implements Hashable {
	Top;
	Row(index:Int);
}

/** A `@:generic` holder whose parameter is only stored, loaded and passed: every reference argument shares one class. */
@:generic
class Slot<T> {
	var items:Array<T>;

	public function new()
		items = [];

	public function put(value:T):Void
		items.push(value);

	public function at(index:Int):T
		return items[index];

	public function all():Array<T>
		return items.copy();

	public function same(index:Int, value:T):Bool
		return items[index] == value;

	public function describe():String
		return ValueText.of(items[0]);
}

/** A `@:generic` holder read and written from outside: its field and its method values cross the shared boundary too. */
@:generic
class Holder<T> {
	public var value:Null<T>;

	public function new(value:Null<T>)
		this.value = value;

	public function swap(next:T):Null<T> {
		var previous = value;
		value = next;
		return previous;
	}
}

/** Holds its parameter in a function type: a function would cross the shared class through an adapter, so it stays exact. */
@:generic
class Judge<T> {
	final same:(T, T) -> Bool;

	public function new(@:escaping same:(T, T) -> Bool)
		this.same = same;

	public function check(left:T, right:T):Bool
		return same(left, right);
}

/** Holds its parameter in a structure, so every argument keeps a class of its own. */
@:generic
class Boxed<T> {
	public final slot:{value:T};

	public function new(value:T)
		slot = {value: value};
}

/** Holds its parameter only as the argument of classes that keep it exact, so it stays exact as they do. */
@:generic
class Chain<T> {
	final boxed:Boxed<T>;
	final judge:Judge<T>;

	public function new(boxed:Boxed<T>, judge:Judge<T>) {
		this.boxed = boxed;
		this.judge = judge;
	}

	public function matches(value:T):Bool
		return judge.check(boxed.slot.value, value);
}

/**
 * Takes an array of its parameter from its caller. The shared class reads and writes its references in place; at `Dynamic` the
 * array may be a view of numbers, which only `Dynamic`'s own class reads.
 */
@:generic
class Listed<T> {
	final items:Array<T>;

	public function new(items:Array<T>)
		this.items = items;

	public function first():T
		return items[0];

	public function replaceFirst(value:T):Void
		items[0] = value;
}

interface Named {
	function name():String;
}

class Plum implements Named {
	public function new() {}

	public function name():String
		return "plum";
}

/** A class made from a shared instance: its base is the shared specialization, its override the argument's own type. */
class AppleSlot extends Slot<Apple> {
	public var added = 0;

	public function new()
		super();

	override public function put(value:Apple):Void {
		added += value.weight;
		super.put(value);
	}
}

function apples():Bool {
	var map = new HashMap<String, Apple>();
	map.set("a", new Apple(3));
	map.set("b", new Apple(4));
	var first = map.get("a");
	if (first == null || first.weight != 3)
		return false;
	var total = 0;
	for (apple in map.values())
		total += apple.weight;
	return total == 7 && map.size() == 2;
}

function pears():Bool {
	var map = new HashMap<String, Pear>();
	map.set("x", new Pear("conference"));
	var pear = map.get("x");
	var values:Array<Pear> = map.values();
	return pear != null && pear.name == "conference" && values[0] == pear && map.get("y") == null;
}

function texts():Bool {
	var map = new HashMap<String, String>();
	map.set("k", "v");
	var lists = new HashMap<String, Array<Int>>();
	lists.set("n", [1, 2]);
	var list = lists.get("n");
	return map.get("k") == "v" && list != null && list[1] == 2;
}

function scalars():Bool {
	var ints = new HashMap<String, Int>(), floats = new HashMap<String, Float>(), cells = new HashMap<String, Cell>();
	ints.set("i", 5);
	floats.set("f", 1.5);
	cells.set("c", new Cell(2, 3));
	var cell = cells.get("c");
	return ints.get("i") == 5 && floats.get("f") == 1.5 && cell != null && cell.x + cell.y == 5;
}

function slots():Bool {
	var apples = new Slot<Apple>(), pears = new Slot<Pear>(), texts = new Slot<String>(), ints = new Slot<Int>();
	var apple = new Apple(9);
	apples.put(apple);
	pears.put(new Pear("bosc"));
	texts.put("a" + "b");
	ints.put(7);
	var all:Array<Apple> = apples.all();
	// `==` on a shared parameter compares as the type does: identity for a class, text for a String.
	return apples.at(0).weight == 9 && all[0] == apple && apples.same(0, apple) && !apples.same(0, new Apple(9))
		&& texts.same(0, "ab") && pears.describe() == "Pear(bosc)" && texts.describe() == "ab" && ints.at(0) == 7
		&& ints.same(0, 7);
}

function holders():Bool {
	var holder = new Holder<Apple>(null);
	if (holder.value != null)
		return false;
	var first = new Apple(1);
	holder.value = first;
	var swap:Apple->Null<Apple> = holder.swap;
	var previous = swap(new Apple(2));
	var named = new Holder<Named>(new Plum()), anyValue = new Holder<Dynamic>("dynamic");
	var plum = named.value;
	return previous == first && holder.value != null && holder.value.weight == 2 && plum != null
		&& plum.name() == "plum"
		&& anyValue.value == "dynamic";
}

function nested():Bool {
	var subclass = new AppleSlot();
	subclass.put(new Apple(5));
	var asBase:Slot<Apple> = subclass;
	asBase.put(new Apple(6));
	var slots = new HashMap<String, Slot<Pear>>();
	var inner = new Slot<Pear>();
	inner.put(new Pear("comice"));
	slots.set("s", inner);
	var found = slots.get("s");
	var map:Map<String, Apple> = ["m" => new Apple(8)];
	var mapped = map.get("m");
	var shelves:Map<Shelf, Pear> = [Top => new Pear("top"), Row(2) => new Pear("row")];
	var direct = new HashMap<Shelf, Apple>();
	direct.set(Row(1), new Apple(1));
	var row = shelves.get(Row(2)), one = direct.get(Row(1));
	if (row == null || row.name != "row" || one == null || one.weight != 1 || shelves.toString().byteLength() == 0)
		return false;
	return subclass.added == 11 && subclass.at(1).weight == 6 && found != null && found == inner
		&& found.at(0).name == "comice"
		&& mapped != null && mapped.weight == 8;
}

function exact():Bool {
	var heavy = new Judge<Apple>((left, right) -> left.weight == right.weight);
	var chain = new Chain<Apple>(new Boxed<Apple>(new Apple(4)), heavy);
	return heavy.check(new Apple(1), new Apple(1)) && !heavy.check(new Apple(1), new Apple(2))
		&& chain.matches(new Apple(4)) && !chain.matches(new Apple(5));
}

function views():Bool {
	var ints = [1, 2], view:Array<Dynamic> = cast ints, numbers = new Listed<Dynamic>(view);
	numbers.replaceFirst(5);
	var pears = new Listed<Pear>([new Pear("a")]), texts = new Listed<String>(["x"]);
	pears.replaceFirst(new Pear("b"));
	texts.replaceFirst("y");
	return numbers.first() == 5 && ints[0] == 5 && pears.first().name == "b" && texts.first() == "y";
}

function main():Int
	return apples() && pears() && texts() && scalars() && slots() && holders() && nested() && exact()
		&& views() ? 42 : 1;
