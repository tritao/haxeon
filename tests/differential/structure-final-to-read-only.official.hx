// A final field stands only for a final one: not for a `(default, null)` field, which Haxe keeps apart ("Cannot unify final and
// non-final fields").
typedef Frozen = {
	final a:Int;
};

typedef ReadOnly = {
	var a(default, null):Int;
};

class Main {
	static function main() {
		var frozen:Frozen = {a: 1};
		var view:ReadOnly = frozen;
		Sys.println(view.a);
	}
}
