using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Diagnostic.CompileError;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/**
 * Interface default methods (`InterfaceDefaults`): the copies a class is given, typed with the interface's type parameters bound,
 * on HashLink and both Wasm targets; the rules that reject a class; and an edit of a default, which types each copy again and
 * nothing else.
 */
class InterfaceDefaultsMain {
	static final SOURCE =
		'package shapes;
interface Measured<T> {
	function size():T;
	function sizes(count:Int):Array<T> {
		var result:Array<T> = [];
		for (_ in 0...count)
			result.push(size());
		return result;
	}
	function twice():Int
		return sizes(2).length;
}';

	static final OTHER = 'package shapes; class Unrelated { public static function value():Int return 1; }';

	static final MAIN =
		'import shapes.Measured;
class Box<U> implements Measured<U> {
	final held:U;
	public function new(held:U) this.held = held;
	public function size():U return held;
}
class Ruler implements Measured<Int> {
	public function new() {}
	public function size():Int return 10;
}
struct Span implements Measured<Int> {
	public final len:Int;
	public function size():Int return len;
}
enum Gauge implements Measured<Int> {
	Small;
	Large(n:Int);
	public function size():Int
		return switch this {
			case Small: 1;
			case Large(n): n;
		};
}
enum Choice<U> implements Measured<U> {
	Pick(v:U);
	public function size():U
		return switch this {
			case Pick(v): v;
		};
}
function main():Int {
	var box:Measured<String> = new Box("x");
	var ruler = new Ruler();
	var span = new Span(3);
	var spanIface:Measured<Int> = span;
	var gauge = Gauge.Large(4);
	var gaugeIface:Measured<Int> = gauge;
	var choice:Measured<String> = Choice.Pick("ab");
	return box.sizes(3).join("").byteLength()
		+ ruler.sizes(3)[2]
		+ ruler.twice()
		+ span.sizes(2)[1]
		+ spanIface.twice()
		+ gauge.sizes(2)[1]
		+ gaugeIface.twice()
		+ Choice.Pick("z").sizes(2).join("").byteLength()
		+ choice.sizes(2).join("").byteLength()
		+ shapes.Unrelated.value()
		+ 9;
}';

	static function compiler():Compiler {
		var result = new Compiler("stdlib");
		result.update("shapes/Measured.hx", SOURCE);
		result.update("shapes/Unrelated.hx", OTHER);
		result.update("Main.hx", MAIN);
		return result;
	}

