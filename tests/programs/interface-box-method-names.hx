// A struct held as an interface is boxed; the box's field holding the struct must not shadow a method of any name, and a
// struct reached through an interface its interface extends is boxed the same way (IrValueInterfaceBoxes).
interface Base {
	function value():Int;
}

interface Sub extends Base {
	function twice():Int;
}

struct Item implements Sub {
	final n:Int;

	public function new(n:Int)
		this.n = n;

	public function value():Int
		return n;

	public function twice():Int
		return n * 2;
}

function readBase(base:Base):Int
	return base.value();

function readSub(sub:Sub):Int
	return sub.twice() + sub.value();

function main():Int {
	var item = new Item(14);
	return readBase(item) == 14 && readSub(item) == 42 ? 42 : 1;
}
