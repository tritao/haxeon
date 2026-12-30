// An optional field a literal never wrote is absent, as in Haxe: Reflect.fields leaves it out, Reflect.hasField is false, and
// printing skips it; once written it is listed and printed (docs/design/STRUCTURE_VALUES.md, decision 4). Haxeon treats an
// optional field that holds null as absent, so a field explicitly set to null, which Haxe shows, is not tested here.
import runtime.DynamicAccess;
import runtime.ValueText;

typedef Point = {a:Int, ?b:Int, ?c:String, ?d:Bool};

typedef Named = {name:String, ?optional:Bool};

class Item {
	public var a:Int;
	public var b:Null<Int>;

	public function new(a:Int) {
		this.a = a;
	}
}

class Main {
	static function sorted(o:Dynamic):String {
		var fields = DynamicAccess.fields(o);
		std.Comparison.sort(fields);
		return fields.join(",");
	}

	static function show(p:Point):String
		return sorted(p) + " " + ValueText.of(p);

	static function describe(named:Named):String
		return '$named ${DynamicAccess.hasField(named, "optional")}';

	static function main() {
		var p:Point = {a: 1};
		println(sorted(p));
		println(DynamicAccess.hasField(p, "a") + " " + DynamicAccess.hasField(p, "b") + " " + DynamicAccess.hasField(p,
			"c"));
		println(DynamicAccess.field(p, "b") + " " + DynamicAccess.field(p, "c"));
		println(ValueText.of(p));
		println('interpolated $p');
		println("joined " + p);
		// A zero and false are values, not absences. (Haxe on HashLink prints written fields in the order they were written, so
		// they are written in field order.)
		p.b = 0;
		println(show(p) + " " + DynamicAccess.hasField(p, "b"));
		p.c = "text";
		p.d = false;
		println(show(p));

		// Only the last optional field written, and only the first.
		println(show({a: 2, d: true}));
		println(show({a: 3, b: 4}));

		// An open literal gains the optional field from a use, and gets it once written through the view.
		var open = {name: "open"};
		println(describe(open));
		var named:Named = open;
		named.optional = true;
		println(describe(open) + " " + sorted(open));

		// Inside arrays and other structures.
		var points:Array<Point> = [{a: 5}, {a: 6, c: "six"}];
		println(ValueText.of(points));
		var nested:{inner:Point, ?outer:Point} = {inner: {a: 7}};
		println(sorted(nested) + " " + ValueText.of(nested));

		// A copy keeps the absence.
		var copy = DynamicAccess.copy(p);
		println(sorted(copy) + " " + ValueText.of(copy));

		// A class's variable is always there, null or not, also through a structure that makes it optional.
		var view:{a:Int, ?b:Int} = new Item(9);
		println(sorted(view) + " " + DynamicAccess.hasField(view, "b"));
	}
}
