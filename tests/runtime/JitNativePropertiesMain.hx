import std.process.Environment;

@:hlNative("jit_native_properties")
extern class NativeProperties {
	static function flagged_throw():Void;
	static function flagged_rotate(x:Int, y:Int, z:Int, a:Float, b:Float):Void;
	static function rotation_ok():Bool;
	static function unflagged_throw():Void;
	static function ordinary_call(value:Float):Float;
}

/** External native declarations control non-returning calls; missing markers remain ordinary calls. */
class JitNativePropertiesMain {
	@:noInline static function rotate(x:Int, y:Int, z:Int, a:Float, b:Float, fail:Bool):Float {
		if (fail)
			NativeProperties.flagged_rotate(y, z, x, b, a);
		return x + y * 10 + z * 100 + a - b;
	}

	static function main():Void {
		if (rotate(1, 2, 3, 0.25, 0.75, false) != 320.5)
			Environment.exit(4);
		try {
			rotate(1, 2, 3, 0.25, 0.75, true);
			Environment.exit(5);
		} catch (_:Dynamic) {
			if (!NativeProperties.rotation_ok())
				Environment.exit(6);
		}
		var caught = 0;
		var live = 3.25;
		try {
			NativeProperties.flagged_throw();
		} catch (_:Dynamic) {
			caught++;
			if (live != 3.25)
				Environment.exit(1);
		}
		try {
			NativeProperties.unflagged_throw();
		} catch (_:Dynamic) {
			caught++;
			if (live != 3.25)
				Environment.exit(2);
		}
		var total = 0.0;
		for (i in 0...1000) {
			var before = i + 0.25;
			var result = NativeProperties.ordinary_call(before);
			total += before + result;
		}
		if (caught != 2 || total != 1000000.0)
			Environment.exit(3);
		println("PASS: external native noreturn declarations and ordinary loop calls");
	}
}
