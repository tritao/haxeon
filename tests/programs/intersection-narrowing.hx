// A test for an interface narrows without losing what the value already was: a Base that is a Named has the members of both and
// converts to both, without a cast, in every form a condition takes, and so does a value of one interface that tests as another.
// Each expectation is numbered; the exit code is the first that fails.

interface Named {
	var label(get, never):String;
	function name():String;
}

interface Sized {
	function size():Int;
}

interface Tagged extends Named {
	function tag():Int;
}

interface Walk {
	var step:Int;
	function iterator():Iterator<Int>;
	function keyValueIterator():KeyValueIterator<Int, Int>;
}

class Base {
	public var weight:Int;
	public final id:Int;
	public var next:Null<Base> = null;
	public var doubled(get, set):Int;

	public function new(id:Int, weight:Int) {
		this.id = id;
		this.weight = weight;
	}

	function get_doubled():Int
		return weight * 2;

	function set_doubled(value:Int):Int {
		weight = value >> 1;
		return value;
	}

	public function heavier(than:Int):Bool
		return weight > than;

	// `this` keeps its own members, those written without it too.
	public function described():String {
		if (this is Named)
			return this.name() + weight + (heavier(1) ? "+" : "-") + this.id + own(this);
		return "base" + weight;
	}

	function own(value:Named):String
		return value.name().utf8Bytes().slice(0, 1);
}

class Both extends Base implements Tagged implements Sized {
	public var label(get, never):String;

	public function new(id:Int, weight:Int)
		super(id, weight);

	function get_label():String
		return "L" + id;

	public function name():String
		return "both";

	public function size():Int
		return 10;

	public function tag():Int
		return 7;
}

// Has the interfaces' members without being a Base.
class Alone implements Named implements Sized {
	public var label(get, never):String;

	public function new() {}

	function get_label():String
		return "A";

	public function name():String
		return "alone";

	public function size():Int
		return 1;
}

class Path extends Base implements Walk {
	public var step:Int = 5;

	public function iterator():Iterator<Int>
		return [1, 2, 3].iterator();

	public function keyValueIterator():KeyValueIterator<Int, Int>
		return [0 => 5, 2 => 3].keyValueIterator();
}

class Holder {
	public var held:Base;
	public final kept:Base;
	public final items:Array<Base>;
	public static var shared:Base = new Both(8, 8);

	public function new(held:Base) {
		this.held = held;
		kept = held;
		items = [held];
	}
}

abstract Ref(Base) from Base {
	public function weight():Int
		return this.weight;
}

function weightOf(base:Base):Int
	return base.weight;

function nameOf(named:Named):String
	return named.name();

function maybeWeight(base:Null<Base>):Int
	return base == null ? -1 : base.weight;

function weightOfBound<T:Base>(value:T):Int
	return value.weight;

function nameOfBound<T:Named>(value:T):String
	return value.name();

function members(x:Base):String {
	if (x is Named)
		return x.name() + x.weight + x.label + x.id + x.heavier(2) + x.doubled;
	return "no";
}

function conversions(x:Base):Int {
	if (!(x is Named))
		return -1;
	final base:Base = x, named:Named = x, maybe:Null<Base> = x;
	final bases:Array<Base> = [x], names:Array<Named> = [x], byId:Map<Int, Base> = [1 => x];
	bases.push(x);
	byId.set(2, x);
	return weightOf(x) + nameOf(x).byteLength() + maybeWeight(x) + weightOfBound(x) + nameOfBound(x).byteLength()
		+ base.weight
		+ named.name().byteLength() + (maybe == null ? 1000 : maybe.weight) + bases.length + names.length
		+ (byId[2] == x ? 1 : 1000);
}

function returned(x:Base):Base {
	if (x is Named && x.name() == "both")
		return x;
	return new Base(0, 0);
}

function writes(x:Base):Int {
	if (x is Named) {
		x.weight = 5;
		x.weight += 2;
		x.weight++;
		x.doubled = 30;
		x.doubled += 2;
		x.next = x;
		final next = x.next;
		return x.name().byteLength() + x.weight + (next == null ? 1000 : next.weight);
	}
	return -1;
}

function interfaces(x:Named):Int {
	if (x is Sized && x.name() != "none")
		return x.size() + x.name().byteLength() + (x is Tagged ? x.tag() + x.size() + x.label.byteLength() : 0);
	return -1;
}

