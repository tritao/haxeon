import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Diagnostic.CompileError;
import platform.HostFiles;
import runtime.ValueText;

class MixedArrayLiteralMain {
	static final prefix =
		'class Base { public var value:Int=42; public function new() {} } class Child extends Base { public function new() super(); } ';
	static final cases = [
		// As in Haxe, a literal written where Dynamic is expected is an Array<Dynamic>, so it reads as an Array<Base>.
		'var d:Dynamic=[new Child()];var a:Array<Base>=d;return a[0].value;',
		'var d:Dynamic=[1,2.5];var a:Array<Float>=d;return a[0]+a[1]==3.5?42:1;',
		'var a:Array<Dynamic>=[1,"hello",true,null]; return a[0]==1 && a[1]=="hello" && a[2]==true && a[3]==null ? 42 : 1;',
		'var d:Dynamic=[1,"hello",true]; var a:Array<Dynamic>=d; return a[0]==1 && a[1]=="hello" && a[2]==true ? 42 : 1;',
		'var a=[1,2.5]; return a[0]+a[1]==3.5 ? 42 : 1;',
		'var a=[2.5,1]; return a[0]+a[1]==3.5 ? 42 : 1;',
		'var a=[null,"hello"]; return a[0]==null && a[1]=="hello" ? 42 : 1;',
		'var a=["hello",null]; return a[0]=="hello" && a[1]==null ? 42 : 1;',
		'var a=[null,42]; var n=a[1]; return n==null ? 1 : n;',
		'var a=[42,null]; var n=a[0]; return n==null ? 1 : n;',
		'var a=[new Base(),new Child()]; return a[1].value;',
		'var a=[new Child(),new Base()]; return a[0].value;',
		'var a:Array<Dynamic>=[[1,"x"],true]; var inner:Array<Dynamic>=a[0]; return inner[1]=="x" && a[1]==true ? 42 : 1;',
		'var n=1; var a=[n,(n=2)+0.5]; return a[0]==1.0 && a[1]==2.5 && n==2 ? 42 : 1;',
		'var d:Dynamic=[]; var a:Array<Dynamic>=d; return a.length==0 ? 42 : 1;'
	];

	/** A Dynamic element makes the array (or conditional) Dynamic, rather than requiring the Dynamic value to be the
		other type. Host only: the Wasm backends cannot yet box an anonymous object as Dynamic. */
	static final hostCases = [
		'var d:Dynamic=new Base(); var a=[d,{begin:"b",name:"c"}]; return a.length==2 && a[0]==d && a[1]!=null ? 42 : 1;',
		'var d:Dynamic=new Base(); var a=[{begin:"b",name:"c"},d]; return a.length==2 && a[1]==d && a[0]!=null ? 42 : 1;',
		'var d:Dynamic=new Base(); var pick=d==null; var v=pick ? d : {begin:"b",name:"c"}; var w=pick ? {begin:"b",name:"c"} : d; return v!=d && w==d ? 42 : 1;'
	];

	static function compiler(?target:String):Compiler {
		var c = new Compiler("stdlib");
		if (target != null)
			c.configure("mixed-array-" + target, "mixed-array", BackendTargets.defines(target));
		return c;
	}

	static function source(body:String):String
		return prefix + 'function main():Int { $body }';

	static function main():Void {
		var warm = compiler(),
			warmWasm32 = compiler("wasm32"),
			warmWasmGc = compiler("wasm-gc");
		for (index in 0...cases.length) {
			var src = source(cases[index]);
			for (c in [warm, compiler()]) {
				c.update("Main.hx", src);
				var result = c.compile("Main");
				if (GeneratedProgramRunner.exitCode(result) != 42)
					throw 'Mixed array case $index failed';
			}
			for (pair in [{target: Wasm32, c: warmWasm32}, {target: WasmGc, c: warmWasmGc}]) {
				pair.c.update("Main.hx", src);
				var wasmResult = pair.c.compile("Main");
				HostFiles.writeBytes(SuiteOutput.path('mixed-array-${pair.target}-$index.wasm'),
					new WasmBackend().compile(wasmResult.ir, {
						target: pair.target,
						debugNames: true
					}).bytes);
			}
		}
		HostFiles.writeText(SuiteOutput.path("mixed-array-count.txt"), ValueText.of(cases.length));
		for (index in 0...hostCases.length)
			for (c in [warm, compiler()]) {
				c.update("Main.hx", source(hostCases[index]));
				if (GeneratedProgramRunner.exitCode(c.compile("Main")) != 42)
					throw 'Dynamic join case $index failed';
			}
		for (body in [
			'var a=[1,"x"];',
			'var a=["x",1];',
			'var a:Array<Int>=[1,2.5];',
			'var a:Array<Int>=[1,"x"];',
			'var a:Array<String>=["x",true];'
		])
			for (c in [warm, compiler()]) {
				c.update("Main.hx", source(body + ' return 42;'));
				try {
					c.compile("Main");
				} catch (error:CompileError) {
					if (error.diagnostic.code != "E1003")
						throw error;
					continue;
				}
				throw 'Incompatible array accepted: $body';
			}
		var dependency = compiler();
		dependency.update("Helper.hx", "class Helper { public static function value():Float return 2.5; }");
		dependency.update("Main.hx",
			'import Helper; function main():Int { var a=[1,Helper.value()]; return a[0]+a[1]==3.5 ? 42 : 1; }');
		if (GeneratedProgramRunner.exitCode(dependency.compile("Main")) != 42)
			throw "Numeric dependency case failed";
		dependency.update("Helper.hx", 'class Helper { public static function value():String return "x"; }');
		try {
			dependency.compile("Main");
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1003")
				throw error;
			println("PASS: mixed array context, numeric/nullable/reference joins, boxing, rejection and incremental edits");
			return;
		}
		throw "A dependency edit retained an incompatible element type";
	}
}
