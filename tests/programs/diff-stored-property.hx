class DiffStoredProperty implements Diffable {
	@:isVar public var value(get, set):Int = 0;
	public var other(default, set):Int = 0;
	public function new() {
		value = 1;
		other = 2;
	}
	function get_value():Int return value;
	function set_value(next:Int):Int return value = next;
	function set_other(next:Int):Int return other = next;
}

function main():Int {
	var first = new DiffStoredProperty(), second = std.Diff.copy(first);
	if (std.Diff.bit(\DiffStoredProperty.value) != 1
		|| std.Diff.bit(\DiffStoredProperty.other) != 2 || std.Diff.all<DiffStoredProperty>() != 3) return 1;
	second.value = 5;
	if (std.Diff.mask(first, second) != 1) return 2;
	second.other = 6;
	return std.Diff.mask(first, second) == 3 ? 42 : 3;
}
