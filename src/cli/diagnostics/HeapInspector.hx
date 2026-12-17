package cli.diagnostics;

import build.execution.ProcessStatus;
import compiler.core.InternalError;
import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/** Runs the vendored HashLink heap analyzer on a bytecode/dump pair. */
@:nullSafety(Strict)
class HeapInspector {
	public static function run(arguments:Array<String>):Int {
		if (arguments.length == 0 || arguments.shift() != "inspect")
			throw new InternalError(cli.CliHelp.HEAP_INSPECT_USAGE);
		var paths:Array<String> = [],
			report:Null<String> = null,
			capture:Null<String> = null;
		while (arguments.length > 0) {
			var argument = arguments.shift();
			if (argument == null)
				continue;
			switch argument {
				case "--report":
					if (arguments.length == 0)
						throw new InternalError("--report requires a path");
					report = arguments.shift();
				case "--capture":
					if (arguments.length == 0)
						throw new InternalError("--capture requires a directory");
					capture = arguments.shift();
				case _:
					if (StringTools.startsWith(argument, "-"))
						throw new InternalError('Unknown heap option "$argument"');
					paths.push(argument);
			}
		}
		if (capture != null) {
			if (paths.length != 0)
				throw new InternalError("Use --capture or BYTECODE DUMP");
			var directory = FileSystem.fullPath(capture),
				manifestPath = Path.join([directory, "capture.json"]);
			if (!FileSystem.exists(manifestPath))
				throw new InternalError('Capture manifest is missing: $manifestPath');
			var manifest:Dynamic = Json.parse(File.getContent(manifestPath));
			if (Reflect.field(manifest, "kind") != "haxeon.capture" || Reflect.field(manifest, "schemaVersion") != 1)
				throw new InternalError("Unsupported capture manifest");
			var artifacts:Dynamic = Reflect.field(manifest, "artifacts");
			paths = [
				captureArtifact(directory, artifacts, "bytecode"),
				captureArtifact(directory, artifacts, "heap")
			];
		}
		if (paths.length != 2)
			throw new InternalError(cli.CliHelp.HEAP_INSPECT_USAGE);
		var bytecode = FileSystem.fullPath(paths[0]),
			dump = FileSystem.fullPath(paths[1]);
		var home = build.Sdk.current();
		if (home == null)
			throw new InternalError("HAXEON_SDK is missing");
		// The analyzer is HashLink's hlmem, built with the pinned Haxe from the checkout's vendored sources.
		var source = build.Sdk.requireSource(home, "haxeon heap inspect"),
			haxe = Path.join([source, ".tools", "haxe", "haxe"]),
			hl = Path.join([build.HashLinkPath.directory(home), "hl"]),
			hlmem = Path.join([source, "vendor", "hashlink", "other", "haxelib"]),
			format = Path.join([source, "vendor", "format"]);
		for (file in [
			bytecode,
			dump,
			haxe,
			hl,
			Path.join([hlmem, "hlmem", "Main.hx"]),
			Path.join([format, "format", "hl", "Reader.hx"])
		])
			if (!FileSystem.exists(file) || FileSystem.isDirectory(file))
				throw new InternalError('Heap inspection input is missing: $file');
		var reportPath = report == null
			? Path.join([Path.directory(dump), "heap-report.txt"]) : FileSystem.fullPath(report);
		var tmpDir = Sys.getEnv("TMPDIR");
		var scratch = Path.join([
			tmpDir == null ? "/tmp" : tmpDir,
			"haxeon-hlmem-" + Std.random(0x7fffffff)
		]);
		FileSystem.createDirectory(scratch);
		var analyzer = Path.join([scratch, "hlmem.hl"]);
		var status = 1;
		try {
			status = inspect(haxe, hl, hlmem, format, home, analyzer, bytecode, dump, reportPath);
		} catch (error:haxe.Exception) {
			cleanup(scratch, analyzer);
			throw error;
		}
		cleanup(scratch, analyzer);
		return status;
	}

	static function inspect(haxe:String, hl:String, hlmem:String, format:String, home:String, analyzer:String,
			bytecode:String, dump:String,
			reportPath:String):Int {
		var compile = build.execution.ProcessRunner.run(haxe, [
			"-cp",
			hlmem,
			"-cp",
			format,
			"-main",
			"hlmem.Main",
			"-hl",
			analyzer
		], home, new Map());
		if (compile != 0)
			return compile;
		var process = new Process(hl, [analyzer, bytecode, dump, "--no-color", "--args", "stats", "types", "quit"]);
		var output = process.stdout.readAll().toString() + process.stderr.readAll().toString();
		var status = ProcessStatus.wait(process);
		process.close();
		ensureDirectory(Path.directory(reportPath));
		File.saveContent(reportPath, output);
		if (status != 0) {
			Sys.stderr().writeString('Heap inspection failed; see $reportPath\n');
			return status;
		}
		for (line in output.split("\n"))
			if (line.indexOf("live blocks") >= 0 || line.indexOf("unresolved type") >= 0)
				Sys.println(line);
		Sys.println('report=$reportPath');
		return 0;
	}

	static function cleanup(scratch:String, analyzer:String):Void {
		if (FileSystem.exists(analyzer))
			FileSystem.deleteFile(analyzer);
		if (FileSystem.exists(scratch))
			FileSystem.deleteDirectory(scratch);
	}

	static function captureArtifact(directory:String, artifacts:Dynamic, name:String):String {
		if (artifacts == null)
			throw new InternalError("Capture manifest has no artifacts");
		var relative:Dynamic = Reflect.field(artifacts, name);
		if (!(relative is String) || relative == "" || Path.isAbsolute(relative)
			|| relative.indexOf("..") >= 0)
			throw new InternalError('Capture manifest has no valid $name artifact');
		return Path.join([directory, relative]);
	}

	static function ensureDirectory(directory:String):Void {
		if (FileSystem.exists(directory))
			return;
		ensureDirectory(Path.directory(directory));
		FileSystem.createDirectory(directory);
	}
}
