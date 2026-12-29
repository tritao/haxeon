package haxeon.plugins;

import std.collections.ReadonlyArray;

/** Why a set of plugins or manifests cannot be ordered or activated together. */
enum PluginOrderError {
	/** An entry had an empty identifier. */
	MissingId;

	/** `pluginId` requires `dependencyId`, which is neither already active nor present in the batch. */
	MissingDependency(pluginId:String, dependencyId:String);

	/** Plugins form a dependency cycle (`path` starts and ends with the repeated ID). */
	DependencyCycle(path:ReadonlyArray<String>);

	/** Human-readable diagnostic for this ordering error. */
	public function describe():String {
		return switch this {
			case MissingId:
				"A plugin needs a non-empty id";
			case MissingDependency(pluginId, dependencyId):
				'Plugin "$pluginId" depends on "$dependencyId", which is neither already loaded nor included in the batch';
			case DependencyCycle(path):
				'Plugins depend on each other: ${path.join(" -> ")}';
		};
	}
}

/** Shared dependency resolution and API-version validation for plugins and manifests. */
class PluginOrder {
	/**
		Topologically orders `items` so each comes after its `dependsOn` prerequisites while preserving input order for
		independent entries. Skips entries whose ID is already loaded or duplicated earlier in `items`.
	 **/
	public static function resolve<T>(items:ReadonlyArray<T>, idOf:(T) -> String,
			dependsOnOf:(T) -> ReadonlyArray<String>, isLoaded:(String) -> Bool):Result<Array<T>, PluginOrderError> {
		var pending = Map<String, {item:T, id:String, dependsOn:ReadonlyArray<String>}>();
		var orderKeys:Array<String> = [];
		for (item in items) {
			var id = idOf(item);
			if (id.isEmpty())
				return Err(MissingId);
			if (!isLoaded(id) && !pending.exists(id)) {
				pending.set(id, {item: item, id: id, dependsOn: dependsOnOf(item)});
				orderKeys.push(id);
			}
		}

		var ordered:Array<T> = [];
		var placed = Map<String, Bool>();
		var stack:Array<String> = [];
		function place(entry:{item:T, id:String, dependsOn:ReadonlyArray<String>}):Result<Void, PluginOrderError> {
			if (placed.exists(entry.id))
				return Ok();
			var cycleStart = stack.indexOf(entry.id);
			if (cycleStart >= 0)
				return Err(DependencyCycle(stack.slice(cycleStart).concat([entry.id])));
			stack.push(entry.id);
			for (dep in entry.dependsOn) {
				if (isLoaded(dep))
					continue;
				var needed = pending.get(dep);
				if (needed == null)
					return Err(MissingDependency(entry.id, dep));
				_ = try place(needed);
			}
			_ = stack.pop();
			placed.set(entry.id, true);
			ordered.push(entry.item);
			return Ok();
		}

		for (key in orderKeys) {
			var entry = pending.get(key);
			if (entry != null)
				_ = try place(entry);
		}
		return Ok(ordered);
	}

	/** Orders `manifests` in dependency order before compiling any source files. */
	public static function resolveManifests(manifests:ReadonlyArray<PluginManifest>,
			isLoaded:(String) -> Bool):Result<Array<PluginManifest>, PluginOrderError> {
		return resolve(manifests, m -> m.id, m -> m.dependsOn, isLoaded);
	}

	/** Validates that `manifest.apiVersion` matches `supportedApiVersion`. */
	public static function checkApiVersion(manifest:PluginManifest, supportedApiVersion:Int):Result<Void, String> {
		if (manifest.apiVersion != supportedApiVersion)
			return Err('Plugin "${manifest.id}" targets API version ${manifest.apiVersion}, expected $supportedApiVersion');
		return Ok();
	}
}