	static function main():Void {
		var c = compiler();
		execute(c.compile("Main"), 42);
		wasm(c);

		// Editing a default types each class, struct, and enum copy again, and nothing that does not read it.
		c.update("shapes/Measured.hx",
			SOURCE.replace("return sizes(2).length;", "return sizes(4).length;"));
		var edited = c.compile("Main");
		for (copy in ["Box.twice", "Ruler.twice", "Span.twice"])
			if (edited.retyped.indexOf(copy) < 0)
				throw 'Editing a default did not type the copy $copy again: ${edited.retyped}';
		var retypedEnumTwice = 0;
		for (name in edited.retyped) {
			if (name.startsWith("$enum-custom:twice:"))
				retypedEnumTwice++;
			if (name.startsWith("$enum-custom:sizes:")
				|| name.startsWith("$enum-custom:size:"))
				throw 'Editing one default typed enum helper $name again: ${edited.retyped}';
		}
		if (retypedEnumTwice < 2)
			throw 'Editing a default did not type the enum copies again: ${edited.retyped}';
		for (unchanged in ["Box.sizes", "Ruler.sizes", "Ruler.size", "Span.sizes", "Span.size", "main"])
			if (edited.retyped.indexOf(unchanged) >= 0)
				throw 'Editing one default typed $unchanged again: ${edited.retyped}';
		execute(edited, 48);

		// Two defaults of one method from different interfaces: the class must declare it.
		reject('interface A { function f():Int return 1; } interface B { function f():Int return 2; }
			class C implements A implements B { public function new() {} }
			function main():Int return new C().f();',
			'has the default methods of both "A" and "B" for "f"');
		var chosen = compiler();
		chosen.update("Main.hx",
			'interface A { function f():Int return 1; } interface B { function f():Int return 2; }
			class C implements A implements B { public function new() {} public function f():Int return 42; }
			function main():Int return (new C() : A).f();');
		execute(chosen.compile("Main"), 42);
		// The same interface reached twice is one default.
		var diamond = compiler();
		diamond.update("Main.hx",
			'interface A { function f():Int return 42; } interface B extends A {} interface D extends A {}
			class C implements B implements D { public function new() {} }
			function main():Int return new C().f();');
		execute(diamond.compile("Main"), 42);
		// Struct overriding a default method: direct call and interface dispatch both use the override.
		var structOverride = compiler();
		structOverride.update("Main.hx",
			'interface A { function base():Int; function f():Int return base() + 1; }
			struct S implements A { public final v:Int; public function base():Int return v; public function f():Int return v * 2; }
			function main():Int {
				var s = new S(10);
				var i:A = s;
				return s.f() + i.f() + 2;
			}');
		execute(structOverride.compile("Main"), 42);
		// Enum overriding a default method: direct call and interface dispatch both use the override.
		var enumOverride = compiler();
		enumOverride.update("Main.hx",
			'interface A { function base():Int; function f():Int return base() + 1; }
			enum E implements A {
				Val(v:Int);
				public function base():Int return switch this { case Val(v): v; };
				public function f():Int return base() * 2;
			}
			function main():Int {
				var e = E.Val(10);
				var i:A = e;
				return e.f() + i.f() + 2;
			}');
		execute(enumOverride.compile("Main"), 42);
		// Two defaults of one method from different interfaces on an enum: the enum must declare it.
		reject('interface A { function f():Int return 1; } interface B { function f():Int return 2; }
			enum E implements A implements B { One; }
			function main():Int return E.One.f();',
			'has the default methods of both "A" and "B" for "f"');
		var enumChosen = compiler();
		enumChosen.update("Main.hx",
			'interface A { function f():Int return 1; } interface B { function f():Int return 2; }
			enum E implements A implements B { One; public function f():Int return 42; }
			function main():Int { var i:A = E.One; return i.f(); }');
		execute(enumChosen.compile("Main"), 42);
		// The same interface reached twice on an enum is one default.
		var enumDiamond = compiler();
		enumDiamond.update("Main.hx",
			'interface A { function f():Int return 42; } interface B extends A {} interface D extends A {}
			enum E implements B implements D { One; }
			function main():Int { var i:B = E.One; return i.f(); }');
		execute(enumDiamond.compile("Main"), 42);
		// Sub-interface overriding a default gives the enum the sub-interface default; redeclaring without body hides it.
		var enumSubOverride = compiler();
		enumSubOverride.update("Main.hx",
			'interface A { function f():Int return 1; } interface B extends A { function f():Int return 42; }
			enum E implements B { One; }
			function main():Int { var i:A = E.One; return i.f(); }');
		execute(enumSubOverride.compile("Main"), 42);
		reject('interface A { function f():Int return 1; } interface B extends A { function f():Int; }
			enum E implements B { One; }
			function main():Int return E.One.f();',
			'does not implement');
		// A dynamic interface method has no default.
		reject('interface A { dynamic function f():Int return 1; } function main():Int return 0;',
			'cannot have a default body');
		// A default is checked in its interface's terms: it may use what the interface declares and nothing a class adds, and a
		// mistake is reported once, in the interface, not again for each class's copy.
		var classOnly = compiler();
		classOnly.update("Main.hx",
			'interface A { function a():Int; function b():Int return this.extra(); }
			class C implements A { public function new() {} public function a():Int return 1; public function extra():Int return 2; }
			class D implements A { public function new() {} public function a():Int return 1; public function extra():Int return 3; }
			function main():Int return new C().b() + new D().b();');
		var reported = failures(classOnly);
		if (reported.length != 1 || !reported[0].contains("extra") || !reported[0].contains("A"))
			throw 'A default using a member only its classes have was not reported once in the interface: $reported';
		// A default no class implements is checked too.
		reject('interface A { function a():Int; function b():Int return "text"; } function main():Int return 0;',
			"String");
		// A default is checked again when what it reads changes, also where no class implements it.
		var reads = compiler();
		reads.update("values/Value.hx", "package values; function value():Int return 1;");
		reads.update("Main.hx",
			"import values.Value; interface A { function b():Int return Value.value(); } function main():Int return 42;");
		execute(reads.compile("Main"), 42);
		reads.update("values/Value.hx", 'package values; function value():String return "x";');
		if (failures(reads).length != 1)
			throw "A default was not checked again when a function it calls changed its result";
		reads.update("values/Value.hx", "package values; function value():Int return 2;");
		execute(reads.compile("Main"), 42);
		println("PASS: interface default methods: copies, bound type parameters, overrides, conflicts, edits, checks, Wasm");
	}

	/** The messages of the errors compiling `Main` with `c` fails with; empty when it compiles. */
	static function failures(c:Compiler):Array<String> {
		try {
			c.compile("Main");
		} catch (error:CompileError) {
			return [for (diagnostic in error.diagnostics) diagnostic.message];
		}
		return [];
	}

	static function reject(source:String, message:String):Void {
		var c = compiler();
		c.update("Main.hx", source);
		try {
			c.compile("Main");
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(message))
				throw error;
			return;
		}
		throw 'Accepted what should fail with "$message"';
	}

	static function execute(result:CompileResult, expected:Int):Void {
		var path = "out/interface-defaults.hl";
		HostFiles.writeBytes(path, result.artifact.hashLink().hashLinkBytes().toBytes());
		var child = new TestProcess(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
		var output = child.stdout.text() + child.stderr.text();
		var status = child.exitCode();
		child.close();
		if (status != expected)
			throw 'interface defaults returned $status, not $expected: $output';
	}

	static function wasm(source:Compiler):Void {
		for (target in [Wasm32, WasmGc]) {
			var isolated = new Compiler("stdlib");
			isolated.configure("interface-defaults-" + target, "interface-defaults",
				BackendTargets.defines(target == Wasm32 ? "wasm32" : "wasm-gc"));
			isolated.options = new CompileOptions({});
			for (name => state in source.modules)
				isolated.update(state.source.path, state.source.text, name);
			var result = isolated.compile("Main"), path = 'out/interface-defaults-$target.wasm';
			HostFiles.writeBytes(path, new WasmBackend().compile(result.ir, {target: target, debugNames: true}).bytes);
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;if(e.main()!==42)throw Error("interface defaults result "+e.main());';
			if (ProcessStatus.run("node", ["-e", js, path]) != 0)
				throw 'Interface defaults on $target failed';
			HostFiles.deleteFile(path);
		}
	}
}
