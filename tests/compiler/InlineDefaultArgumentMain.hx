import compiler.Compiler;
import compiler.ir.inspect.IrInterpreter;

/** Constants substituted for omitted arguments must invalidate callers even without editor semantic indexes. */
class InlineDefaultArgumentMain {
	static function main():Void {
		for (indexed in [false, true]) {
			check(indexed, "static method",
				"class Api { public static function read(value:Int = Constants.VALUE):Int return value; }",
				"Api.read()");
			// A virtual call passes null, and the method's dispatch entry fills the default: it is retyped, not the caller.
			check(indexed, "instance method",
				"class Api { public function new() {} public function read(value:Int = Constants.VALUE):Int return value; }",
				"new Api().read()", "$dispatch:Api.read");
			check(indexed, "constructor",
				"class Api { public var value:Int; public function new(value:Int = Constants.VALUE) this.value = value; }",
				"new Api().value");
			check(indexed, "function", "function read(value:Int = Constants.VALUE):Int return value;", "Api.read()");
			check(indexed, "generic function",
				"function read<T>(unused:T, value:Int = Constants.VALUE):Int return value;", "Api.read(0)");
			check(indexed, "coerced expression",
				"function read(value:Float = Constants.VALUE + 1):Int return value > 2.5 ? 2 : 1;", "Api.read()");
		}
		checkRemovedDependency();
		checkPlace("function",
			defaults -> 'function other():Int return 0;\nfunction read(value:Int = $defaults):Int return value;',
			"Api.read()");
		checkPlace("memberwise field", defaults -> 'struct Api { public final value:Int = $defaults; }',
			"new Api().value");
		Sys.println("PASS: inline constants in default arguments invalidate cached callers");
	}

	static function constants(value:Int):String
		return 'class Constants { public static inline var VALUE:Int = $value; }';

	static function check(indexed:Bool, label:String, api:String, call:String, filler:String = "Main.main"):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Constants.hx", constants(1));
		compiler.update("Api.hx", "import Constants; " + api);
		compiler.update("Main.hx", 'function main():Int return $call;');
		var first = compiler.compile("Main", null, indexed);
		if (new IrInterpreter(first.ir).run("Main.main") != 1)
			throw '$label (indexed=$indexed): wrong initial default';
		compiler.update("Constants.hx", constants(2));
		var changed = compiler.compile("Main", null, indexed);
		if (changed.retyped.indexOf(filler) < 0 || new IrInterpreter(changed.ir).run("Main.main") != 2)
			throw '$label (indexed=$indexed): retained stale default; retyped=${changed.retyped}';
		if (compiler.compile("Main", null, indexed).retyped.length != 0)
			throw '$label (indexed=$indexed): no-op compilation retyped functions';
	}

	/**
	 * A caller holds a copy of the default, with its place: an edit of a body after it leaves the caller, and one that changes or
	 * moves the default types the caller again.
	 */
	static function checkPlace(label:String, api:String->String, call:String):Void {
		var compiler = new Compiler("stdlib");
		var source = api("1") + "\nfunction later():Int return 10;";
		compiler.update("Api.hx", source);
		compiler.update("Main.hx", 'function main():Int return $call;');
		compiler.compile("Main", null, false);
		function edited(text:String, expected:Int, retypesCaller:Bool, what:String):Void {
			compiler.update("Api.hx", text);
			var built = compiler.compile("Main", null, false);
			if ((built.retyped.indexOf("Main.main") >= 0) != retypesCaller
				|| new IrInterpreter(built.ir).run("Main.main") != expected)
				throw '$label: $what; retyped=${built.retyped}';
		}
		edited(StringTools.replace(source, "return 10;", "return 11;"), 1, false, "a body edit after the default");
		edited(api("2") + "\nfunction later():Int return 11;", 2, true, "a changed default");
		edited("\n" + api("2") + "\nfunction later():Int return 11;", 2, true, "a moved default");
		edited("\n" + api("2") + "\nfunction later():Int return 12;", 2, false, "a body edit after a moved default");
	}

	static function checkRemovedDependency():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Constants.hx", constants(1));
		compiler.update("Api.hx", "import Constants; function read(value:Int = Constants.VALUE):Int return value;");
		compiler.update("Main.hx", "function main():Int return Api.read();");
		compiler.compile("Main", null, false);
		compiler.update("Main.hx", "function main():Int return Api.read(7);");
		compiler.compile("Main", null, false);
		compiler.update("Constants.hx", constants(2));
		var changed = compiler.compile("Main", null, false);
		if (changed.retyped.indexOf("Main.main") >= 0 || new IrInterpreter(changed.ir).run("Main.main") != 7)
			throw "an explicit argument retained the removed inline constant dependency";
	}
}
