// A Dynamic that is null never reaches a non-nullable reference in @:nullSafety(Strict) code unchecked (ADR 0041, boundary 3):
// a local or an argument rejects it where it converts, with an error the program can catch, so the IR's trust in declared
// non-null arguments cannot turn it into a crash. A defensive `== null` on a `Null<T>` read of the Dynamic stays and runs.
// Through generic code too: where a type parameter stands for String the null is rejected where it converts, in the caller,
// and a generic body's conversion or cast of a Dynamic to a type that holds the parameter is checked as one outside it is.
import runtime.DynamicAccess;

@:nullSafety(Strict)
class Strict {
	/** Not inlined (it recurses), so its argument is one the IR trusts as declared non-null. */
	public static function length(s:String, depth:Int):Int {
		if (depth > 0)
			return length(s, depth - 1);
		return s.byteLength();
	}

	public static function describe(s:Null<String>, depth:Int):String {
		if (depth > 0)
			return describe(s, depth - 1);
		if (s == null)
			return "missing";
		return s;
	}

	public static function localKind(node:Dynamic):String {
		var kind:String = DynamicAccess.field(node, "kind");
		if (kind == null)
			return "unreachable";
		return kind;
	}

	public static function nullableKind(node:Dynamic):String {
		var kind:Null<String> = DynamicAccess.field(node, "kind");
		if (kind == null)
			return "missing";
		return kind;
	}

	public static function ternaryName(node:Dynamic):String {
		var name:Null<String> = DynamicAccess.field(node, "name");
		return name == null ? "none" : name;
	}
}

@:nullSafety(Strict)
class Generic<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;

	public function set(value:T):Void
		this.value = value;

	public static function id<T>(x:T):T
		return x;

	public static function items<T>(d:Dynamic):Array<T>
		return d;

	public static function castItems<T>(d:Dynamic):Array<T>
		return cast d;
}

@:nullSafety(Strict)
class Checks {
	/** Set after a conversion that should have thrown: the null got past it. */
	static var reached = false;

	static function throws(run:() -> Void):Bool {
		try {
			run();
		} catch (_:Dynamic) {
			return true;
		}
		return false;
	}

	/** Strict code calling strict code: no legacy-to-strict check at the call, only the Dynamic conversion's. */
	public static function run():Int {
		var empty:Dynamic = {}, named:Dynamic = {kind: "Decl", name: "x"};

		// A local of a non-nullable type rejects the null where it is assigned.
		if (!throws(() -> Strict.localKind(empty)))
			return 1;
		if (Strict.localKind(named) != "Decl")
			return 2;

		// An argument rejects it at the call, before the callee dereferences it.
		if (!throws(() -> Strict.length(DynamicAccess.field(empty, "kind"), 3)))
			return 3;
		if (Strict.length(DynamicAccess.field(named, "kind"), 3) != 4)
			return 4;

		// A nullable parameter or local keeps its null check, which runs.
		if (Strict.describe(DynamicAccess.field(empty, "kind"), 3) != "missing")
			return 5;
		if (Strict.describe(DynamicAccess.field(named, "kind"), 3) != "Decl")
			return 6;
		if (Strict.nullableKind(empty) != "missing" || Strict.nullableKind(named) != "Decl")
			return 7;
		if (Strict.ternaryName(empty) != "none" || Strict.ternaryName(named) != "x")
			return 8;

		// A type parameter that stands for String rejects the null at the call that passes it.
		if (!throws(() -> {
			var kind:String = Generic.id(DynamicAccess.field(empty, "kind"));
			reached = true;
		}) || reached)
			return 9;
		if (!throws(() -> {
			new Generic<String>(DynamicAccess.field(empty, "kind"));
			reached = true;
		}) || reached)
			return 10;
		var box = new Generic("x");
		if (!throws(() -> {
			box.set(DynamicAccess.field(empty, "kind"));
			reached = true;
		}) || reached || box.value != "x")
			return 11;
		// The generic body's own conversion and cast of a Dynamic to Array<T> reject it.
		if (!throws(() -> {
			var items:Array<String> = Generic.items(DynamicAccess.field(empty, "kind"));
			reached = true;
		}) || reached)
			return 12;
		if (!throws(() -> {
			var items:Array<String> = Generic.castItems(DynamicAccess.field(empty, "kind"));
			reached = true;
		}) || reached)
			return 13;
		var present:Dynamic = {kind: ["a"]};
		var items:Array<String> = Generic.castItems(DynamicAccess.field(present, "kind"));
		if (Generic.id(DynamicAccess.field(named, "kind")) != "Decl" || items[0] != "a")
			return 14;
		return 0;
	}
}

function main():Int
	return Checks.run();