// Three types, then the class that says all of them.
function chained(x:Base):Int {
	if (x is Named && x is Sized) {
		var total = x.size() + x.name().byteLength() + x.weight;
		if (x is Base)
			total += x.size() + weightOf(x);
		if (x is Both) {
			final both:Both = x;
			total += both.tag() + x.tag();
		}
		return total;
	}
	return -1;
}

// An interface's value that tests as a class.
function classOf(x:Named):Int
	return x is Base ? x.weight + x.name().byteLength() : -1;

function either(x:Base):Bool
	return !(x is Named) || x.name().byteLength() == 4 && x.weight > 0;

function nullable(x:Null<Base>):Int {
	if (x is Named)
		return x.weight + x.name().byteLength();
	return x == null ? -2 : -1;
}

function cases(x:Base):String
	return switch x {
		case y is Sized if (y.size() + y.weight > 12): y.size() + ":" + y.weight + ":" + weightOf(y);
		case y is Named: y.name() + y.weight + y.id;
		case y: "base" + y.weight;
	};

function caseStatement(x:Named):Int {
	switch x {
		case y is Base:
			final copy = y;
			return y.weight + y.name().byteLength() + copy.name().byteLength() + copy.id;
		case y is Sized:
			return y.size() + y.name().byteLength();
		case _:
			return -1;
	}
}

function closures(x:Base):Int {
	if (x is Named) {
		final inner = () -> {
			final deeper = () -> x.weight + x.name().byteLength();
			return deeper() + weightOf(x) + nameOf(x).byteLength();
		};
		return inner();
	}
	return -1;
}

function comprehension(list:Array<Base>):Int {
	final names = [for (x in list) if (x is Named) x.name() + x.weight];
	final found:Array<Base> = [for (x in list) if (x is Named && x.weight > 1) x];
	final named = [for (x in list) if (x is Named) x];
	final typed:Array<Named> = named;
	return names.join(",").byteLength() + found.length * 100 + typed.length * 1000;
}

function branches(x:Base, other:Base):Int {
	if (x is Named) {
		final chosen = x.weight > 1 ? x : other, reversed = x.weight > 1 ? other : x;
		final both = [x, other], bothReversed = [other, x];
		final switched = switch x.weight {
			case 3: x;
			case _: other;
		};
		return chosen.weight * 1000 + reversed.weight * 100 + both.length + bothReversed.length + switched.weight;
	}
	return -1;
}

function fields(holder:Holder):Int {
	var total = 0;
	if (holder.held is Named)
		total += holder.held.weight + holder.held.name().byteLength();
	if (holder.kept is Named) {
		weightOf(holder.kept);
		total += holder.kept.weight + holder.kept.name().byteLength() + weightOf(holder.kept);
	}
	if (Holder.shared is Named)
		total += Holder.shared.weight + Holder.shared.name().byteLength();
	if (holder.items[0] is Named)
		total += holder.items[0].weight + holder.items[0].name().byteLength();
	final map = ["a" => holder.held];
	final entry = map["a"];
	if (entry is Named)
		total += entry.weight + entry.name().byteLength();
	return total;
}

// A test holds until its value is written, and what both branches prove holds after them.
function written(start:Base, other:Base, flag:Bool):Int {
	var x = start, total = 0;
	if (x is Named) {
		final copy = x;
		total += copy.weight + copy.name().byteLength();
		x = other;
		total += x.weight;
	}
	if (flag) {
		if (!(x is Named))
			return total;
	} else if (!(x is Named))
		return -total;
	total += x.weight + x.name().byteLength();
	while (x is Named && total < 100) {
		total += x.name().byteLength() + x.weight;
		final next = x.next;
		x = next ?? new Base(0, 50);
	}
	return total;
}

function generic<T:Base>(value:T, sink:Array<T>):Int {
	if (value is Named) {
		sink.push(value);
		return value.weight + value.name().byteLength() + weightOf(value);
	}
	return -1;
}

function open<T>(value:T, sink:Array<T>):Int {
	if (value is Sized)
		sink.push(value);
	return sink.length;
}

function structure(value:{var weight:Int;
}):Int return value is Named ? value.weight + value.name().byteLength() : -1;

function wrapped(value:Ref):Int
	return value is Named ? value.weight() + value.name().byteLength() : -1;

function same(x:Base, y:Base):Bool
	return x is Named && x == y && y == x;

