package build.generator;

import build.execution.AtomicFile;
import build.execution.ProcessLock;
import compiler.core.UsageError;
import haxe.io.Path;
import platform.TargetLayout;
import project.CompilerInputs;
import project.CompilerInputs.GeneratedSourceInputs;
import project.ResolvedPackage.ResolvedGenerator;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;

/**
 * Makes the modules that `[[generate]]` items declare. The build's actions (`build.provider.GeneratorProvider`), the linter and
 * the language server all make them here.
 *
 * The projects of a workspace share the files (`ResolvedProject.generatorDirectory`), so no build's own record can say that
 * one is up to date: another project's build may have made it since, from other input. A module depends on its input and its
 * item alone and takes less time to make than a process to start, so each build makes it again in memory, and writes it only
 * where the file differs.
 */
class GeneratorBuild {
	/**
	 * The module last made of each item (`arguments`) in this process, with the input it was made of: the next edit of a watch and
	 * the next project of a workspace's lint mostly ask for the same again.
	 */
	static final made:Map<String, {input:String, module:String}> = [];

	#if (target.threaded && !eval)
	static final madeMutex = new sys.thread.Mutex();
	#end

	/** What tells `generator` from every other item, and says all that its module is made of but the content of its input. */
	public static function arguments(generator:ResolvedGenerator):Array<String> {
		var config = generator.config,
			result = [config.kind, generator.inputPath, config.packageName, config.name];
		if (config.prefix != null)
			result.push('--prefix=${config.prefix}');
		var unitKinds = [for (kind in config.unitTypes.keys()) kind];
		unitKinds.sort(Reflect.compare);
		for (kind in unitKinds)
			result.push('--unit-type=$kind=${config.unitTypes.get(kind)}');
		return result;
	}

	/** The module's text, from the input as it is now. */
	static function generate(generator:ResolvedGenerator):String {
		var config = generator.config, inputPath = generator.inputPath;
		if (!FileSystem.exists(inputPath) || FileSystem.isDirectory(inputPath))
			throw new UsageError('Generator input file not found: $inputPath');
		var item = arguments(generator).join("\n"), input = File.getContent(inputPath);
		#if (target.threaded && !eval)
		madeMutex.acquire();
		#end
		var last = made.get(item);
		#if (target.threaded && !eval)
		madeMutex.release();
		#end
		if (last != null && last.input == input)
			return last.module;
		var module = switch config.kind {
			case "hxon-schema":
				HxonSchemaGenerator.generate(input, Path.withoutDirectory(inputPath), config.packageName, config.name,
					config.prefix, config.unitTypes);
			default:
				throw new UsageError('Unsupported generator kind "${config.kind}"');
		};
		#if (target.threaded && !eval)
		madeMutex.acquire();
		#end
		made.set(item, {input: input, module: module});
		#if (target.threaded && !eval)
		madeMutex.release();
		#end
		return module;
	}

	/**
	 * Brings `files` up to date with `generator`'s input, and answers whether that changed any. Processes that find one out of
	 * date together write it one after another, each from the input as it is by then, so that none puts back a module made from
	 * an older one. Readers need no lock: each file is replaced whole.
	 */
	public static function update(generator:ResolvedGenerator, files:GeneratedSourceInputs):Bool {
		if (holds(files.outputPath, generate(generator)) && holds(files.manifestPath, manifestOf(files)))
			return false;
		var release = ProcessLock.acquire(Path.join([files.directory, ".lock"]),
			'another build to generate ${files.outputPath}');
		try {
			var changedModule = publish(files.outputPath, generate(generator)),
				changedManifest = publish(files.manifestPath, manifestOf(files));
			release();
			return changedModule || changedManifest;
		} catch (error:haxe.Exception) {
			release();
			throw error;
		}
	}

	/** Brings the modules of every `[[generate]]` item of `project` and its dependencies up to date, where `layout` places them. */
	public static function materialize(project:ResolvedProject, layout:TargetLayout):Void
		for (resolvedPackage in project.packages.packages)
			for (generator in resolvedPackage.generators)
				update(generator, CompilerInputs.generatedSource(resolvedPackage, generator, layout));

	/** The list of sources a compile is given (`--sources-file`). */
	static function manifestOf(files:GeneratedSourceInputs):String
		return files.outputPath + "\n";

	static function publish(path:String, text:String):Bool {
		if (holds(path, text))
			return false;
		AtomicFile.writeText(path, text);
		return true;
	}

	/** Whether the file at `path` has the content `text`; not when it cannot be read, as while Windows replaces it. */
	static function holds(path:String, text:String):Bool
		return try FileSystem.exists(path) && File.getContent(path) == text catch (_:haxe.Exception) false;
}
