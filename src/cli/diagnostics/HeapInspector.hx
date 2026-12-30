package cli.diagnostics;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.ProcessRunner;
import platform.ProcessStatus;
import project.Sdk;
import runtime.DynamicAccess;
import std.fs.Files;
import std.fs.TempDir;
import std.process.Child;

/** Runs the vendored HashLink heap analyzer on a bytecode/dump pair. */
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
					if (argument.startsWith("-"))
						throw new InternalError('Unknown heap option "$argument"');
					paths.push(argument);
			}
		}
		if (capture != null) {
			if (paths.length != 0)
				throw new InternalError("Use --capture or BYTECODE DUMP");
			var directory = HostFiles.fullPath(capture),
				manifestPath = Paths.join([directory, "capture.json"]);
			if (!HostFiles.exists(manifestPath))
				throw new InternalError('Capture manifest is missing: $manifestPath');
			var manifest:Dynamic = DynamicJson.parse(HostFiles.readText(manifestPath));
			if (DynamicAccess.field(manifest, "kind") != "haxeon.capture"
				|| DynamicAccess.field(manifest, "schemaVersion") != 1)
				throw new InternalError("Unsupported capture manifest");
			var artifacts:Dynamic = DynamicAccess.field(manifest, "artifacts");
			paths = [
				captureArtifact(directory, artifacts, "bytecode"),
				captureArtifact(directory, artifacts, "heap")
			];
		}
		if (paths.length != 2)
			throw new InternalError(cli.CliHelp.HEAP_INSPECT_USAGE);
		var bytecode = HostFiles.fullPath(paths[0]),
			dump = HostFiles.fullPath(paths[1]);
		var home = Sdk.current();
		if (home == null)
			throw new InternalError("HAXEON_SDK is missing");
		// The analyzer is HashLink's hlmem, built with the pinned Haxe from the checkout's vendored sources.
		var source = Sdk.requireSource(home, "haxeon heap inspect"),
			haxe = Paths.join([source, ".tools", "haxe", "haxe"]),
			hl = Paths.join([build.HashLinkPath.directory(home), "hl"]),
			hlmem = Paths.join([source, "vendor", "hashlink", "other", "haxelib"]),
			format = Paths.join([source, "vendor", "format"]);
		for (file in [
			bytecode,
			dump,
			haxe,
			hl,
			Paths.join([hlmem, "hlmem", "Main.hx"]),
			Paths.join([format, "format", "hl", "Reader.hx"])
		])
			if (!HostFiles.exists(file) || HostFiles.isDirectory(file))
				throw new InternalError('Heap inspection input is missing: $file');
		var reportPath = report == null
			? Paths.join([Paths.directory(dump), "heap-report.txt"]) : HostFiles.fullPath(report);
		var scratch = switch TempDir.create("haxeon-hlmem-") {
			case Ok(dir): dir;
			case Err(error): throw new InternalError('Could not make a scratch directory: ${error.describe()}');
		}
		defer scratch.dispose();
		return inspect(haxe, hl, hlmem, format, home, scratch.path.join("hlmem.hl"), bytecode, dump, reportPath);
	}

	static function inspect(haxe:String, hl:String, hlmem:String, format:String, home:String, analyzer:String,
			bytecode:String, dump:String,
			reportPath:String):Int {
		var compile = ProcessRunner.run(haxe, [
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
		var process = ProcessStatus.start(hl, [
			analyzer,
			bytecode,
			dump,
			"--no-color",
			"--args",
			"stats",
			"types",
			"quit"
		]);
		var output = ProcessStatus.readAll(ProcessStatus.output(process)).toString()
			+ ProcessStatus.readAll(ProcessStatus.errors(process)).toString();
		var status = ProcessStatus.wait(process);
		process.close();
		Files.createDirectory(Paths.directory(reportPath)).unwrap();
		HostFiles.writeText(reportPath, output);
		if (status != 0) {
			Console.writeError('Heap inspection failed; see $reportPath\n');
			return status;
		}
		for (line in output.split("\n"))
			if (line.contains("live blocks") || line.contains("unresolved type"))
				println(line);
		println('report=$reportPath');
		return 0;
	}

	static function captureArtifact(directory:String, artifacts:Dynamic, name:String):String {
		if (artifacts == null)
			throw new InternalError("Capture manifest has no artifacts");
		var relative:Dynamic = DynamicAccess.field(artifacts, name);
		if (!(relative is String) || relative == "" || Paths.isAbsolute(relative)
			|| relative.contains(".."))
			throw new InternalError('Capture manifest has no valid $name artifact');
		return Paths.join([directory, relative]);
	}
}
