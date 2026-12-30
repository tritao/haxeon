using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class CxxSpanMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			bufferPath = Environment.arguments()[2],
			functionsPath = Environment.arguments()[3],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("Buffer.hx", HostFiles.readText(bufferPath));
		compiler.update("cxx_spanFunctions.hx", HostFiles.readText(functionsPath));
		compiler.update("Main.hx",
			'import cxx_span; import Buffer; import cxx_spanFunctions; function main():Int { var buffer = Buffer.fromNative(cxx_span.__cxx_cxxspan__acquire()); var values = std.bytes.Bytes.alloc(4); values.set(0, 1); values.set(1, 2); values.set(2, 3); values.set(3, 4); return buffer.byteCount(values) == 4 && buffer.sum(values) == 10 && cxx_spanFunctions.byteCount(values) == 4 && cxx_spanFunctions.sum(values) == 10 ? 42 : 1; }');
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
