package build.provider;

import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import compiler.core.DynamicJson;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target.TargetOs;
import project.ResolvedProject;
import project.ShaderInputs;
import runtime.DynamicAccess;

class ShaderProvider {
	static inline final ACTION_PREFIX = "compile-shaders:";

	public static function owns(id:ActionId):Bool
		return id.key().startsWith(ACTION_PREFIX);

	public static function action(project:ResolvedProject, context:LoweringContext,
			output:String):Null<ExecutionAction> {
		var roots = ShaderInputs.roots(project), variants = projectVariants(project);
		var manifest = ShaderInputs.sources(output);
		if (roots.length == 0 && DynamicAccess.fields(variants).length == 0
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
			DynamicJson.stringify(variants),
			DynamicJson.stringify(roots)
		];
		var inputs = [command];
		var outputs = [ShaderInputs.sources(output), ShaderInputs.dependencies(output)];
		// The shader tool checks its inputs per module and rewrites changed output.
		return new ExecutionAction(new ActionId(ACTION_PREFIX + project.rootPackage.name), [], inputs, outputs,
			"Generate shader modules",
			Process(command, args, project.root, []), false, true);
	}

	static function projectVariants(project:ResolvedProject):Dynamic {
		var value = {};
		for (item in project.packages.packages) {
			for (module => entries in item.manifest.shaderVariants) {
				var rows = {};
				for (name => defines in entries)
					DynamicAccess.setField(rows, name, defines);
				if (DynamicAccess.hasField(value, module))
					throw new UsageError('Multiple packages declare shader variants for $module');
				DynamicAccess.setField(value, module, rows);
			}
		}
		return value;
	}
}
