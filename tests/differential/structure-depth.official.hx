// A final field converts as its type does (`Int` to `Float`, a subclass to its base class), a read-only `(default, null)` field
// takes a var field of the same object, and optional and required fields stand for each other, an absent one reading as its
// type's default (docs/design/STRUCTURE_VALUES.md, slice 4).
class Animal {
	public function new() {}

	public function sound():String
		return "...";
}

class Dog extends Animal {
	public function new()
		super();

	override public function sound():String
		return "woof";
}

typedef Measure = {
	final size:Int;
	final pet:Dog;
};

typedef LooseMeasure = {
	final size:Float;
	final pet:Animal;
};

typedef ReadOnlyCount = {
	var count(default, null):Int;
};

class Main {
	static function describe(measure:LooseMeasure):String
		return measure.size / 2 + " " + measure.pet.sound();

	static function main() {
		var measure:Measure = {size: 3, pet: new Dog()};
		Sys.println(describe(measure));
		var counter = {count: 1};
		var view:ReadOnlyCount = counter;
		counter.count = 2;
		Sys.println(view.count);
		var optional:{?count:Int} = counter;
		Sys.println(optional.count);
		var empty:{?count:Int} = {};
		var required:{count:Int} = empty;
		Sys.println(required.count);
	}
}
