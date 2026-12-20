import compiler.Compiler;
import compiler.backend.hl.IrSharedRuntimeCalls;
import compiler.ir.IrBuilder;

/** Growth, byte bounds (a read or a write outside throws), byte truncation and GC barriers remain correct with inline runtime operations. */
class RuntimeFastPathsMain {
	static final programs = [
		'class Box {public var value:Int;public function new(n:Int)value=n;} function main():Int {var a:Array<Box>=[];a.resize(4096,new Box(0));a.truncate(0);var roots:Array<Box>=[];for(i in 0...20000)roots.push(new Box(i));for(i in 0...2048){a.push(new Box(i));if(i%512==0)std.memory.Collector.collectFully();}std.memory.Collector.collectFully();return a[2047].value==2047 && roots[19999].value==19999?42:1;}',
		'function main():Int { var a:Array<Int>=[];for(i in 0...10000) a.push(i);return a.length==10000 && a[9999]==9999?42:1; }',
		'function main():Int { var a:Array<Float>=[];for(i in 0...1000)a.push(i+0.5);return a.length==1000 && a[999]==999.5?42:1; }',
		'function main():Int { var a:Array<Bool>=[];for(i in 0...1000)a.push(i%2==0);return a[998] && !a[999]?42:1; }',
		'function main():Int { var a:Array<String>=[];for(i in 0...1000)a.push("value"+i);std.memory.Collector.collectFully();return a[999]=="value999"?42:1; }',
		'class Box {public var value:Int;public function new(n:Int) value=n;} function main():Int {var a:Array<Box>=[];for(i in 0...1000)a.push(new Box(i));std.memory.Collector.collectFully();return a[999].value==999?42:1;}',
		'function main():Int {var a:Array<Dynamic>=[];for(i in 0...1000)a.push(i);std.memory.Collector.collectFully();var x:Int=a[999];return x==999?42:1;}',
		'function main():Int {var a:Array<Int64>=[];var n:Int64=42;for(i in 0...1000)a.push(n);return a[999]==n?42:1;}',
		'function main():Int { var a=[1,2,3];a.resize(0);var n=a.push(42);return n==1 && a[0]==42?42:1; }',
		'import std.bytes.Bytes; function main():Int {var b=Bytes.alloc(1000);for(i in 0...1000)b.set(i,i);for(i in 0...1000)if(b.get(i)!=(i&255))return 1;return 42;}',
		'import std.bytes.Bytes; function main():Int {var b=Bytes.alloc(1);b.set(0,-1);return b.get(0)==255?42:1;}',
		'import std.bytes.Bytes; function outside(b:Bytes, i:Int):Bool {try {b.get(i);return false;}catch(e:Exception){return e.message=="the position or range is outside the bytes";}} function main():Int {var b=Bytes.alloc(1);return outside(b,-1) && outside(b,1)?42:1;}',
		'import std.bytes.Bytes; function main():Int {var b=Bytes.alloc(1);try {b.set(1,42);return 1;}catch(e:Exception){return e.message=="the position or range is outside the bytes"?42:2;}}',
		'import std.bytes.Bytes; function main():Int {var b=Bytes.alloc(0);try {b.get(0);return 1;}catch(e:Exception){return 42;}}',
		'import std.bytes.Bytes; @:nullSafety(Off) function main():Int {var b:Bytes=null;try {return b.get(0);}catch(e:Dynamic){return 42;}}'
	];

	static function existingHelper():Void {
		var program = compiler.Frontend.compile("function main():Int return 42;");
		var builder = new IrBuilder(), data = builder.argument("data", Bytes);
		builder.returnValue(builder.call("__bytes_get", [data, builder.constInt(0)], I32));
		var caller = builder.finish("readByte", I32, Ordinary);
		program.functions = [caller];
		var first = IrSharedRuntimeCalls.apply(program);
		if (first.helpers.length != 1)
			throw "Expected one byte read helper";
		var helper = first.program.functions[1];
		program.functions = [caller, helper];
		var again = IrSharedRuntimeCalls.apply(program);
		if (again.helpers.length != 0 || again.program.functions.length != 2 || again.program.functions[1] != helper
			|| again.program.functions[0] == caller)
			throw "A caller must use the existing helper even when it follows the caller";
	}

	static function main():Void {
		existingHelper();
		var warm = create();
		for (index in 0...programs.length)
			for (c in [warm, create()]) {
				c.update("Main.hx", programs[index]);
				var result = c.compile("Main");
				if (GeneratedProgramRunner.exitCode(result) != 42)
					throw 'Runtime fast path case $index failed';
			}
		Sys.println("PASS: runtime fast paths retain growth, GC barriers and byte bounds, cold and incremental");
	}

	static function create():Compiler {
		var c = new Compiler("stdlib");
		return c;
	}
}
