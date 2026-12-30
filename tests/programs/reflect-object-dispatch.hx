import runtime.DynamicAccess;

class Base {
	public var a:Int = 1;
	public var name:String = "base";

	public function new() {}
}

class Derived extends Base {
	public var b:Int = 2;

	public function new() {
		super();
	}
}

// Declares nothing of its own: it reflects as the class it extends.
class Leaf extends Derived {
	public function new() {
		super();
	}
}

class Other {
	public var x:Float = 1.5;

	public function new() {}
}

function sortedFields(value:Dynamic):String {
	var names = DynamicAccess.fields(value);
	std.Comparison.sort(names);
	return names.join(",");
}

function main():Int {
	var base:Dynamic = new Base(),
		derived:Dynamic = new Derived(),
		leaf:Dynamic = new Leaf(),
		other:Dynamic = new Other();
	var record:Dynamic = {a: 1, z: "s"};
	var checks = [
		sortedFields(base) == "a,name",
		sortedFields(derived) == "a,b,name",
		sortedFields(leaf) == "a,b,name",
		sortedFields(other) == "x",
		sortedFields(record) == "a,z",
		DynamicAccess.field(leaf, "b") == 2,
		DynamicAccess.field(leaf, "name") == "base",
		DynamicAccess.field(other, "x") == 1.5,
		DynamicAccess.field(record, "z") == "s",
		DynamicAccess.field(base, "missing") == null,
		DynamicAccess.hasField(derived, "b"),
		!DynamicAccess.hasField(base, "b"),
		DynamicAccess.field(DynamicAccess.copy(derived), "b") == 2
	];
	DynamicAccess.setField(derived, "b", 7);
	DynamicAccess.setField(leaf, "name", "changed");
	checks.push(DynamicAccess.field(derived, "b") == 7);
	checks.push(DynamicAccess.field(leaf, "name") == "changed");
	checks.push(DynamicAccess.field(base, "name") == "base");
	for (index in 0...checks.length)
		if (!checks[index])
			return index + 1;
	return 42;
}
