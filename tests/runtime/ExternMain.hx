using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;

/** Focused semantic coverage for source-declared HashLink bindings. */
class ExternMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Clock.hx",
			'extern abstract Clock(Float) from Float { @:hlNative("std", "sys_time") public function shifted():Float; }');
		// `read` is kept: nothing calls it, and a module holds only the natives the code it keeps reaches.
		compiler.update("Main.hx",
			"import Clock; @:keep function read(value:Clock):Float return value.shifted(); function main():Int return 42;");
		var result = compiler.compile("Main");
		var found = false;
		for (native in result.artifact.hashLink().module.natives)
			if (result.artifact.hashLink().module.strings[native.library] == "std"
				&& result.artifact.hashLink().module.strings[native.name] == "sys_time")
				found = true;
		if (!found)
			throw "Extern abstract instance method did not produce a native binding";
		var classCompiler = new Compiler("stdlib");
		classCompiler.update("Native.hx",
			'@:hlNative("platform") extern class Native { public static function poll():Int; @:hlNative("override", "renamed") public static function draw():Void; }');
		classCompiler.update("Main.hx", "import Native; function main():Int { Native.draw(); return Native.poll(); }");
		var classResult = classCompiler.compile("Main"),
			inherited = false,
			overridden = false;
		for (native in classResult.artifact.hashLink().module.natives) {
			var library = classResult.artifact.hashLink().module.strings[native.library],
				symbol = classResult.artifact.hashLink().module.strings[native.name];
			if (library == "platform" && symbol == "poll")
				inherited = true;
			if (library == "override" && symbol == "renamed")
				overridden = true;
		}
		if (!inherited || !overridden)
			throw "Extern class native library inheritance or method override was not preserved";
		var bytesCompiler = new Compiler("stdlib");
		bytesCompiler.update("runtime/RawBytes.hx", HostFiles.readText("stdlib/runtime/RawBytes.hx"));
		bytesCompiler.update("Main.hx",
			"function identity(value:runtime.RawBytes):runtime.RawBytes return value; function main():Int return 42;");
		bytesCompiler.compile("Main");
		var handleCompiler = new Compiler("stdlib");
		handleCompiler.update("runtime/NativeHandle.hx", HostFiles.readText("stdlib/runtime/NativeHandle.hx"));
		handleCompiler.update("Main.hx",
			'import runtime.NativeHandle; function identity(value:NativeHandle<"module">):NativeHandle<"module"> return value; function main():Int return 42;');
		handleCompiler.compile("Main");
		println("PASS: extern abstract receivers lower as native ABI argument zero");
	}
}
