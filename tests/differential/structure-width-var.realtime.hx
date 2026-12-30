// A structure with more fields stands for one with fewer, var fields included, as a view of the same object (Haxe's width
// subtyping; docs/design/STRUCTURE_VALUES.md, slice 4): writes through either type are seen through the other, `==` compares the
// object, reflection sees its fields, and a map keyed by the object finds it through either type.
import runtime.DynamicAccess;

typedef Wide = {a:Int, b:Int};

typedef Narrow = {a:Int};

class Main {
	static function bump(value:Narrow):Void
		value.a += 10;

	static function main() {
		var wide:Wide = {a: 1, b: 2};
		var narrow:Narrow = wide;
		narrow.a = 5;
		println(wide.a + " " + narrow.a);
		bump(wide);
		println(wide.a);
		println(narrow == wide);
		var fields = DynamicAccess.fields(narrow);
		std.Comparison.sort(fields);
		println(fields.join(","));
		println(DynamicAccess.hasField(narrow, "b") + " " + DynamicAccess.field(narrow, "b"));
		var counts = new runtime.ObjectMap<Narrow, Int>();
		counts.set(wide, 3);
		println(counts.get(narrow));
		var other:Narrow = {a: 15};
		println(other == narrow);
	}
}
