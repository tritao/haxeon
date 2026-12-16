import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.inspect.IrInterpreter;

/** Fingerprinting is self-contained even when the source never imports or calls Hashing. */
class DiffFingerprintDependencyMain {
	static function main():Void {
		for (inlineEnabled in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.update("std/Diffable.hx", "package std;\n\ninterface Diffable {}");
			compiler.update("haxeon/Diff.hx",
				'package haxeon; class Diff { public static extern function fingerprint<T:Diffable>(value:T):Int; }');
			compiler.update("Main.hx",
				'class Snapshot implements Diffable { public var value:Int; public function new(value:Int) this.value=value; } '
				+ 'function main():Int { var a=new Snapshot(42), b=new Snapshot(43); '
				+ 'var hash=haxeon.Diff.fingerprint(a); '
				+ 'return hash==17*31+42 && haxeon.Diff.fingerprint(b)!=hash ? 42 : 1; }');
			compiler.configure("fingerprint-dependency", "test", []);
			compiler.options = new CompileOptions({inlining: inlineEnabled});
			if (new IrInterpreter(compiler.compile("Main").ir).run("Main.main") != 42)
				throw "fingerprint required a source Hashing dependency";
		}
		Sys.println("PASS: fingerprint-only callers need no Hashing module with inlining enabled or disabled");
	}
}
