// An optional field a literal never wrote is absent, as in Haxe: Reflect.fields leaves it out, Reflect.hasField is false, and
// printing skips it; once written it is listed and printed (docs/design/STRUCTURE_VALUES.md, decision 4). Haxeon treats an
// optional field that holds null as absent, so a field explicitly set to null, which Haxe shows, is not tested here.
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
		var fields = Reflect.fields(o);
		fields.sort(Reflect.compare);
		return fields.join(",");
	}

	static function show(p:Point):String
		return sorted(p) + " " + Std.string(p);

	static function describe(named:Named):String
		return '$named ${Reflect.hasField(named, "optional")}';

	static function main() {
		var p:Point = {a: 1};
		Sys.println(sorted(p));
		Sys.println(Reflect.hasField(p, "a") + " " + Reflect.hasField(p, "b") + " " + Reflect.hasField(p, "c"));
		Sys.println(Reflect.field(p, "b") + " " + Reflect.field(p, "c"));
		Sys.println(Std.string(p));
		Sys.println('interpolated $p');
		Sys.println("joined " + p);
		// A zero and false are values, not absences. (Haxe on HashLink prints written fields in the order they were written, so
		// they are written in field order.)
		p.b = 0;
		Sys.println(show(p) + " " + Reflect.hasField(p, "b"));
		p.c = "text";
		p.d = false;
		Sys.println(show(p));

		// Only the last optional field written, and only the first.
		Sys.println(show({a: 2, d: true}));
		Sys.println(show({a: 3, b: 4}));

		// An open literal gains the optional field from a use, and gets it once written through the view.
		var open = {name: "open"};
		Sys.println(describe(open));
		var named:Named = open;
		named.optional = true;
		Sys.println(describe(open) + " " + sorted(open));

		// Inside arrays and other structures.
		var points:Array<Point> = [{a: 5}, {a: 6, c: "six"}];
		Sys.println(Std.string(points));
		var nested:{inner:Point, ?outer:Point} = {inner: {a: 7}};
		Sys.println(sorted(nested) + " " + Std.string(nested));

		// A copy keeps the absence, and JSON leaves the field out.
		var copy = Reflect.copy(p);
		Sys.println(sorted(copy) + " " + Std.string(copy));
		var sparse:Point = {a: 8, c: "eight"};
		Sys.println(haxe.Json.stringify(sparse));

		// A class's variable is always there, null or not, also through a structure that makes it optional.
		var view:{a:Int, ?b:Int} = new Item(9);
		Sys.println(sorted(view) + " " + Reflect.hasField(view, "b"));
	}
}
