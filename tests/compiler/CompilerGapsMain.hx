import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlWriter;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Diagnostic.CompileError;
import sys.io.File;

/**
 * Dynamic boundaries and collection callbacks, exercised on every runtime and with a reused compiler. Three programs read
 * structures out of what Haxe's Json parses, which only Haxe compatibility has, so every program builds with it.
 */
class CompilerGapsMain {
	static final programs = [
		'function main():Int {var d:Dynamic=haxe.Json.parse(haxe.Json.stringify({items:[[{value:42}]]}));var x:{items:Array<Array<{value:Int}>>}=d;return x.items[0][0].value;}',
		'function main():Int {var d:Dynamic=haxe.Json.parse(haxe.Json.stringify({items:[{value:42}]}));var x:{items:Array<{value:Int}>}=d;return x.items[0].value;}',
		'function main():Int {var d:Dynamic={value:"bad"};try {var x:{value:Int}=d;return x.value;}catch(e:RuntimeError){return e.kind==InvalidCast?42:2;}}',
		'function main():Int {var d:Dynamic={value:null};var x:{value:Int}=d;return x.value==0?42:1;}',
		'function main():Int {var d:Dynamic={value:42};try {var x:{value:String}=d;return x.value.byteLength();}catch(e:RuntimeError){return e.kind==InvalidCast?42:2;}}',
		'import haxe.Json; function main():Int {var d:Dynamic=Json.parse("{\\"value\\":42}");var x:{value:Int}=d;return x.value;}',
		'function main():Int {var a:Array<Dynamic>=[{value:42},"hello",true];var d=a[0];return d.value;}',
		'function main():Int { var d:Dynamic={value:42}; var x:{value:Int}=d; return x.value; }',
		'function main():Int { var d:Dynamic={value:42}; var x:{value:Int}=cast d; return x.value; }',
		'function main():Int { var d:Dynamic={value:42}; var x=cast(d,{value:Int}); return x.value; }',
		'function main():Int { var a={value:42}; var d:Dynamic=a; return d.value; }',
		'function main():Int { var d:Dynamic={value:42}; return Reflect.field(d,"value"); }',
		'function main():Int { var d:Dynamic={value:1}; Reflect.setField(d,"value",42); return d.value; }',
		'function main():Int { var d:Dynamic={value:42}; var n=Reflect.fields(d).length; if(!Reflect.hasField(d,"value") || n!=1) return 1; return Reflect.deleteField(d,"value") && !Reflect.hasField(d,"value") ? 42 : 1; }',
		'function main():Int { var d:Dynamic={child:{value:42}}; var x:{child:{value:Int}}=d; return x.child.value; }',
		'function main():Int { var d:Dynamic={value:42}; var x:{value:Int,?other:Int}=d; return x.other==null ? x.value : 1; }',
		'function main():Int { var d:Dynamic=null; var x:Null<{value:Int}>=d; return x==null?42:1; }',
		'function main():Int { var d:Dynamic={value:1}; var x:{missing:Int}=d; return x.missing==0?42:1; }',
		'function main():Int { var calls=0; var make=()->{calls++;return {value:42};}; var d:Dynamic=make(); var x:{value:Int}=d; return calls==1?x.value:1; }',
		'class Box { public function new(){} public function value():Int return 42; } function box():Box return new Box(); function main():Int return box().value();',
		'function values():Array<Int> return [1,42]; function main():Int {var count=0;var found=values().exists(x->{count++;return x==1;});return found && count==1?42:1;}',
		'function main():Int { var a:Array<String>=[];return !a.exists(x->x=="missing")?42:1; }',
		'function main():Int { var a=[1,2];return !a.exists(x->x==42)?42:1; }',
		'function main():Int { var d:Dynamic={value:42}; var x:{value:Int}=d; x.value=9;return d.value==9?42:1; }',
		'typedef Node={value:Int,?next:Node};function main():Int{var d:Dynamic={value:42};var x:Node=d;return x.next==null?x.value:1;}',
		'function main():Int { var d:Dynamic={f:(x:Int)->x+1};var x:{f:Int->Int}=d;return x.f(41); }',
		// A built-in array method forgets no null check, whichever function a target implements it with.
		'typedef Rule={?names:Array<String>};function main():Int {var r:Rule={names:["a"]};return r.names!=null && r.names.indexOf("b")<0 && r.names.indexOf("a")==0?42:1;}',
		'typedef Rule={?name:String,values:Array<Int>};@:pure function count<T>(values:Array<T>):Int return values.length;function main():Int {var r:Rule={name:"ab",values:[1]};return r.name!=null && count(r.values)==1 && r.values.contains(1) && r.name.byteLength()==2?42:1;}',
		'import std.thread.ThreadLocal;function main():Int {var a=new ThreadLocal<Int>(),b=new ThreadLocal<Int>();var unset=a.value==null;a.value=42;return unset && b.value==null && a.value==42?42:1;}'
	];

