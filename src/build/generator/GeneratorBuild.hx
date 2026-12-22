package build.generator;

import build.execution.AtomicFile;
import compiler.core.UsageError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/** CLI entry point for hermetic `[[generate]]` build-graph actions (`haxeon __generate ...`). */
class GeneratorBuild {
	public static function run(args:Array<String>):Int {
		var positional:Array<String> = [];
		var unitTypes = new Map<String, String>();
		for (arg in args) {
			if (StringTools.startsWith(arg, "--unit-type=")) {
				var spec = arg.substr("--unit-type=".length);
				var eq = spec.indexOf("=");
				if (eq <= 0 || eq == spec.length - 1)
					throw new UsageError('Invalid --unit-type specification: "$arg"');
				unitTypes.set(spec.substr(0, eq), spec.substr(eq + 1));
			} else {
				positional.push(arg);
			}
		}
		if (positional.length < 6 || positional.length > 7)
			throw new UsageError("Invalid generator request (expected: kind input package name output manifest [prefix] [--unit-type=kind=type]...)");
		var kind = positional[0],
			inputPath = positional[1],
			packageName = positional[2],
			className = positional[3],
			outputPath = positional[4],
			manifestPath = positional[5],
			prefix:Null<String> = positional.length == 7 && positional[6] != "" ? positional[6] : null;

		if (!FileSystem.exists(inputPath) || FileSystem.isDirectory(inputPath))
			throw new UsageError('Generator input file not found: $inputPath');

		var generated = switch kind {
			case "hxd-schema":
				HxdSchemaGenerator.generate(File.getContent(inputPath), Path.withoutDirectory(inputPath),
					packageName, className, prefix, unitTypes);
			default:
				throw new UsageError('Unsupported generator kind "$kind"');
		};

		publish(outputPath, generated);
		publish(manifestPath, outputPath + "\n");
		return 0;
	}

	static function publish(path:String, text:String):Void {
		if (FileSystem.exists(path) && File.getContent(path) == text)
			return;
		AtomicFile.writeText(path, text);
	}
}
