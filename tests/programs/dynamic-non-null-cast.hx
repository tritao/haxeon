// ADR 0041 Stage 2: Dynamic / SafeCast -> non-nullable reference type throws in @:nullSafety(Strict) code,
// while Null<T>, scalars with natural defaults, non-null Dynamic values, and @:nullSafety(Off) code stay allowed.

@:nullSafety(Strict)
class Box {
	public var name:String;

	public function new(name:String) {
		this.name = name;
	}
}

@:nullSafety(Strict)
class StrictDynamicChecks {
	public static function implicitString(d:Dynamic):String {
		var s:String = d;
		return s;
	}

	public static function safeCastString(d:Dynamic):String {
		return cast(d, String);
	}

	public static function implicitObject(d:Dynamic):Box {
		var b:Box = d;
		return b;
	}

	public static function implicitNullable(d:Dynamic):Null<String> {
		var s:Null<String> = d;
		return s;
	}

	public static function implicitInt(d:Dynamic):Int {
		var n:Int = d;
		return n;
	}
}

@:nullSafety(Off)
class LegacyDynamicChecks {
	public static function implicitString(d:Dynamic):String {
		var s:String = d;
		return s;
	}
}

function main():Int {
	var nil:Dynamic = null;

	// Implicit Dynamic -> non-nullable String throws in Strict mode.
	var threw1 = false;
	try {
		StrictDynamicChecks.implicitString(nil);
	} catch (_:Dynamic) {
		threw1 = true;
	}
	if (!threw1)
		return 1;

	// Safe cast(d, String) throws on null Dynamic in Strict mode.
	var threw2 = false;
	try {
		StrictDynamicChecks.safeCastString(nil);
	} catch (_:Dynamic) {
		threw2 = true;
	}
	if (!threw2)
		return 2;

	// Implicit Dynamic -> non-nullable class throws in Strict mode.
	var threw3 = false;
	try {
		StrictDynamicChecks.implicitObject(nil);
	} catch (_:Dynamic) {
		threw3 = true;
	}
	if (!threw3)
		return 3;

	// Non-null Dynamic values succeed.
	if (StrictDynamicChecks.implicitString("ok") != "ok")
		return 4;
	if (StrictDynamicChecks.safeCastString("ok") != "ok")
		return 5;
	if (StrictDynamicChecks.implicitObject(new Box("box")).name != "box")
		return 6;

	// Null<T> and natural-default scalars still accept null Dynamic.
	if (StrictDynamicChecks.implicitNullable(nil) != null)
		return 7;
	if (StrictDynamicChecks.implicitInt(nil) != 0)
		return 8;

	// @:nullSafety(Off) preserves legacy Dynamic -> String null behavior.
	if (LegacyDynamicChecks.implicitString(nil) != null)
		return 9;

	return 0;
}
