using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.backend.hl.HlOp;
import platform.HostFiles;
import std.process.Environment;

/** Managed byte views alias their source. A loop writes directly but still checks the view's own bounds. */
class BytesViewMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			'
			import std.bytes.Bytes;
			function main():Int {
				var source = Bytes.alloc(4);
				source.set(0, 10);
				source.set(3, 20);
				var view = Bytes.view(source, 1, 2);
				var rejected = 0;
				for (i in -1...3) {
					try {
						view.set(i, 0x12A + i);
					} catch (error:Exception) {
						if (error.message != "the position or range is outside the bytes")
							return 1;
						rejected++;
					}
				}
				return rejected == 2 && view.length == 2 && source.get(0) == 10 && source.get(1) == 42
					&& source.get(2) == 43 && source.get(3) == 20 ? 42 : 1;
			}');
		var artifact = compiler.compile("Main").artifact.hashLink();
		var module = artifact.module, body = module.functions[module.functionNames.indexOf("Main.main")].body;
		var stores = 0;
		for (i in 0...body.length)
			if (body.opcode(i) == HlOp.SetI8)
				stores++;
		if (stores != 1)
			throw 'Expected only the loop byte store inline, found $stores';
		HostFiles.writeBytes(Environment.arguments()[0], artifact.hashLinkBytes().toBytes());
	}
}
