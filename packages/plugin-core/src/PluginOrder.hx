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

/** Dependency order for the usable subset of a batch. */
struct PluginOrderPartialResult<T> {
	/** Entries whose prerequisites are available, dependencies first. */
	public final ordered:Array<T>;

	/** Reasons entries were excluded, including dependency cycles and blocked dependents. */
	public final diagnostics:Array<String>;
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

	/** Orders independent plugins as in `resolve`, collecting errors without aborting unrelated entries. */
	public static function resolvePartial<T>(items:ReadonlyArray<T>, idOf:(T) -> String,
			dependsOnOf:(T) -> ReadonlyArray<String>, isLoaded:(String) -> Bool):PluginOrderPartialResult<T> {
		var diagnostics:Array<String> = [];
		var pending = Map<String, Int>();
		for (i in 0...items.length) {
			var id = idOf(items[i]);
			if (id.isEmpty())
				diagnostics.push(PluginOrderError.MissingId.describe());
			else if (!isLoaded(id) && !pending.exists(id))
				pending.set(id, i);
		}

		var ordered:Array<T> = [];
		var resolved = Map<String, Bool>();
		var stack:Array<String> = [];
		function place(id:String, index:Int):Bool {
			var known = resolved.get(id);
			if (known != null)
				return known;
			var start = stack.indexOf(id);
			if (start >= 0) {
				var cycle = stack.slice(start);
				for (member in cycle)
					resolved.set(member, false);
				cycle.push(id);
				diagnostics.push(PluginOrderError.DependencyCycle(cycle).describe());
				return false;
			}
			stack.push(id);
			defer _ = stack.pop();
			var item = items[index];
			for (dep in dependsOnOf(item)) {
				if (isLoaded(dep))
					continue;
				var needed = pending.get(dep);
				if (needed != null && place(dep, needed))
					continue;
				if (!resolved.exists(id)) {
					diagnostics.push(needed == null ? PluginOrderError.MissingDependency(id, dep).describe()
						: 'Skipped "$id": dependency "$dep" is unavailable');
					resolved.set(id, false);
				}
				return false;
			}
			resolved.set(id, true);
			ordered.push(item);
			return true;
		}

		for (id => index in pending) {
			var before = ordered.length;
			if (!place(id, index)) {
				// A rejected root must not move its valid prerequisites ahead of independent siblings.
				for (i in before...ordered.length)
					resolved.remove(idOf(ordered[i]));
				ordered.truncate(before);
			}
		}
		return PluginOrderPartialResult(ordered, diagnostics);
	}

	/** Orders usable manifests and reports missing, cyclic and blocked dependencies. */
	public static function resolveManifestsPartial(manifests:ReadonlyArray<PluginManifest>,
			isLoaded:(String) -> Bool):PluginOrderPartialResult<PluginManifest> {
		return resolvePartial(manifests, m -> m.id, m -> m.dependsOn, isLoaded);
	}

	/** Validates that `manifest.apiVersion` matches `supportedApiVersion`. */
	public static function checkApiVersion(manifest:PluginManifest, supportedApiVersion:Int):Result<Void, String> {
		if (manifest.apiVersion != supportedApiVersion)
			return Err('Plugin "${manifest.id}" targets API version ${manifest.apiVersion}, expected $supportedApiVersion');
		return Ok();
	}
}
