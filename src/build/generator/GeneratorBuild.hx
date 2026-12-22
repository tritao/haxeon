package build.generator;

import build.execution.AtomicFile;
import compiler.core.UsageError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/** CLI entry point for hermetic `[[generate]]` build-graph actions (`haxeon __generate ...`). */
class GeneratorBuild {
	public static function run(args:Array<String>):Int {
		if (args.length < 6 || args.length > 7)
			throw new UsageError("Invalid generator request (expected: kind input package name output manifest [prefix])");
		var kind = args[0],
			inputPath = args[1],
			packageName = args[2],
			className = args[3],
			outputPath = args[4],
			manifestPath = args[5],
			prefix:Null<String> = args.length == 7 && args[6] != "" ? args[6] : null;

		if (!FileSystem.exists(inputPath) || FileSystem.isDirectory(inputPath))
			throw new UsageError('Generator input file not found: $inputPath');

		var generated = switch kind {
			case "hxd-schema":
				HxdSchemaGenerator.generate(File.getContent(inputPath), Path.withoutDirectory(inputPath),
					packageName, className, prefix);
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
