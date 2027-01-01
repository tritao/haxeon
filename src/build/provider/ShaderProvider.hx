package build.provider;

import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import compiler.core.JsonText;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target.TargetOs;
import project.ResolvedProject;
import project.ShaderInputs;

class ShaderProvider {
	static inline final ACTION_PREFIX = "compile-shaders:";

	public static function owns(id:ActionId):Bool
		return id.key().startsWith(ACTION_PREFIX);

	public static function action(project:ResolvedProject, context:LoweringContext,
			output:String):Null<ExecutionAction> {
		var roots = ShaderInputs.roots(project), variants = projectVariants(project);
		var manifest = ShaderInputs.sources(output);
		if (roots.length == 0 && variants == "{}"
			&& (!HostFiles.exists(manifest) || HostFiles.readText(manifest) == ""))
			return null;
		var target = switch context.environment.target.os {
			case Linux: "glsl410";
			case Wasm | Android: "glsl300es";
			case Windows: "hlsl5";
			case MacOS: "metal_macos";
			case Other("ios"): "metal_ios";
			case Other(name): throw new UsageError('Shader generation does not support $name');
		};
		var command = HashLinkPath.executable(context.compilerHome, "haxeon");
		var args = [
			"__generate-shaders",
			project.root,
			output,
			target,
			'${context.reportStyle.diagnosticFormat}',
			variants,
			JsonText.strings(roots)
		];
		var inputs = [command];
		var outputs = [ShaderInputs.sources(output), ShaderInputs.dependencies(output)];
		// The shader tool checks its inputs per module and rewrites changed output.
		return new ExecutionAction(new ActionId(ACTION_PREFIX + project.rootPackage.name), [], inputs, outputs,
			"Generate shader modules",
			Process(command, args, project.root, []), false, true);
	}

	/** The packages' shader variants as JSON: module, then variant name, then its defines. */
	static function projectVariants(project:ResolvedProject):String {
		var out = JsonText.writer().beginObject(), declared:Map<String, Bool> = [];
		for (item in project.packages.packages) {
			for (module => entries in item.manifest.shaderVariants) {
				if (declared.exists(module))
					throw new UsageError('Multiple packages declare shader variants for $module');
				declared.set(module, true);
				out.name(module).beginObject();
				for (name => defines in entries)
					out.name(name).strings(defines);
				out.endObject();
			}
		}
		return out.endObject().toString();
	}
}
