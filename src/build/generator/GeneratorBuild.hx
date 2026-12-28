package build.generator;

import build.execution.AtomicFile;
import compiler.core.TextDigest;
import compiler.core.UsageError;
import haxe.io.Path;
import platform.TargetLayout;
import project.PackageManifest.GenerateManifest;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;

/** CLI entry point and in-process materializer for hermetic `[[generate]]` build-graph actions (`haxeon __generate ...`). */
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

		generate(kind, inputPath, packageName, className, outputPath, manifestPath, prefix, unitTypes);
		return 0;
	}

	/** Runs one `[[generate]]` action in process, publishing its output and manifest only when their contents change. */
	public static function generate(kind:String, inputPath:String, packageName:String, className:String,
			outputPath:String, manifestPath:String, ?prefix:String, ?unitTypes:Map<String, String>):Void {
		if (!FileSystem.exists(inputPath) || FileSystem.isDirectory(inputPath))
			throw new UsageError('Generator input file not found: $inputPath');

		var generated = switch kind {
			case "hxon-schema":
				HxonSchemaGenerator.generate(File.getContent(inputPath), Path.withoutDirectory(inputPath),
					packageName, className, prefix, unitTypes);
			default:
				throw new UsageError('Unsupported generator kind "$kind"');
		};

		publish(outputPath, generated);
		publish(manifestPath, outputPath + "\n");
	}

	/**
	 * Ensures every `[[generate]]` item declared by `project` or any transitive dependency is materialized under `layout`,
	 * skipping items whose input and configuration fingerprint already match on disk. Returns the generated source roots.
	 */
	public static function materialize(project:ResolvedProject, layout:TargetLayout):Array<String> {
		var roots:Array<String> = [];
		for (resolvedPackage in project.packages.packages) {
			for (gen in resolvedPackage.generators) {
				var config = gen.config,
					sourceRoot = layout.generatorSourcesRoot(resolvedPackage.name, config.name),
					manifestPath = layout.generatorManifestPath(resolvedPackage.name, config.name),
					outputPath = layout.generatorOutputPath(resolvedPackage.name, config.name, config.packageName),
					stampPath = Path.join([layout.generatorRoot(resolvedPackage.name, config.name), "input.sha256"]),
					digest = fingerprint(config, gen.inputPath);
				if (!FileSystem.exists(outputPath) || !FileSystem.exists(manifestPath)
					|| !FileSystem.exists(stampPath) || File.getContent(stampPath) != digest) {
					generate(config.kind, gen.inputPath, config.packageName, config.name, outputPath,
						manifestPath, config.prefix, config.unitTypes);
					publish(stampPath, digest);
				}
				if (roots.indexOf(sourceRoot) < 0)
					roots.push(sourceRoot);
			}
		}
		return roots;
	}

	/** Content-and-configuration fingerprint of one `[[generate]]` item, matching `generate`'s input validation. */
	static function fingerprint(config:GenerateManifest, inputPath:String):String {
		if (!FileSystem.exists(inputPath) || FileSystem.isDirectory(inputPath))
			throw new UsageError('Generator input file not found: $inputPath');
		var buffer = new StringBuf();
		function add(value:String):Void {
			buffer.add(value.length);
			buffer.add(":");
			buffer.add(value);
			buffer.add("\n");
		}
		add("gen-v1");
		add(config.kind);
		add(config.packageName);
		add(config.name);
		add(config.prefix ?? "");
		var unitKinds = [for (kind in config.unitTypes.keys()) kind];
		unitKinds.sort(Reflect.compare);
		for (kind in unitKinds) {
			add(kind);
			add(config.unitTypes.get(kind) ?? "");
		}
		add(File.getContent(inputPath));
		return TextDigest.sha256(buffer.toString());
	}

	static function publish(path:String, text:String):Void {
		if (FileSystem.exists(path) && File.getContent(path) == text)
			return;
		AtomicFile.writeText(path, text);
	}
}
