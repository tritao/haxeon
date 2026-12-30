import std.process.Environment;

@:hlNative("gcclaim") private extern class GcClaimHooks {
	static function run():Int;
}

class GcMarkClaimProbe {
	static function main():Void {
		var failures = GcClaimHooks.run();
		if (failures != 0)
			Environment.exit(1);
		println("PASS: bitmap claims");
	}
}
