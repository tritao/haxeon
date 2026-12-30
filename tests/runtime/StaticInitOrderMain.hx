using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import platform.ProcessStatus;
import std.bytes.Bytes;
import std.code.LoadedModule;
import std.process.Environment;

class StaticInitOrderMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Provider.hx", "class Provider { public static var value:Int = 40; }");
		compiler.update("Consumer.hx",
			"import Provider; class Consumer { public static var value:Int = Provider.value + 2; } function main():Int { return Consumer.value; }");
		var result = compiler.compile("Consumer"),
			live = LoadedModule.load(result.artifact.hashLink().hashLinkBytes().toBytes(),
				result.artifact.hashLink().runtimeIdentity).unwrap();
		var value = live.callInt(live.requireFunctionId("Consumer.main"));
		if (value != 42)
			throw "Static initializers did not run a provider before its consumer";
		live.dispose();
		var fields:Array<String> = [];
		for (index in 0...80)
			fields.push('public static var value$index:Int = ' + (index == 0 ? '1' : 'value${index - 1} + 1') + ';');
		compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			'class Chain { ${fields.join(" ")} } '
			+ 'class Colour { public final red:Int; public function new(red:Int) this.red = red; '
			+ 'public static function rgba(red:Int):Colour return new Colour(red); } '
			+ 'class Palette { public static final colour:Colour = Colour.rgba(2); } '
			+ 'function main():Int { return Chain.value79 + Palette.colour.red; }');
		var chunked = compiler.compile("Main");
		var helpers = [
			for (fn in chunked.ir.functions)
				if (fn.name.startsWith("__init$part")) fn
		];
		if (helpers.length < 10)
			throw "Static initialization was not split into bounded functions";
		live = LoadedModule.load(chunked.artifact.hashLink().hashLinkBytes().toBytes(),
			chunked.artifact.hashLink().runtimeIdentity).unwrap();
		if (live.callInt(live.requireFunctionId("Main.main")) != 82)
			throw "Static initializer order changed across chunks";
		live.dispose();
		// A class runs after the classes its static initialization reaches, as in Haxe (StaticInitializationOrder); within a
		// class, initializers run in declaration order. tests/differential/static-init-order*.hx check the order against Haxe.
		var forward = [
			"a class declared later" => {
				source: "class A { public static final X:Int = B.X; } class B { public static final X:Int = 7; } function main():Int { return A.X; }",
				expected: 7
			},
			"a field declared later in the same class reads its default" => {
				source: "class A { public static final X:Int = Y; public static final Y:Int = 7; } function main():Int { return A.X; }",
				expected: 0
			},
			"a static read behind a call" => {
				source: "class A { public static final X:Int = B.get(); } class B { static final V:Int = 7; public static function get():Int return V; } "
					+ "function main():Int { return A.X; }",
				expected: 7
			},
			"a static read behind an instance method is not followed" => {
				source: "class A { public static final X:Int = new B().get(); } class B { public function new() {} public function get():Int return C.V; } "
					+ "class C { public static final V:Int = 7; } function main():Int { return A.X; }",
				expected: 0
			},
			"a cycle runs in the order the walk found" => {
				source: "class A { public static final X:Int = B.X + 7; } class B { public static final X:Int = A.X + 1; } function main():Int return A.X * 100 + B.X;",
				expected: 801
			}
		];
		for (description => test in forward) {
			compiler = new Compiler("stdlib");
			compiler.update("Main.hx", test.source);
			var ordered = compiler.compile("Main");
			live = LoadedModule.load(ordered.artifact.hashLink().hashLinkBytes().toBytes(),
				ordered.artifact.hashLink().runtimeIdentity).unwrap();
			var value = live.callInt(live.requireFunctionId("Main.main"));
			if (value != test.expected)
				throw 'Static initialization order differs from Haxe ($description): $value, expected ${test.expected}';
			live.dispose();
		}
		// The stateless frontend uses the same assembler without the incremental function cache.
		var fullIr =
			Frontend.compile('class Seed { public static final value:Int = 0; } class Consumer { public static final values:Array<String> = ["All"].concat([for (value in Provider.values) value]); } class Provider { public static final values:Array<String> = ["Welding"]; } function main():Int return Consumer.values.length;');
		var full = runBytecode(SuiteOutput.path("static-init-full.hl"),
			HlWriter.encode(HlLower.lower(fullIr)));
		if (full.status != 2)
			throw "Stateless frontend initialized a consumer before its provider: " + full.output;
		// The first probe has no reads; later probes must not reuse its cached references. A program is typed for its target
		// (the standard library differs by target), so each Wasm target has a compiler of its own, edited as the HashLink one is.
		compiler = new Compiler("stdlib");
		var wasmCompilers = [for (target in [Wasm32, WasmGc]) {
			target: target,
			compiler: wasmCompiler(target, "static-init")
		}];
		function update(path:String, source:String):Void {
			compiler.update(path, source);
			for (wasm in wasmCompilers)
				wasm.compiler.update(path, source);
		}
		update("catalog/Category.hx",
			'package catalog; enum abstract Category(String) to String { var Welding = "Welding"; }');
		update("catalog/Catalog.hx",
			'package catalog; import catalog.Category; import browser.Browser; class Catalog { public static function seed():Int return Browser.seed; public static final categories:Array<Category> = [Welding]; }');
		update("browser/Browser.hx",
			'package browser; import catalog.Catalog; class Browser { public static final seed = 1; public static final categories:Array<String> = ["All"].concat([for (category in Catalog.categories) (category:String)]); }');
		update("Main.hx", 'import browser.Browser; function main():Int return Browser.categories.length;');
		for (incremental in [false, true]) {
			if (incremental)
				update("catalog/Catalog.hx",
					'package catalog; import catalog.Category; import browser.Browser; class Catalog { public static function seed():Int return Browser.seed; public static final categories:Array<Category> = [Welding, Welding]; }');
			var result = compiler.compile("Main");
			var writes:Array<String> = [];
			for (fn in result.ir.functions)
				if (fn.name.startsWith("__init$part"))
					for (row in fn.body.rows())
						if (fn.body.opcode(row) == compiler.ir.IrOpcode.GlobalSet)
							writes.push(fn.body.symbol(row).name);
			if (writes.indexOf("catalog.Catalog.categories") < 0
				|| writes.indexOf("browser.Browser.categories") < 0
				|| writes.indexOf("catalog.Catalog.categories") > writes.indexOf("browser.Browser.categories"))
				throw 'Cross-module comprehension initialized before its provider (incremental=$incremental): $writes';
			live = LoadedModule.load(result.artifact.hashLink().hashLinkBytes().toBytes(),
				result.artifact.hashLink().runtimeIdentity).unwrap();
			if (live.callInt(live.requireFunctionId("Main.main")) != (incremental ? 3 : 2))
				throw "Cross-module comprehension produced the wrong categories";
			live.dispose();
			for (wasm in wasmCompilers) {
				var ir = wasm.compiler.compile("Main").ir,
					bytes = new WasmBackend().compile(ir, {target: wasm.target, debugNames: true}).bytes;
				HostFiles.writeBytes(SuiteOutput.path('static-init-${wasm.target}-' + (incremental
					? "incremental" : "clean")
					+ ".wasm"), bytes);
			}
		}
		compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			'@:nullSafety(Off) class Missing { public static final values:Array<Int> = null; } class Consumer { public static final count:Int = Missing.values.length; } function main():Int return Consumer.count;');
		var nullResult = compiler.compile("Main");
		var failed = runBytecode(SuiteOutput.path("static-init-null.hl"),
			nullResult.artifact.hashLink().hashLinkBytes().toBytes());
		if (failed.status == 0 || !failed.output.contains('Cannot dereference null static "Missing.values"'))
			throw "Null static dereference at startup did not report an error: " + failed.output;
		println("PASS: static initializers run in Haxe's order");
	}

	static function runBytecode(path:String, bytes:Bytes):{status:Int, output:String} {
		HostFiles.writeBytes(path, bytes);
		var child = ProcessStatus.start(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
		var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString()
			+ ProcessStatus.readAll(ProcessStatus.errors(child)).toString(),
			status = Needed.present(ProcessStatus.wait(child), "child exit code");
		child.close();
		return {status: status, output: output};
	}

	/** A compiler that types a program for Wasm target `target`, as a build for it does. */
	static function wasmCompiler(target:BackendTarget, scope:String):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.configure('$scope-$target', scope, BackendTargets.defines(target == Wasm32 ? "wasm32" : "wasm-gc"));
		return compiler;
	}
}
