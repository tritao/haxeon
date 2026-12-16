// A var field is invariant: `{pet:Dog}` does not stand for `{pet:Animal}`, since a Cat written through the view would land in a
// Dog field. Haxe reports "Dog should be Animal".
class Animal {
	public function new() {}
}

class Dog extends Animal {}

class Main {
	static function main() {
		var kennel:{pet:Dog} = {pet: new Dog()};
		var shelter:{pet:Animal} = kennel;
		Sys.println(shelter.pet != null);
	}
}