	static function create(target:BackendTarget):Compiler {
		var c = new Compiler("stdlib");
		c.options = new CompileOptions({compatHaxe: true});
		if (target != HashLink) {
			var name = target == WasmGc ? "wasm-gc" : "wasm32";
			c.configure("gaps:" + name, "gaps:" + name, BackendTargets.defines(name));
		}
		return c;
	}

	static function main():Void {
		for (target in [HashLink, Wasm32, WasmGc]) {
			var warm = create(target);
			for (index in 0...programs.length)
				for (c in [warm, create(target)]) {
					c.update("Main.hx", programs[index]);
					var result = c.compile("Main");
					if (target == HashLink) {
						if (GeneratedProgramRunner.exitCode(result) != 42)
							throw 'Compiler gap case $index failed';
					} else if (c == warm)
						File.saveBytes(SuiteOutput.path('compiler-gaps-$target-$index.wasm'),
							new WasmBackend().compile(result.ir, {
								target: target,
								debugNames: true
							}).bytes);
				}
		}

		var invalid = [
			{
				code: "E1005",
				text: 'class Box{public var value:Int=42;public function new(){}} function main():Int{var x:Null<Box>=new Box();if(x==null)return 1;[1].exists(v->{x=null;return true;});return x.value;}'
			},
			{code: "E1003", text: 'function main():Int{var a=[1,"hello"];return 42;}'}
		];
		for (target in [HashLink, Wasm32, WasmGc]) {
			var warm = create(target);
			for (test in invalid)
				for (c in [warm, create(target)]) {
					c.update("Main.hx", test.text);
					try
						c.compile("Main")
					catch (error:CompileError) {
						if (error.diagnostic.code != test.code)
							throw error;
						continue;
					}
					throw "An unsafe or unsupported conversion was accepted";
				}
		}
		File.saveContent(SuiteOutput.path("compiler-gaps-count.txt"), Std.string(programs.length));
		checkUntypedCatch();
		Sys.println("PASS: Dynamic records as structures, reflection, chained calls and Array.exists, cold and incremental, all targets");
	}

	/**
	 * A catch that names no `RuntimeError` still receives a failed check as one (ADR 0033): the `try` alone brings
	 * `RuntimeError` into the program, so a Wasm module throws through `RuntimeError.raise` where it would otherwise trap.
	 */
	static function checkUntypedCatch():Void {
		var source =
			'function read(a:Array<Int>):Bool { try { return a[15] < 0; } catch (_:Dynamic) { return true; } } '
			+ 'function main():Int return read([1]) ? 42 : 1;';
		for (target in [Wasm32, WasmGc]) {
			var c = create(target);
			c.update("Main.hx", source);
			var result = c.compile("Main");
			if (!Lambda.exists(result.ir.functions, fn -> fn.name == compiler.core.StdlibNames.RUNTIME_ERROR_RAISE))
				throw '$target: a try whose catch names no RuntimeError left out ${compiler.core.StdlibNames.RUNTIME_ERROR_RAISE}';
			var path = SuiteOutput.path('compiler-gaps-untyped-catch-$target.wasm');
			File.saveBytes(path, new WasmBackend().compile(result.ir, {target: target, debugNames: true}).bytes);
			var process = new sys.io.Process("node", [
				"-e",
				'const fs=require("fs"),i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1])));'
					+ 'const r=i.exports.main();if(r!==42)throw Error("result="+r);',
				path
			]),
				error = process.stderr.readAll().toString(),
				status = process.exitCode();
			process.close();
			if (status != 0)
				throw '$target: a failed check inside try/catch(Dynamic) was not caught ($status): $error';
		}
		Sys.println("PASS: a catch that names no RuntimeError catches a failed check on Wasm32 and Wasm GC");
	}
}
