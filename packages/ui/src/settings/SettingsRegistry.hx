package haxeon.ui.settings;

import haxeon.ui.properties.PropertyValue;
import haxeon.ui.settings.SettingDefinition;

/**
 * Every setting the application knows about, in definition order.
 *
 * Each module defines the settings it reads, next to the code that reads them.
 * Defining the same path again with the same type and default returns the
 * first definition, so modules can share a setting; any other redefinition is
 * a programming error.
 */
class SettingsRegistry {
	final byPath:Map<String, SettingDefinition>;
	final prefixes:Map<String, String>;
	final ordered:Array<SettingDefinition>;

	/** An empty registry. */
	public function new() {
		byPath = new Map();
		prefixes = new Map();
		ordered = [];
	}

	/**
	 * Defines the setting at `path` and returns its definition, or the existing one when the same path was defined
	 * with the same type and default. Throws for any other redefinition, or a path that is a prefix of another.
	 */
	public function define(path:String, type:PropertyType, defaultValue:PropertyValue,
			?settings:SettingOptions):SettingDefinition
		return add(new SettingDefinition(path, type, defaultValue, settings));

	internal function add(definition:SettingDefinition):SettingDefinition {
		if (definition == null)
			throw new Exception("Setting definition cannot be null");
		var existing = byPath.get(definition.path);
		if (existing != null) {
			if (existing.type != definition.type
				|| !PropertyValue.same(existing.defaultValue, definition.defaultValue))
				throw new Exception('Setting "${definition.path}" is already defined with a different type or default');
			return existing;
		}
		var child = prefixes.get(definition.path);
		if (child != null)
			throw new Exception('Setting "${definition.path}" cannot share a path prefix with "$child"');
		var parts = definition.path.split("/");
		if (parts.length > 1) {
			var prefix = parts[0];
			for (i in 1...parts.length) {
				if (byPath.exists(prefix))
					throw new Exception('Setting "${definition.path}" cannot share a path prefix with "$prefix"');
				if (!prefixes.exists(prefix)) prefixes.set(prefix, definition.path);
				prefix += "/" + parts[i];
			}
		}
		byPath.set(definition.path, definition);
		ordered.push(definition);
		return definition;
	}

	/** The definition at `path`, or null. */
	public function get(path:String):Null<SettingDefinition>
		return byPath.get(path);

	/** Whether a setting is defined at `path`. */
	public function exists(path:String):Bool
		return byPath.exists(path);

	/** All definitions in definition order. */
	public function all():Array<SettingDefinition>
		return ordered.copy();

	/** Definitions at or below the prefix, in definition order. An empty prefix matches everything. */
	public function under(prefix:String):Array<SettingDefinition> {
		var result:Array<SettingDefinition> = [];
		for (definition in ordered)
			if (SettingsRegistry.covers(prefix, definition.path))
				result.push(definition);
		return result;
	}

	/** Whether a path is the prefix itself or lies below it, segment-wise. */
	public static function covers(prefix:String, path:String):Bool
		return prefix == null || prefix.isEmpty() || path == prefix || path.startsWith(prefix + "/");
}
