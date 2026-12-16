// A structure with more fields stands for one with fewer, var fields included, as a view of the same object (Haxe's width
// subtyping; docs/design/STRUCTURE_VALUES.md, slice 4): writes through either type are seen through the other, `==` compares the
// object, reflection sees its fields, and a map keyed by the object finds it through either type.
typedef Wide = {a:Int, b:Int};

typedef Narrow = {a:Int};

class Main {
	static function bump(value:Narrow):Void
		value.a += 10;

	static function main() {
		var wide:Wide = {a: 1, b: 2};
		var narrow:Narrow = wide;
		narrow.a = 5;
		Sys.println(wide.a + " " + narrow.a);
		bump(wide);
		Sys.println(wide.a);
		Sys.println(narrow == wide);
		var fields = Reflect.fields(narrow);
		fields.sort(Reflect.compare);
		Sys.println(fields.join(","));
		Sys.println(Reflect.hasField(narrow, "b") + " " + Reflect.field(narrow, "b"));
		var counts = new haxe.ds.ObjectMap<Narrow, Int>();
		counts.set(wide, 3);
		Sys.println(counts.get(narrow));
		var other:Narrow = {a: 15};
		Sys.println(other == narrow);
	}
}
