import compiler.Compiler;
import std.memory.Collector;

/** A cold build where declaration printing and specialization typing both need parameter writes.
 * Arguments are total methods and methods reached, to expose the cost of unused declarations.
 */
class GenericWritesMain {
	static function main():Void {
		var args = Sys.args();
		var count = Std.parseInt(args[0]) ?? 0, reached = Std.parseInt(args[1]) ?? 0;
		if (count < 1 || reached < 1 || reached > count)
			throw "usage: GenericWritesMain METHODS REACHED";
		var methods = [for (i in 0...count)
			'public static function pick$i<T>(a:T,b:T):T { var tmp = a; a = b; b = tmp; return a; }'];
		var calls = [for (i in 0...reached) 'Lib.pick$i(1, 2);'];
		var lib = "class Lib {\n" + methods.join("\n") + "\n}";
		var main = "function main():Int {\n" + calls.join("\n") + "\nreturn 0; }";
		var bytes = Collector.allocatedBytes().toFloat(), start = Sys.time();
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.update("Main.hx", main);
		c.update("Lib.hx", lib);
		var built = c.compile("Main", null, false);
		var ms = (Sys.time() - start) * 1000, allocated = Collector.allocatedBytes().toFloat() - bytes;
		var typed = 0;
		for (name in built.retyped)
			if (StringTools.startsWith(name, "$generic:Lib.pick"))
				typed++;
		if (typed != reached)
			throw 'expected $reached specializations, got $typed';
		Sys.println('$ms $allocated $typed');
	}
}
