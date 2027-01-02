using compiler.compilation.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/** A shared generic owner must not reinterpret scalar map storage as a reference map. */
class GenericScalarMapOwnerMain {
	static final declaration =
		'class ReadView<V> {
 final values:Map<String,V>;
 public function new(values:Map<String,V>) this.values=values;
 public function read(key:String):Null<V> return values.get(key);
}
';

	static function rejects(source:String, owner:String):Void {
		var failure:Null<String> = null;
		try Frontend.compile(source) catch (error:Dynamic) failure = ValueText.of(error);
		expectDiagnostic(failure, owner);
	}

	static function expectDiagnostic(failure:Null<String>, owner:String):Void {
		if (failure == null || !failure.contains("E1009") || !failure.contains(owner)
			|| !failure.contains("scalar map values in unspecialized generic owners are not supported yet"))
			throw 'Expected scalar-map owner diagnostic for $owner, got: $failure';
	}

	static function main():Void {
		// String and an erased reference use the same storage. A scalar still needs its own layout.
		var strings = new Compiler("stdlib");
		strings.update("Main.hx", declaration
			+ 'function main():Int { var map:Map<String,String>=[]; map.set("key","value"); '
			+ 'var view=new ReadView<String>(map); return view.read("key")=="value" ? 42 : 1; }');
		if (GeneratedProgramRunner.exitCode(strings.compile("Main")) != 42)
			throw "A shared generic map lost its string value";
		for (type in ["Bool", "Int", "Int64", "Float"])
			rejects(declaration
				+ 'function main():Int { var map:Map<String,$type>=[]; var view=new ReadView<$type>(map); return 0; }',
				'ReadView<$type>');
		rejects(declaration
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new ReadView(map); return 0; }',
			'ReadView<Bool>');
		rejects('typedef Values<V> = Map<String,V>;\n' + declaration.replace("Map<String,V>", "Values<V>")
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new ReadView<Bool>(map); return 0; }',
			'ReadView<Bool>');
		rejects(declaration
			+ 'class Child<T> extends ReadView<T> { public function new(map:Map<String,T>) super(map); }\n'
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new Child<Bool>(map); return 0; }',
			'Child<Bool>');
		rejects(declaration.replace("String", "Int")
			+ 'function main():Int { var map:Map<Int,Bool>=[]; var view=new ReadView<Bool>(map); return 0; }',
			'ReadView<Bool>');
		rejects('class NullableView<V> { final values:Null<Map<String,V>>; public function new(values:Null<Map<String,V>>) this.values=values; } '
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new NullableView<Bool>(map); return 0; }',
			'NullableView<Bool>');
		// An owner holding its parameter in a structure is specialized for it, so its map keeps the scalar storage.
		Frontend.compile('typedef Row<V> = {values:Map<String,V>}; typedef Rows<V> = {stable:Row<Bool>, changing:Row<V>}; '
			+ 'class Multi<V> { final rows:Rows<V>; public function new(rows:Rows<V>) this.rows=rows; } '
			+ 'function main():Int { var map:Map<String,Bool>=[]; var row:Row<Bool>={values:map}; var view=new Multi<Bool>({stable:row,changing:row}); return 0; }');
		Frontend.compile('class Reference { public function new() {} } ' + declaration
			+ 'function main():Int { var map:Map<String,Reference>=[]; var view=new ReadView<Reference>(map); return 0; }');
		rejects(declaration
			+ 'function main():Int { var map:Map<String,Null<Bool>>=[]; var view=new ReadView<Null<Bool>>(map); return 0; }',
			'ReadView<Null<Bool>>');
		Frontend.compile(declaration.replace("ReadView<V>", "ReadView<V:Equatable>")
			+ 'function main():Int { var map:Map<String,Null<Bool>>=[]; var view=new ReadView<Null<Bool>>(map); return 0; }');
		Frontend.compile(declaration
			+ 'function main():Int { var map:Map<String,Dynamic>=[]; var view=new ReadView<Dynamic>(map); return 0; }');
		Frontend.compile(declaration.replace("Map<String,V>", "Map<String,Bool>").replace("Null<V>", "Null<Bool>")
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new ReadView<Int>(map); return 0; }');
		Frontend.compile(declaration.replace("ReadView<V>", "ReadView<V:Equatable>")
			+ 'function main():Int { var map:Map<String,Bool>=[]; var view=new ReadView<Bool>(map); return 0; }');
		var probe = HostFiles.readText("tests/fixtures/generic-scalar-map-owner/Probe.hx");
		for (target in ["hl", "wasm32", "wasm-gc"]) for (inlining in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.configure("map-owner-" + target + inlining, "map-owner",
				BackendTargets.defines(target));
			compiler.options = new CompileOptions({inlining: inlining});
			var fixed = probe.replace("Map<String,V>", "Map<String,Bool>").replace("Null<V>", "Null<Bool>");
			compiler.update("Probe.hx", fixed);
			compiler.compile("Probe");
			compiler.update("Probe.hx", probe);
			var failure:Null<String> = null;
			try compiler.compile("Probe") catch (error:Dynamic) failure = ValueText.of(error);
			expectDiagnostic(failure, "ReadView<Bool>");
			compiler.update("Probe.hx", fixed);
			compiler.compile("Probe");
			checkOwnedMaps(target, inlining);
		}
		println("PASS: unsupported scalar-map owners fail closed; supported concrete and specialized fields remain valid");
	}
	static function checkOwnedMaps(target:String, inlining:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.configure("owned-map-" + target + inlining, "owned-map",
			BackendTargets.defines(target));
		compiler.options = new CompileOptions({inlining: inlining});
		compiler.update("PendingResources.hx",
			HostFiles.readText("tests/fixtures/generic-scalar-map-owner/PendingResources.hx"));
		compiler.update("Main.hx", 'function main():Int {'
			+ 'var p=new PendingResources<String>(); p.add("first","font-a"); p.add("second","font-b"); '
			+ 'if(p.remaining!=2 || p.resolve("first")!="font-a" || p.remaining!=1)return 1; p.cancel(); '
			+ 'if(p.remaining!=0 || p.resolve("second")!=null)return 2; '
			+ 'var b=new PendingResources<Bool>(); b.add("false",false); b.add("true",true); '
			+ 'if(b.resolve("false")!=false || b.remaining!=1)return 3; b.cancel(); '
			+ 'return b.remaining==0 && b.resolve("true")==null ?42:4; }');
		var result = compiler.compile("Main"), root = Environment.variable("TMPDIR");
		if (root == null) root = "out";
		var path = root + "/owned-map-" + target + inlining + "-" + SystemRandom.next(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		HostFiles.writeBytes(path,
			target == "hl"
			? result.artifact.hashLink().hashLinkBytes().toBytes() : new WasmBackend().compile(result.ir,
			{
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true
			}).bytes);
		var js =
			'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;const r=e.main();if(r!==42)throw Error("owned map "+r);';
		var child = new TestProcess(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
			"-e",
			js,
			path
		]);
		var output = child.stdout.text(),
			error = child.stderr.text(),
			status = child.exitCode();
		child.close();
		HostFiles.deleteFile(path);
		if (status != (target == "hl" ? 42 : 0))
			throw 'Owned maps failed on $target inline=$inlining: $status $output $error';
		println('PASS: original String and Bool pending resources on $target, inline=$inlining');
	}

}
