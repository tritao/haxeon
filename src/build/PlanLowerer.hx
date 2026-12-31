package build;

import build.Artifact.ArtifactKind;
import build.ProjectBuild;
import build.execution.ActionId;
import build.execution.ActionMerge;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import build.native.ConsoleProgram;
import build.native.NativeCMakeProvider;
import build.native.NativeCargoProvider;
import build.native.NativeHxonProvider;
import build.native.NativeHxonProvider.NativeHxonPackageExport;
import build.native.NativeSourcesProvider;
import build.provider.CompilerProvider;
import build.provider.FfiProvider;
import build.provider.GeneratorProvider;
import build.provider.RuntimeProvider;
import build.provider.ShaderProvider;
import compiler.core.InternalError;
import project.ResolvedPackage;
import project.ResolvedProject;
import project.ShaderInputs;

/** Orchestrates provider lowering without owning provider-specific commands. */
class PlanLowerer {
	public static function lower(plan:BuildPlan, context:LoweringContext):ExecutionPlan {
		var actions:Array<ExecutionAction> = [],
			artifactActions:Map<String, Array<ActionId>> = [];
		for (artifact in plan.artifacts)
			if (artifact.id.kind == ArtifactKind.NativeRuntime) {
				var runtimeActions = RuntimeProvider.lower(context);
				actions = actions.concat(runtimeActions);
				artifactActions.set(artifact.id.key(), [runtimeActions[runtimeActions.length - 1].id]);
			}

		var project = context.project;
		if (project != null) {
			var buildDirectory = ProjectBuild.outputDirectory(project, context.environment.instrument != null),
				shaderRoot = ShaderInputs.output(buildDirectory, context.environment.target),
				shaders = ShaderProvider.action(project, context, shaderRoot);
			if (shaders != null)
				actions.push(shaders);
			for (artifact in plan.artifacts)
				if (artifact.id.kind == ArtifactKind.FfiInterface) {
					var resolvedPackage = project.packages.get(artifact.id.packageId),
						name = artifact.details.get("name"),
						imports = resolvedPackage == null
							? [] : [for (ffi in resolvedPackage.ffiImports) if (ffi.config.name == name) ffi];
					if (resolvedPackage == null || name == null || imports.length != 1)
						throw new InternalError("No resolved FFI import " + name + " for package "
							+ artifact.id.packageId);
					var output = context.layout.ffiInterfacePath(resolvedPackage.name, name),
						actionId = new ActionId("ffi-import:" + artifact.id.key());
					actions.push(FfiProvider.action(resolvedPackage, imports[0], context, actionId, output));
					artifactActions.set(artifact.id.key(), [actionId]);
				} else if (artifact.id.kind == ArtifactKind.GeneratedSource) {
					var resolvedPackage = project.packages.get(artifact.id.packageId),
						name = artifact.details.get("name"),
						matches = resolvedPackage == null
							? [] : [for (gen in resolvedPackage.generators) if (gen.config.name == name) gen];
					if (resolvedPackage == null || name == null || matches.length != 1)
						throw new InternalError("No resolved generator " + name + " for package "
							+ artifact.id.packageId);
					var actionId = new ActionId("generate:" + artifact.id.key());
					actions.push(GeneratorProvider.action(resolvedPackage, matches[0], context, actionId));
					artifactActions.set(artifact.id.key(), [actionId]);
				}
			// The packages whose directories under `native/` this plan writes, lowered in dependency order so cross-package
			// `native.hxon` dependencies see their dependencies' exported headers, defines, and link libraries.
			var nativePackages = new Map<String, Bool>(),
				hxonExports = new Map<String, NativeHxonPackageExport>(),
				loweredNative = new Map<String, Bool>(),
				linked = plan.artifacts.any(artifact -> artifact.id.kind == ArtifactKind.Executable)
					? [
						for (resolved in ConsoleProgram.linkedPackages(project, context.environment.target))
							resolved.name
					] : [],
				skipNative = context.nativesFromHost || context.checkOnly || context.skipNative;
			final activeProject = project;
			function lowerNativePackage(resolvedPackage:ResolvedPackage):Void {
				if (loweredNative.exists(resolvedPackage.name))
					return;
				loweredNative.set(resolvedPackage.name, true);
				for (depName in resolvedPackage.dependencies) {
					var depPackage = activeProject.packages.get(depName);
					if (depPackage != null)
						lowerNativePackage(depPackage);
				}
				if (skipNative || linked.indexOf(resolvedPackage.name) >= 0)
					return;
				if (context.skipUnsupportedWasmNative
					&& NativeTargetSupport.isSkippedForWasm(resolvedPackage.manifest.native,
					context.environment.target))
					return;
				if (!(resolvedPackage.nativeSources.length > 0
					|| (resolvedPackage.manifest.native != null
					&& (resolvedPackage.manifest.native.cmake != null
					|| resolvedPackage.manifest.native.cargo != null
					|| resolvedPackage.manifest.native.hxon != null))))
					return;
				var packageArtifacts = [
					for (artifact in plan.artifacts)
						if (artifact.id.packageId == resolvedPackage.name) artifact
				];
				if (resolvedPackage.nativeSources.length > 0) {
					var lowered = NativeSourcesProvider.lowerPackage(resolvedPackage, packageArtifacts, context);
					actions = actions.concat(lowered.actions);
					for (key => value in lowered.artifactActions)
						artifactActions.set(key, value);
				} else if (resolvedPackage.manifest.native != null && resolvedPackage.manifest.native.cargo != null) {
					var lowered = NativeCargoProvider.lowerPackage(resolvedPackage, packageArtifacts, context);
					actions = actions.concat(lowered.actions);
					for (key => value in lowered.artifactActions)
						artifactActions.set(key, value);
				} else if (resolvedPackage.manifest.native != null && resolvedPackage.manifest.native.hxon != null) {
					var lowered = NativeHxonProvider.lowerPackage(resolvedPackage, packageArtifacts, context,
						hxonExports);
					actions = actions.concat(lowered.actions);
					for (key => value in lowered.artifactActions)
						artifactActions.set(key, value);
					hxonExports.set(resolvedPackage.name, lowered.export);
				} else {
					var lowered = NativeCMakeProvider.lowerPackage(resolvedPackage, packageArtifacts, context);
					actions = actions.concat(lowered.actions);
					for (key => value in lowered.artifactActions)
						artifactActions.set(key, value);
				}
				nativePackages.set(resolvedPackage.name, true);
			}
			for (resolvedPackage in project.packages.packages)
				lowerNativePackage(resolvedPackage);
			var prune:Null<ExecutionAction> = null;
			if (!skipNative) {
				for (artifact in plan.artifacts)
					if (artifact.id.kind == ArtifactKind.FfiInterface)
						nativePackages.set(artifact.id.packageId, true);
				prune = NativeCMakeProvider.pruneAction(context, nativePackages, actions);
				if (prune != null)
					actions.push(prune);
			}

			// A package type-checks whole only for the host: a Wasm build compiles what it reaches, so it takes no units.
			var lowerUnits = !context.selfHosted && !context.checkOnly && !context.live
				&& !context.environment.target.isAndroid() && !context.environment.target.isWasm()
				&& build.execution.CompilerClient.resolvedUnitCache(context.unitCache,
				context.environment.buildRoot) != "off";
			var aheadOfTimePlan = false;
			for (artifact in plan.artifacts)
				if (artifact.id.kind == ArtifactKind.CModule) {
					aheadOfTimePlan = true;
					break;
				}
			var unitStamps:Array<String> = [];
			if (lowerUnits) {
				// A unit after the units it reads: the plan keeps its artifacts in key order, not in dependency order.
				final unitProject:ResolvedProject = project;
				function lowerUnit(artifact:Artifact):Void {
					if (artifactActions.exists(artifact.id.key()))
						return;
					var resolvedPackage = unitProject.packages.get(artifact.id.packageId);
					if (resolvedPackage == null)
						throw new InternalError('No resolved package "${artifact.id.packageId}" for compilation unit ${artifact.id}');
					var unitDeps:Array<ActionId> = [];
					for (dependency in artifact.dependencies) {
						if (dependency.kind == ArtifactKind.CompilationUnit) {
							var unit = plan.artifact(dependency);
							if (unit != null)
								lowerUnit(unit);
						}
						var loweredDependency = artifactActions.get(dependency.key());
						if (loweredDependency == null)
							throw new InternalError('No lowered action for required artifact $dependency');
						if (dependency.kind == ArtifactKind.CompilationUnit
							|| dependency.kind == ArtifactKind.FfiInterface
							|| dependency.kind == ArtifactKind.GeneratedSource)
							unitDeps = unitDeps.concat(loweredDependency);
					}
					var actionId = new ActionId('compile-unit:${artifact.id.key()}');
					artifactActions.set(artifact.id.key(), [actionId]);
					unitStamps.push(context.layout.compilationUnitStampPath(resolvedPackage.name));
					actions.push(CompilerProvider.unitAction(resolvedPackage, unitProject, context, actionId, unitDeps,
						aheadOfTimePlan));
				}
				for (artifact in plan.artifacts)
					if (artifact.id.kind == ArtifactKind.CompilationUnit)
						lowerUnit(artifact);
			}

			for (artifact in plan.artifacts)
				switch artifact.id.kind {
					case HashLinkModule | WasmModule | CModule:
						// The compiler reads the FFI interfaces a module imports and nothing else of the project's native code: the
						// libraries the module loads are built beside it, so a long native build and the compile overlap. Whatever
						// runs the module waits for the whole build of its project (see `WorkspaceBuild.withTests`).
						var dependencies:Array<ActionId> = [];
						for (dependency in artifact.dependencies) {
							if (dependency.kind == ArtifactKind.CompilationUnit && !lowerUnits)
								continue;
							var loweredDependency = artifactActions.get(dependency.key());
							if (loweredDependency == null)
								throw new InternalError('No lowered action for required artifact $dependency');
							if (dependency.kind == ArtifactKind.FfiInterface
								|| dependency.kind == ArtifactKind.GeneratedSource
								|| dependency.kind == ArtifactKind.CompilationUnit)
								dependencies = dependencies.concat(loweredDependency);
						}
						if (shaders != null)
							dependencies.push(shaders.id);
						var destination = context.output == null ? (artifact.id.kind == ArtifactKind.WasmModule
							? context.layout.wasmModulePath(artifact.id.packageId)
							: context.layout.hashLinkModulePath(artifact.id.packageId)) : context.output;
						var actionId = new ActionId('compile-project:${artifact.id.key()}');
						artifactActions.set(artifact.id.key(), [actionId]);
						actions.push(CompilerProvider.action(project, context, actionId, dependencies,
							destination, artifact.id.kind == ArtifactKind.CModule,
							shaders == null ? null : shaderRoot, unitStamps.length > 0 ? unitStamps : null));
					case FfiInterface | GeneratedSource | CompilationUnit | Executable:
					default:
						if (artifact.id.kind != ArtifactKind.NativeRuntime
							&& artifact.id.kind != ArtifactKind.NativeObject
							&& artifact.id.kind != ArtifactKind.NativeStaticLibrary
							&& artifact.id.kind != ArtifactKind.NativeSharedLibrary
							&& artifact.id.kind != ArtifactKind.FfiNativeSharedLibrary)
							throw new InternalError('No build provider is registered for artifact ${artifact.id}');
				}
			// A console program's executable comes once its module and every library it ships with have actions.
			for (artifact in plan.artifacts)
				if (artifact.id.kind == ArtifactKind.Executable) {
					var module = context.output;
					if (module == null)
						throw new InternalError("A console program's executable needs the path of its C module");
					actions = actions.concat(ConsoleProgram.lower(artifact, module, buildDirectory, context, actions,
						artifactActions, prune == null ? null : prune.id, hxonExports));
				}
		} else if (actions.length == 0)
			throw new InternalError('No build provider is registered for artifacts in this plan');
		// Shared CMake trees are requested by every package that builds the same (source, target), and the native toolchain
		// probe by every package of a project whose trees share the native cache.
		return new ExecutionPlan(ActionMerge.dedupe(actions));
	}
}
