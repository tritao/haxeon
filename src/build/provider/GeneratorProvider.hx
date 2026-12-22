package build.provider;

import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import haxe.io.Path;
import project.ResolvedPackage;
import project.ResolvedPackage.ResolvedGenerator;
import sys.FileSystem;

/** Lowers a package `[[generate]]` declaration into a hermetic, content-hashed build-graph action. */
class GeneratorProvider {
	static inline final ACTION_PREFIX = "generate:";

	public static function owns(id:ActionId):Bool
		return StringTools.startsWith(id.key(), ACTION_PREFIX);

	public static function action(resolvedPackage:ResolvedPackage, generator:ResolvedGenerator,
			context:LoweringContext, actionId:ActionId):ExecutionAction {
		var command = HashLinkPath.executable(context.compilerHome, "haxeon"),
			config = generator.config,
			outputPath = context.layout.generatorOutputPath(resolvedPackage.name, config.name, config.packageName),
			manifestPath = context.layout.generatorManifestPath(resolvedPackage.name, config.name),
			arguments = [
				"__generate",
				config.kind,
				generator.inputPath,
				config.packageName,
				config.name,
				outputPath,
				manifestPath
			];
		if (config.prefix != null)
			arguments.push(config.prefix);
		var unitKinds = [for (kind in config.unitTypes.keys()) kind];
		unitKinds.sort(Reflect.compare);
		for (kind in unitKinds) {
			var mapped = config.unitTypes.get(kind);
			if (mapped != null)
				arguments.push('--unit-type=$kind=$mapped');
		}
		var inputs = [command, generator.inputPath];
		var cliBytecode = Path.join([HashLinkPath.directory(context.compilerHome), "haxeon-cli.hl"]);
		if (FileSystem.exists(cliBytecode))
			inputs.push(cliBytecode);
		return new ExecutionAction(actionId, [], inputs, [outputPath, manifestPath],
			'Generate ${config.kind} ${config.packageName}.${config.name} -> $outputPath',
			Process(command, arguments, resolvedPackage.root, new Map()), true, false, false, null, true);
	}
}