// A loop walks a value by the iterator of either type, and a write reaches the members of both.
function walks(x:Base):Int {
	if (!(x is Walk))
		return -1;
	var total = 0;
	for (step in x)
		total += step * x.weight;
	for (step in [for (step in x) step * x.weight])
		total += step * 100;
	for (from => to in x)
		total += from * to * 1000;
	return total + [for (step in x) step => x.weight].size() * 10000 + [for (from => to in x) to].length * 100000;
}

function walksAsWalk(x:Walk):Int {
	var total = 0;
	if (x is Base)
		for (step in x)
			total += step * x.weight;
	return total;
}

function updates(x:Base):Int {
	if (!(x is Walk))
		return -1;
	x.step = 7;
	x.step++;
	x.weight = 10;
	x.weight += x.step;
	x.doubled = 6;
	x.doubled += 2;
	return x.step * 10 + x.weight;
}

// A method read as a value, a loop's condition, a caught exception and a local a closure writes.
function elsewhere(x:Base):Int {
	try {
		if (!(x is Named))
			throw "not named";
		final heavier = x.heavier, name = x.name;
		var count = heavier(1) ? name().byteLength() : 0, held:Base = x;
		while (x is Named && count < x.weight + x.name().byteLength())
			count++;
		held = x;
		final reset = () -> held = x;
		if (held is Named)
			count += held.weight * 100 + held.name().byteLength() * 1000;
		reset();
		return count;
	} catch (_:Exception)
		return -1;
}

function main():Int {
	final both = new Both(1, 3), base = new Base(2, 1), alone = new Alone();
	if (members(both) != "both3L11true6" || members(base) != "no")
		return 1;
	if (conversions(both) != 3 + 4 + 3 + 3 + 4 + 3 + 4 + 3 + 2 + 1 + 1 || conversions(base) != -1)
		return 2;
	if (returned(both) != both || returned(base).id != 0)
		return 3;
	if (writes(new Both(1, 3)) != 4 + 16 + 16 || writes(base) != -1)
		return 4;
	if (interfaces(both) != 10 + 4 + 7 + 10 + 2 || interfaces(alone) != 6)
		return 5;
	if (chained(both) != 10 + 4 + 3 + 10 + 3 + 14 || chained(base) != -1)
		return 6;
	if (classOf(both) != 7 || classOf(alone) != -1)
		return 7;
	if (!either(both) || !either(base) || nullable(both) != 7 || nullable(base) != -1 || nullable(null) != -2)
		return 8;
	if (cases(both) != "10:3:3" || cases(new Both(5, 2)) != "both25" || cases(base) != "base1")
		return 9;
	if (caseStatement(both) != 3 + 4 + 4 + 1 || caseStatement(alone) != 6)
		return 10;
	if (closures(both) != 14 || closures(base) != -1)
		return 11;
	if (comprehension([both, base, both]) != 11 + 200 + 2000)
		return 12;
	if (branches(both, base) != 3000 + 100 + 4 + 3 || branches(base, both) != -1)
		return 13;
	if (fields(new Holder(both)) != 7 + 10 + 12 + 7 + 7 || fields(new Holder(base)) != 12)
		return 14;
	if (written(both, base, true) != 8 || written(both, base, false) != -8
		|| written(both, new Both(3, 9), true) != 7 + 9 + 13 + 13 || written(base, base, true) != 0)
		return 15;
	final sink:Array<Both> = [], bases:Array<Base> = [];
	if (generic(both, sink) != 10 || sink[0] != both || generic(base, bases) != -1)
		return 16;
	if (open(both, sink) != 2 || open(1, [2]) != 1 || open(base, bases) != 0)
		return 17;
	if (structure(both) != 7 || structure(base) != -1 || wrapped(both) != 7 || wrapped(base) != -1)
		return 18;
	if (!same(both, both) || same(both, base) || same(base, base))
		return 19;
	if (both.described() != "both3+1b" || base.described() != "base1")
		return 20;
	final path = new Path(4, 3);
	if (walks(path) != 18 + 1800 + 6000 + 30000 + 200000 || walks(base) != -1 || walksAsWalk(path) != 18)
		return 21;
	if (updates(path) != 84 || updates(base) != -1)
		return 22;
	if (elsewhere(both) != 7 + 300 + 4000 || elsewhere(base) != -1)
		return 23;
	return 42;
}
