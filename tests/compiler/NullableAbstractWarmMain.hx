using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

class NullableAbstractWarmMain {
	static final entry =
		'import std.Equality; function main():Int { var a:Null<Wrap>=null, b:Null<Wrap>=null, c:Null<Wrap>=new Wrap(42); return Equality.equals(a,b) && !Equality.equals(a,c) && Equality.equals(c,c) ? 42 : 1; }';
	static final initial = 'abstract Wrap(Int) { public function new(x:Int) this=x; }';
	static final edited =
		'struct Value implements Equatable { public var x:Int; public function new(x:Int) this.x=x; public function equals(other:Value):Bool return x==other.x; } abstract Wrap(Value) { public function new(x:Int) this=new Value(x); }';

	static function make(source:String):Compiler {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		// Every build checks what it reuses against what a fresh build makes.
		c.options = new CompileOptions({checkReuse: true});
		c.update("Main.hx", entry);
		c.update("Wrap.hx", source);
		return c;
	}

	static function main():Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			throw "TMPDIR is required";
		var dir = TestHashLink.directory();
		run(temp, dir);
	}

	static function run(temp:String, dir:String):Void {
		var warm = make(initial);
		warm.compile("Main");
		warm.update("Wrap.hx", edited);
		var a = warm.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
			b = make(edited).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (a.compare(b) != 0)
			throw "warm/cold differ after changing abstract representation";
		warm.update("Wrap.hx", initial);
		var c = warm.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
			d = make(initial).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (c.compare(d) != 0)
			throw "warm/cold differ after restoring abstract representation";
		var path = Paths.join([temp, "nullable-abstract-warm-" + SystemRandom.next(1000000000) + ".hl"]);
		try {
			HostFiles.writeBytes(path, a);
			var status = ProcessStatus.run(Paths.join([dir, HostSystem.systemName() == "Windows" ? "hl.exe" : "hl"]),
				[path]);
			if (status != 42)
				throw 'warm module returned $status';
		} catch (e:Dynamic) {
			if (HostFiles.exists(path))
				HostFiles.deleteFile(path);
			throw e;
		}
		if (HostFiles.exists(path))
			HostFiles.deleteFile(path);
		println("PASS: nullable abstract representation changes agree in warm and cold builds");
	}
}
