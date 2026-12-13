// ADR 0041 Stage 2 Slice 4: Legacy (@:nullSafety(Off)) -> @:nullSafety(Strict) boundary checks
// prevent null from entering strict non-nullable fields or parameters, while preserving nullable
// slots and legacy-to-legacy behavior.

@:nullSafety(Strict)
class StrictBox {
	public static var globalLabel:String = "init";
	public var label:String;
	public var opt:Null<String>;

	public function new(label:String, opt:Null<String>) {
		this.label = label;
		this.opt = opt;
	}

	public function setLabel(next:String):String {
		this.label = next;
		return this.label;
	}

	public function greet(name:String, prefix:String = "hi"):String {
		return prefix + ":" + name;
	}

	public static function echo(value:String):String {
		return value;
	}

	public static function echoOpt(value:Null<String>):Null<String> {
		return value;
	}

	public function unsafeBlockWrite(maybe:Null<String>):Void {
		@:nullSafety(Off) {
			var s:String = maybe;
			this.label = s;
		}
	}
}

@:nullSafety(Off)
class LegacyBox {
	public var label:String;

	public function new(label:String) {
		this.label = label;
	}

	public static function echo(value:String):String {
		return value;
	}
}

@:nullSafety(Off)
class LegacyCaller {
	public static function run():Int {
		var nil:String = null;
		var strict = new StrictBox("ok", "present");

		// 1. Legacy -> strict instance field write with null throws.
		var threw1 = false;
		try {
			strict.label = nil;
		} catch (_:Dynamic) {
			threw1 = true;
		}
		if (!threw1 || strict.label != "ok")
			return 1;

		// 2. Legacy -> strict static field write with null throws.
		var threw2 = false;
		try {
			StrictBox.globalLabel = nil;
		} catch (_:Dynamic) {
			threw2 = true;
		}
		if (!threw2 || StrictBox.globalLabel != "init")
			return 2;

		// 3. Legacy -> strict constructor with null throws.
		var threw3 = false;
		try {
			new StrictBox(nil, null);
		} catch (_:Dynamic) {
			threw3 = true;
		}
		if (!threw3)
			return 3;

		// 4. Legacy -> strict instance method with null throws.
		var threw4 = false;
		try {
			strict.setLabel(nil);
		} catch (_:Dynamic) {
			threw4 = true;
		}
		if (!threw4 || strict.label != "ok")
			return 4;

		// 5. Legacy -> strict static method with null throws.
		var threw5 = false;
		try {
			StrictBox.echo(nil);
		} catch (_:Dynamic) {
			threw5 = true;
		}
		if (!threw5)
			return 5;

		// 6. Local @:nullSafety(Off) block writing null to a strict field throws.
		var threw6 = false;
		try {
			strict.unsafeBlockWrite(null);
		} catch (_:Dynamic) {
			threw6 = true;
		}
		if (!threw6 || strict.label != "ok")
			return 6;

		// 7. Non-null values and nullable slots succeed.
		strict.label = "updated";
		StrictBox.globalLabel = "global";
		if (strict.label != "updated" || StrictBox.globalLabel != "global")
			return 7;
		if (strict.setLabel("next") != "next" || StrictBox.echo("hi") != "hi")
			return 8;
		strict.opt = null;
		if (strict.opt != null || StrictBox.echoOpt(null) != null)
			return 9;

		// 8. Legacy -> legacy preserves unchecked null behavior.
		var legacy = new LegacyBox(nil);
		if (legacy.label != null || LegacyBox.echo(nil) != null)
			return 10;

		// 9. Legacy -> strict instance method with callee-filled default parameter:
		// omitting the defaulted arg or passing null lets the callee prologue fill the default,
		// while passing null for the non-defaulted arg still throws.
		if (strict.greet("world") != "hi:world")
			return 11;
		if (strict.greet("world", null) != "hi:world")
			return 12;
		if (strict.greet("world", "yo") != "yo:world")
			return 13;
		var threw9 = false;
		try {
			strict.greet(nil);
		} catch (_:Dynamic) {
			threw9 = true;
		}
		if (!threw9)
			return 14;

		return 0;
	}
}

function main():Int {
	return LegacyCaller.run();
}
