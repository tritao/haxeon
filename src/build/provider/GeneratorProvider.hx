package build.provider;

import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.generator.GeneratorBuild;
import project.CompilerInputs;
import project.ResolvedPackage;
import project.ResolvedPackage.ResolvedGenerator;

/** Lowers a package's `[[generate]]` item into the build-graph action that brings its module up to date (`GeneratorBuild.update`). */
class GeneratorProvider {
	static inline final ACTION_PREFIX = "generate:";

	public static function owns(id:ActionId):Bool
		return StringTools.startsWith(id.key(), ACTION_PREFIX);

	public static function action(resolvedPackage:ResolvedPackage, generator:ResolvedGenerator,
			context:LoweringContext, actionId:ActionId):ExecutionAction {
		var config = generator.config,
			files = CompilerInputs.generatedSource(resolvedPackage, generator, context.layout);
		return ExecutionAction.create(actionId, [], [generator.inputPath], [files.outputPath, files.manifestPath],
			'Generate ${config.kind} ${config.packageName}.${config.name} -> ${files.outputPath}',
			InProcess(GeneratorBuild.arguments(generator), () -> GeneratorBuild.update(generator, files)),
			new ActionFlags().delegated());
	}
}
