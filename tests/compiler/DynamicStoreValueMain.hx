import compiler.Compiler;

/**
 * A store into a Dynamic place used as a value (an arrow function's body, an initializer, a chained store) is typed with the value
 * already converted to Dynamic, as Haxe types it: a bare null bound before that had no type to be lowered at.
 */
class DynamicStoreValueMain {
	static final prefix = 'function run(action:() -> Void):Void action(); '
		+ 'function result(action:() -> Dynamic):Dynamic return action(); ';

	/** Bodies of `main` that return 42. `d` is a dynamic object and `a` a dynamic view of `values`. */
	static final bodies = [
		'run(() -> d.x = null); return d.x == null ? 42 : 1;',
		'run(() -> d.x = 123); return d.x == 123 ? 42 : 1;',
		'run(() -> d.x = "hi"); return d.x == "hi" ? 42 : 1;',
		'run(function() d.x = null); return d.x == null ? 42 : 1;',
		'run(() -> { d.x = null; }); return d.x == null ? 42 : 1;',
		'run(() -> a[0] = null); return values[0] == null ? 42 : 1;',
		'run(() -> a[0] = "s"); return values[0] == "s" ? 42 : 1;',
		'run(() -> values[0] = null); return values[0] == null ? 42 : 1;',
		'var held = (d.x = null); return held == null && d.x == null ? 42 : 1;',
		'var held = (a[0] = null); return held == null && values[0] == null ? 42 : 1;',
		'd.x = d.y = null; return d.x == null && d.y == null ? 42 : 1;',
		'd.x = a[0] = 7; return d.x == 7 && values[0] == 7 ? 42 : 1;',
		'return result(() -> d.x = null) == null && result(() -> d.x = 5) == 5 ? 42 : 1;',
		// The stored value reads as Dynamic, so it can be assigned a value of another type.
		'var held = (d.x = 5); held = "text"; return held == "text" && d.x == 5 ? 42 : 1;',
		'var held = (a[0] = 5); held = "text"; return held == "text" && values[0] == 5 ? 42 : 1;'
	];

	static function main():Void {
		for (body in bodies) {
			var compiler = new Compiler("stdlib");
			compiler.update("Main.hx",
				prefix
				+ 'function main():Int { var d:Dynamic = {x: 1, y: 2}, values:Array<Dynamic> = [1, 2], a:Dynamic = values; '
				+ body
				+ ' }');
			var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
			if (exit != 42)
				throw 'a store into a Dynamic place gave $exit: $body';
		}
		Sys.println("PASS: stores into Dynamic places used as values");
	}
}
