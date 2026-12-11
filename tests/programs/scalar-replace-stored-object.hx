/**
 * An object stored in a field of another, both allocated in one function and only the outer one taken apart by scalar
 * replacement: the inner object is passed to a call through the outer one's field, so it stays allocated.
 */
class Log {
	public var entries:Array<Int> = [];
	public var total = 0;

	public function new() {}

	public function add(value:Int):Void {
		for (index in 0...value)
			if (index % 3 == 0)
				entries.push(index);
			else
				total += index;
		total += entries.length;
	}
}

class Holder {
	public var log:Log = new Log();

	public function new() {}
}

function main():Int {
	var holder = new Holder();
	holder.log.add(7);
	// A closure adapter the inliner removes, which has it take apart every object allocated here.
	var values = [3, 1, 2];
	values.sort(Reflect.compare);
	return holder.log.total == 15 && values[0] == 1 ? 42 : 1;
}
