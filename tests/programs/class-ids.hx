// Every class has a dense id on its runtime type (`std.class_id`), the key of the interface dispatch tables: distinct per class,
// the same for every instance, a subclass's its own, and a built-in class like String has one too.
#if !wasm
@:hlNative("std", "class_id") extern function classId(object:Dynamic):Int;

class Animal {
	public function new() {}
}

class Dog extends Animal {}

class Rock {
	public function new() {}
}
#end

function main():Int {
	#if !wasm
	var animal = classId(new Animal()), dog = classId(new Dog()), rock = classId(new Rock()), text = classId("text");
	if (animal < 0 || dog < 0 || rock < 0 || text < 0)
		return 1;
	if (animal == dog || animal == rock || dog == rock || text == animal || text == dog || text == rock)
		return 2;
	if (classId(new Dog()) != dog)
		return 3;
	#end
	return 42;
}
