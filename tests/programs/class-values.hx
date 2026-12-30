// A class named as a value is its one runtime descriptor (docs/design/TYPE_VALUES.md): Class<T> whatever T, equal to itself
// through Dynamic, different from another class's, printed as its name, and readable from a static initializer, which the
// descriptors are made before. A class named as a receiver reads its own static before a member of Class<T>: `Named.name`
// is its static, from a static initializer too, and only a class without one reads the class value's name.
import runtime.ValueText;

class Child {
	public function new() {}
}

class Other {}

class Box<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;
}

class Registry {
	public static final first:Dynamic = Child;
	public static final named = Named.name;
}

class Named {
	public static var name = "own";
}

function keep(value:Dynamic):Dynamic
	return value;

function main():Int {
	var inferred = Child;
	var declared:Class<Child> = Child;
	if (inferred != declared)
		return 1;
	if ('$inferred' != "Child" || ValueText.of(keep(Other)) != "Other")
		return 2;
	if (keep(Child) != keep(Child) || keep(Child) == keep(Other))
		return 3;
	if (Registry.first != keep(Child))
		return 4;
	var generic:Dynamic = Box;
	if ('$generic' != "Box")
		return 5;
	var all:Array<Dynamic> = [Child, Box];
	if (all[0] != Registry.first || all[1] != generic)
		return 6;
	var named = Named;
	if (Named.name != "own" || Registry.named != "own" || named.name != "Named" || Other.name != "Other")
		return 7;
	return 42;
}
