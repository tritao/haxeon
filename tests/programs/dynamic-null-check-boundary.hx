// A Dynamic that is null never reaches a non-nullable reference in @:nullSafety(Strict) code unchecked (ADR 0041, boundary 3):
// a local or an argument rejects it where it converts, with an error the program can catch, so the IR's trust in declared
// non-null arguments cannot turn it into a crash. A defensive `== null` on a `Null<T>` read of the Dynamic stays and runs.

@:nullSafety(Strict)
class Strict {
	/** Not inlined (it recurses), so its argument is one the IR trusts as declared non-null. */
	public static function length(s:String, depth:Int):Int {
		if (depth > 0)
			return length(s, depth - 1);
		return s.length;
	}

	public static function describe(s:Null<String>, depth:Int):String {
		if (depth > 0)
			return describe(s, depth - 1);
		if (s == null)
			return "missing";
		return s;
	}

	public static function localKind(node:Dynamic):String {
		var kind:String = Reflect.field(node, "kind");
		if (kind == null)
			return "unreachable";
		return kind;
	}

	public static function nullableKind(node:Dynamic):String {
		var kind:Null<String> = Reflect.field(node, "kind");
		if (kind == null)
			return "missing";
		return kind;
	}

	public static function ternaryName(node:Dynamic):String {
		var name:Null<String> = Reflect.field(node, "name");
		return name == null ? "none" : name;
	}
}

@:nullSafety(Strict)
class Checks {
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
		if (!throws(() -> Strict.length(Reflect.field(empty, "kind"), 3)))
			return 3;
		if (Strict.length(Reflect.field(named, "kind"), 3) != 4)
			return 4;

		// A nullable parameter or local keeps its null check, which runs.
		if (Strict.describe(Reflect.field(empty, "kind"), 3) != "missing")
			return 5;
		if (Strict.describe(Reflect.field(named, "kind"), 3) != "Decl")
			return 6;
		if (Strict.nullableKind(empty) != "missing" || Strict.nullableKind(named) != "Decl")
			return 7;
		if (Strict.ternaryName(empty) != "none" || Strict.ternaryName(named) != "x")
			return 8;
		return 0;
	}
}

function main():Int
	return Checks.run();
