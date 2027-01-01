using compiler.compilation.BackendArtifacts;
import compiler.Compiler;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import platform.HostFiles;
import std.process.Environment;

class CollectionMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.registerNative("array_int_init", "runtime_array_interop", "array_int_init",
			[CompilerType.TInstance(Class, DeclarationId.of("IntArray"), [])], CompilerType.TVoid);
		compiler.registerNative("array_int_push", "runtime_array_interop", "array_int_push", [
			CompilerType.TInstance(Class, DeclarationId.of("IntArray"), []),
			CompilerType.TInt
		],
			CompilerType.TVoid);
		compiler.registerNative("array_int_get", "runtime_array_interop", "array_int_get", [
			CompilerType.TInstance(Class, DeclarationId.of("IntArray"), []),
			CompilerType.TInt
		],
			CompilerType.TInt);
		compiler.registerNative("array_int_length", "runtime_array_interop", "array_int_length",
			[CompilerType.TInstance(Class, DeclarationId.of("IntArray"), [])], CompilerType.TInt);
		compiler.update("Main.hx",
			"@:nullSafety(Off) class IntArray { public var storage:runtime.RawBytes; public var length:Int; public function new() { array_int_init(this); } public function push(value:Int):Void { array_int_push(this, value); } public function get(index:Int):Int { return array_int_get(this, index); } } function main():Int { var values = new IntArray(); values.push(41); return values.get(0) + values.length; }");
		var result = compiler.compile("Main");
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
