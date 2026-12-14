package build.native;

import build.Artifact;
import build.Artifact.ArtifactKind;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import compiler.core.InternalError;
import haxe.io.Path;
import project.ResolvedPackage;

/** Lowers C sources to object files and only the native library artifacts in the plan. */
@:nullSafety(Strict)
class NativeSourcesProvider {
	public static function lowerPackage(resolvedPackage:ResolvedPackage, artifacts:Array<Artifact>,
			context:LoweringContext):{
				actions:Array<ExecutionAction>,
				artifactActions:Map<String, Array<ActionId>>
			} {
		var library = new NativeLibrary(resolvedPackage.name, resolvedPackage.nativeSources,
			resolvedPackage.includeDirs),
			environment = context.environment,
			layout = context.layout,
			toolchain = new NativeToolchain(environment, context.compilerHome),
			// The runtime's headers as the SDK installs them, in a release as in a checkout.
			includeDirs = library.includeDirs.concat([build.HaxeonSdk.includeDirectory(context.compilerHome)]),
			actions:Array<ExecutionAction> = [],
			artifactActions:Map<String, Array<ActionId>> = [],
			objectPaths:Map<String, String> = [];
		for (artifact in artifacts)
			if (artifact.id.packageId == library.packageName && artifact.id.kind == ArtifactKind.NativeObject) {
				var sourceRelative = artifact.details.get("source"),
					ffiName = artifact.details.get("ffi");
				if (sourceRelative == null)
					throw new InternalError('Native object ${artifact.id} is missing source detail');
				var source = ffiName == null ? Path.join([resolvedPackage.root, sourceRelative])
						: layout.ffiThunkSourcePath(library.packageName, ffiName),
					output = layout.objectPath(library.packageName, sourceRelative),
					id = new ActionId('native-compile:${artifact.id.key()}'),
					inputs = [source],
					dependencies:Array<ActionId> = [for (dependency in artifact.dependencies)
						switch dependency.kind {
							case ArtifactKind.FfiInterface:
								new ActionId('ffi-import:${dependency.key()}');
							case _:
								throw new InternalError('Native object ${artifact.id} has unsupported dependency $dependency');
						}];
				if (ffiName == null)
					inputs = inputs.concat(NativeDependencyScanner.dependencies(source, includeDirs));
				else {
					var ffi = [
						for (candidate in resolvedPackage.ffiImports)
							if (candidate.config.name == ffiName) candidate
					];
					if (ffi.length != 1)
						throw new InternalError('Native object ${artifact.id} refers to missing FFI import $ffiName');
					inputs = inputs.concat([ffi[0].header]).concat(ffi[0].includes);
				}
				var cxx = artifact.details.get("language") == "c++" || toolchain.isCxxSource(source),
					language = cxx ? "C++" : "C",
					standard = artifact.details.get("standard");
				objectPaths.set(artifact.id.key(), output);
				actions.push(new ExecutionAction(id, dependencies, inputs, [output],
					'Compile $language $source -> $output',
					Process(toolchain.compileCommand(source),
					toolchain.compileArguments(source, output, includeDirs, standard, resolvedPackage.root),
					resolvedPackage.root, new Map())));
				artifactActions.set(artifact.id.key(), [id]);
			}
		for (artifact in artifacts)
			if (artifact.id.packageId == library.packageName
				&& (artifact.id.kind == ArtifactKind.NativeStaticLibrary
				|| artifact.id.kind == ArtifactKind.NativeSharedLibrary
				|| artifact.id.kind == ArtifactKind.FfiNativeSharedLibrary)) {
				var objects = [for (dependency in artifact.dependencies) objectPathOf(objectPaths, dependency.key())],
					dependencies = [
						for (dependency in artifact.dependencies)
							new ActionId('native-compile:${dependency.key()}')
					],
					isStatic = artifact.id.kind == ArtifactKind.NativeStaticLibrary,
					ffiName = artifact.details.get("ffi"),
					output = isStatic ? layout.nativeStaticLibraryPath(library.packageName,
						library.packageName) : ffiName == null ? layout.haxeonNativeLibraryPath(library.packageName)
						: layout.ffiNativeLibraryPath(library.packageName,
						ffiName),
					id = new ActionId('${isStatic ? "native-archive" : "native-link"}:${artifact.id.key()}'),
					command = isStatic ? toolchain.archiveCommand() : toolchain.sharedCommand(),
					arguments = isStatic ? toolchain.archiveArguments(output,
						objects) : toolchain.sharedArguments(output, objects);
				// An instrumented module links the hooks, and on MSVC writes a PDB, which the profiler names its functions from.
				var instrumentedLink = !isStatic && toolchain.instrumenting(),
					linkInputs = instrumentedLink ? objects.concat([toolchain.instrumentHooks()]) : objects,
					linkOutputs = instrumentedLink && toolchain.writesDebugDatabase() ? [
						output,
						Path.withoutExtension(output) + ".pdb"
					] : [output];
				actions.push(new ExecutionAction(id, dependencies, linkInputs, linkOutputs,
					'${isStatic ? "Archive" : "Link shared library"} ${ffiName == null ? library.packageName : library.packageName + " FFI " + ffiName} -> $output',
					Process(command, arguments, resolvedPackage.root, new Map())));
				artifactActions.set(artifact.id.key(), [id]);
			}
		return {actions: actions, artifactActions: artifactActions};
	}

	/** The object file the compile action for `key` writes; every dependency of a native library has one. */
	static function objectPathOf(objectPaths:Map<String, String>, key:String):String {
		var path = objectPaths.get(key);
		if (path == null)
			throw new InternalError('Native library dependency $key has no object file');
		return path;
	}
}
