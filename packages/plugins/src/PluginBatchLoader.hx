package haxeon.plugins;

import std.collections.ReadonlyArray;

/**
	Shared discovery, target-filtering, API-version checking, pre-compile topological ordering,
	and rollback-safe batch loading for `.hx` source plugins.
 **/
class PluginBatchLoader {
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
