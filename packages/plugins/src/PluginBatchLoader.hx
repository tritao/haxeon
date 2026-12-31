package haxeon.plugins;

import std.collections.ReadonlyArray;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;

/** Outcome of loading plugins independently from one directory. */
struct PluginBatchLoadResult<T> {
	/** Successfully loaded items in dependency order. */
	public final loaded:Array<T>;

	/** Discovery, compatibility, dependency and loading errors. */
	public final diagnostics:Array<String>;
}

/**
	Shared discovery, target-filtering, API-version checking, pre-compile topological ordering,
	and rollback-safe batch loading for `.hx` source plugins.
 **/
class PluginBatchLoader {
	/** Returns the environment override or the application's per-user plugin directory, if available. */
	public static function userPluginsDirectory(appName:String, ?envVar:String,
			subdir:String = "extensions"):Null<String> {
		if (envVar != null && !envVar.isEmpty()) {
			var path = Environment.variable(envVar)?.trim();
			if (path != null && !path.isEmpty())
				return path;
		}
		var configDir = Environment.configurationDirectory();
		return configDir?.join('$appName/$subdir')?.toString();
	}

	/** Loads compatible plugins from an optional directory, retaining successes and skipping dependents of failures. */
	public static function loadDirectoryFaultIsolated<T>(directory:Null<String>, supportedApiVersion:Int,
			isLoaded:(String) -> Bool, loadOne:(PluginManifest) -> Result<T, String>,
			?target:String):PluginBatchLoadResult<T> {
		var loaded:Array<T> = [];
		var diagnostics:Array<String> = [];
		var result = PluginBatchLoadResult(loaded, diagnostics);
		if (directory == null || directory.trim().isEmpty())
			return result;
		switch Files.metadata(Path.of(directory)) {
			case Ok(meta) if (meta.isDirectory()):
			default: return result;
		}
		var manifests = switch PluginManifest.discoverPathForTarget(directory, target, supportedApiVersion) {
			case Ok(list): list;
			case Err(err):
				diagnostics.push('Plugin directory "$directory": $err');
				return result;
		};
		var eligible:Array<PluginManifest> = [];
		for (manifest in manifests) {
			if (isLoaded(manifest.id))
				continue;
			switch PluginOrder.checkApiVersion(manifest, supportedApiVersion) {
				case Ok(): eligible.push(manifest);
				case Err(err): diagnostics.push(err);
			}
		}

		var order = PluginOrder.resolveManifestsPartial(eligible, isLoaded);
		for (message in order.diagnostics)
			diagnostics.push(message);
		var failedIds:Array<String> = [];
		for (manifest in order.ordered) {
			var dep = manifest.dependsOn.find(id -> failedIds.contains(id));
			if (dep != null) {
				failedIds.push(manifest.id);
				diagnostics.push('Skipped "${manifest.id}": dependency "$dep" failed to load');
				continue;
			}
			switch loadOne(manifest) {
				case Ok(item): loaded.push(item);
				case Err(err):
					failedIds.push(manifest.id);
					diagnostics.push(err);
			}
		}
		return result;
	}

	/**
		Discovers manifests at `path` (filtering to `target` when non-null), checks `supportedApiVersion`,
		topologically orders `dependsOn` BEFORE compiling, and loads each item via `loadOne`.
		If any item fails to load, all earlier loaded items are cleaned up via `disposeOne`.
	 **/
	public static function loadPath<T>(path:String, supportedApiVersion:Int, isLoaded:(String) -> Bool,
			loadOne:(PluginManifest) -> Result<T, String>, disposeOne:(T) -> Void,
			?target:String):Result<Array<T>, String> {
		return loadPaths([path], supportedApiVersion, isLoaded, loadOne, disposeOne, target);
	}

	/**
		Discovers manifests across all `paths` (filtering to `target` when non-null), validates `supportedApiVersion`
		and global topological `dependsOn` across roots BEFORE compiling, and loads them with atomic rollback.
	 **/
	public static function loadPaths<T>(paths:ReadonlyArray<String>, supportedApiVersion:Int, isLoaded:(String) -> Bool,
			loadOne:(PluginManifest) -> Result<T, String>, disposeOne:(T) -> Void,
			?target:String):Result<Array<T>, String> {
		var manifests = PluginManifest.discoverPathsForTarget(paths, target, supportedApiVersion)?;
		for (manifest in manifests) {
			if (PluginOrder.checkApiVersion(manifest, supportedApiVersion) is Err(err))
				return Err(err);
		}
		var ordered = switch PluginOrder.resolveManifests(manifests, isLoaded) {
			case Ok(list): list;
			case Err(err): return Err(err.describe());
		};
		return loadManifests(ordered, supportedApiVersion, loadOne, disposeOne);
	}

	/**
		Loads an already-ordered batch of `manifests` after checking `supportedApiVersion`, calling
		`disposeOne` on all previously loaded items if any subsequent manifest fails.
	 **/
	public static function loadManifests<T>(manifests:ReadonlyArray<PluginManifest>, supportedApiVersion:Int,
			loadOne:(PluginManifest) -> Result<T, String>, disposeOne:(T) -> Void):Result<Array<T>, String> {
		var loaded:Array<T> = [];
		for (manifest in manifests) {
			if (PluginOrder.checkApiVersion(manifest, supportedApiVersion) is Err(err)) {
				for (existing in loaded)
					disposeOne(existing);
				return Err(err);
			}
			switch loadOne(manifest) {
				case Ok(item):
					loaded.push(item);
				case Err(message):
					for (existing in loaded)
						disposeOne(existing);
					return Err(message);
			}
		}
		return Ok(loaded);
	}
}
