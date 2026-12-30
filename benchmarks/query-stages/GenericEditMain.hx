import compiler.Compiler;
import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;
import std.time.Clock;

/** Compile a library with many generic declarations and one shared specialization.
 * Run from the repository root with the caller count, declaration count and number of edits.
 * Each process reports one cold build, alternating implementation edits and a signature edit.
 * Columns are build kind, wall milliseconds, callers retyped, bytes allocated, major collections
 * and marking microseconds. Use zero edits to measure the signature change immediately after cold.
 */
class GenericEditMain {
	static function main():Void {
		var args = Environment.arguments();
		var check = args.length == 4 && args[3] == "--check-counts";
		if (!check && args.length != 3)
			throw "usage: GenericEditMain CALLERS DECLARATIONS EDITS [--check-counts]";
		var count = NumberText.parseIntPrefix(args[0]) ?? 0;
		var declarations = NumberText.parseIntPrefix(args[1]) ?? 0;
		var edits = NumberText.parseIntPrefix(args[2]) ?? -1;
		if (count < 1 || declarations < 1 || edits < 0)
			throw "usage: GenericEditMain CALLERS DECLARATIONS EDITS [--check-counts]";
		var rest = [for (i in 1...declarations)
			'public static function pick$i<T>(a:T,b:T):T { var value = a; return value; }'].join("\n");
		function library(result:String, extra:String):String
			return 'class Lib { public static function pick<T>(a:T,b:T$extra):T return $result;\n$rest\n}';
		var calls = [for (i in 0...count) 'User$i.run()'];
		var bytes = Collector.allocatedBytes().toFloat(),
			collections = Collector.collections().toFloat(),
			mark = Collector.markingSeconds() * 1e6;
		var start = Clock.unixTime();
		var c = new Compiler("stdlib");
		c.livePatching = false;
		for (i in 0...count)
			c.update('User$i.hx', 'class User$i { public static function run():Int return Lib.pick($i, 1); }');
		c.update("Main.hx", "function main():Int return " + calls.join(" + ") + ";");
		function build(kind:String, result:String, extra:String):Void {
			c.update("Lib.hx", library(result, extra));
			var built = c.compile("Main", null, false);
			var ms = (Clock.unixTime() - start) * 1000;
			var allocated = Collector.allocatedBytes().toFloat() - bytes;
			var major = Collector.collections().toFloat() - collections,
				marking = Collector.markingSeconds() * 1e6 - mark;
			var callers = 0, specializations = 0;
			for (name in built.retyped)
				if (name.startsWith("User"))
					callers++;
				else if (name.startsWith("$generic:Lib.pick["))
					specializations++;
			println('$kind $ms $callers $allocated $major $marking');
			var expected = kind == "body" ? 0 : count;
			if (check && (callers != expected || specializations != 1))
				throw '$kind expected $expected callers and one specialization, retyped $callers and $specializations';
			bytes = Collector.allocatedBytes().toFloat();
			collections = Collector.collections().toFloat();
			mark = Collector.markingSeconds() * 1e6;
			start = Clock.unixTime();
		}
		build("cold", "a", "");
		for (i in 0...edits)
			build("body", i % 2 == 0 ? "b" : "a", "");
		build("signature", edits % 2 == 0 ? "a" : "b", ", ?extra:Int");
	}
}
