// ADR 0040: a cast of null into a generic type parameter opens no structure shape; the shape a generic holds is its record.
class Slots<T> {
	final values:Array<T> = [];

	public function new() {}

	public function reserve():Int {
		values.push(cast null);
		return values.length - 1;
	}

	public function set(at:Int, value:T):Void
		values[at] = value;

	public function get(at:Int):T
		return values[at];
}

function main():Int {
	var slots = new Slots<{count:Int, name:String}>();
	var at = slots.reserve();
	if (slots.get(at) != null)
		return 1;
	slots.set(at, {count: 40, name: "ab"});
	var held = slots.get(at);
	return held.count + held.name.byteLength();
}
