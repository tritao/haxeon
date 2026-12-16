// A var field is invariant: `{a:Int}` does not stand for `{a:Float}`, since a Float written through the view would land in an
// Int field. Haxe reports "Int should be Float".
class Main {
	static function main() {
		var counter = {a: 1};
		var view:{a:Float} = counter;
		view.a = 1.5;
		Sys.println(counter.a);
	}
}
