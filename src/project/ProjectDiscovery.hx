package project;

import compiler.core.Paths;
import platform.HostFiles;
import platform.Target;
import project.sources.PathSourceAcquirer;
#if !wasm
import project.Sdk;
import project.sources.ProjectSourceAcquirer;
import project.sources.SourceCache;
#end

/** How a project's package graph is resolved for a command, a build or the editor. */
class ProjectDiscovery {
	/** Resolves path and workspace dependencies only, which are already on disk. */
	public static function discover(manifestPath:String):ResolvedProject
		return new PackageResolver(new PathSourceAcquirer()).resolve(manifestPath);

	/**
	 * Resolves as every `haxeon` command does: through the source cache, and with `haxeon.lock` beside the manifest when there
	 * is one, which the graph must then match. `offline` is for the editor: a Git dependency comes only from a checkout the
	 * cache already holds, at the commit the lockfile names, and one that is missing is an error to fix with `haxeon install`
	 * rather than a fetch. `program` is a root manifest made in memory, placed at `manifestPath` (`PackageResolver.resolve`).
	 * `requireNativeInputs` is `false` for check-only commands that never build native libraries.
	 */
	public static function resolve(manifestPath:String, ?target:Target, offline:Bool = false,
			?program:PackageManifest, requireNativeInputs:Bool = true):ResolvedProject {
		#if wasm
		return resolveWith(new PackageResolver(new PathSourceAcquirer()), manifestPath, target, program,
			requireNativeInputs);
		#else
		return resolveWith(new PackageResolver(sourceAcquirer(offline)), manifestPath, target, program,
			requireNativeInputs);
		#end
	}

	/** Resolves using a caller-owned `PackageResolver` (e.g. a batch-cached resolver across a workspace). */
	public static function resolveWith(resolver:PackageResolver, manifestPath:String, ?target:Target,
			?program:PackageManifest, requireNativeInputs:Bool = true):ResolvedProject {
		var lockPath = lockfilePath(manifestPath),
			lockfile = HostFiles.exists(lockPath)
				? PackageLockfile.parse(lockPath, HostFiles.readText(lockPath)) : null;
		return resolver.resolve(manifestPath, lockfile, lockfile != null, target, program, false, requireNativeInputs);
	}

	#if !wasm
	/** What every `haxeon` command acquires packages with: the source cache, and the SDK's registry as the `haxeon` registry. */
	public static function sourceAcquirer(offline:Bool = false):ProjectSourceAcquirer {
		var home = Sdk.current();
		return new ProjectSourceAcquirer(SourceCache.root(), null, null, offline,
			home == null ? null : Sdk.registryRoot(home));
	}
	#end

	public static function lockfilePath(manifestPath:String):String
		return Paths.join([Paths.directory(manifestPath), "haxeon.lock"]);
}
