using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

class WireFinalWarmMain {
	static final mainSource = 'import std.wire.JsonWire; import std.wire.MessagePack; function main():Int { '
		+ 'var json:WireRecord = JsonWire.decode<WireRecord>(JsonWire.encode(new WireRecord())).unwrap(); '
		+ 'var binary:WireRecord = MessagePack.decode<WireRecord>(MessagePack.encode(new WireRecord())).unwrap(); '
		+ 'return runtime.ValueText.of(json.value) == "7" && runtime.ValueText.of(binary.value) == "7" ? 42 : 1; }';
	static final initial = '@:wire class WireRecord { @:id(1) public final value:Int = 7; public function new() {} }';
	static final edited =
		'@:wire class WireRecord { @:id(1) public final value:String = "7"; public function new() {} }';

	static function make(record:String):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		// Every build checks what it reuses against what a fresh build makes.
		compiler.options = new CompileOptions({checkReuse: true});
		compiler.update("Main.hx", mainSource);
		compiler.update("WireRecord.hx", record);
		return compiler;
	}

	static function main():Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			throw "TMPDIR is required";
		var prefix = Paths.join([temp, "wire-final-warm-" + SystemRandom.next(1000000000)]);
		var warmPath = prefix + ".warm.hl", coldPath = prefix + ".cold.hl";
		try {
			var warm = make(initial);
			warm.compile("Main");
			warm.update("WireRecord.hx", edited);
			var warmBytes = warm.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			var coldBytes = make(edited).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warmBytes.compare(coldBytes) != 0)
				throw "Warm and cold wire modules differ";
			HostFiles.writeBytes(warmPath, warmBytes);
			HostFiles.writeBytes(coldPath, coldBytes);
			var dir = TestHashLink.directory();
			var hl = Paths.join([dir, HostSystem.systemName() == "Windows" ? "hl.exe" : "hl"]);
			var warmStatus = ProcessStatus.run(hl, [warmPath]),
				coldStatus = ProcessStatus.run(hl, [coldPath]);
			if (warmStatus != 42 || coldStatus != 42)
				throw 'Warm returned $warmStatus, cold returned $coldStatus; expected 42';
		} catch (error:Dynamic) {
			cleanup(warmPath, coldPath);
			throw error;
		}
		cleanup(warmPath, coldPath);
		println("PASS: final wire field type edits agree in warm and cold builds");
	}

	static function cleanup(warmPath:String, coldPath:String):Void {
		if (HostFiles.exists(warmPath))
			HostFiles.deleteFile(warmPath);
		if (HostFiles.exists(coldPath))
			HostFiles.deleteFile(coldPath);
	}
}
