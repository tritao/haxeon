package haxeon.ui.settings;

import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyValue;

/**
 * How the settings dialog organizes a registry.
 *
 * A setting's first two path segments name its category in the tree
 * ("interface/editor"); a two-segment path files under its first segment.
 * Segments between the category and the name group rows into sections
 * ("fonts" in "interface/editor/fonts/main_font_size"). Settings without a
 * section come first, under the category's own label.
 */
class SettingsCatalog {
	/** The store whose settings it organizes. */
	public final store:SettingsStore;

	/** The only settings to show, or null for all. */
	public var onlyPaths:Null<Array<String>>;
	final descriptors:Map<String, PropertyDescriptor>;

	/** A catalog of `store`'s settings. */
	public function new(store:SettingsStore) {
		if (store == null)
			throw new Exception("Settings catalogs require a store");
		this.store = store;
		descriptors = new Map();
	}

	/** The category `definition` is filed under: its first two path segments, or the first when there are only two. */
	public static function categoryOf(definition:SettingDefinition):String {
		var segments = definition.segments;
		return segments.length <= 2 ? segments[0] : segments[0] + "/" + segments[1];
	}

	/** The section path between category and name, or "" for none. */
	public static function sectionOf(definition:SettingDefinition):String {
		var segments = definition.segments;
		return segments.length <= 3 ? "" : segments.slice(2, segments.length - 1).join("/");
	}

	/** "interface/editor" becomes "Editor"; "text_editor" becomes "Text Editor". */
	public static function labelOf(path:String):String {
		var segments = path.split("/");
		return SettingDefinition.labelFor(segments[segments.length - 1]);
	}

	/**
	 * Whether the dialog lists the setting. Internal settings never show;
	 * advanced ones only when asked for, or when the filter names them. The
	 * filter matches the label or path, ignoring case.
	 */
	public function setDescriptor(path:String, descriptor:PropertyDescriptor):Void {
		descriptors.set(path, descriptor);
	}

	/**
	 * Whether `definition` shows for the search `filter`: every word must appear in its label, path or tooltip.
	 * Internal settings never show, and advanced ones only with `showAdvanced` or a filter.
	 */
	public static function visible(definition:SettingDefinition, filter:String, showAdvanced:Bool):Bool {
		if (definition.internal)
			return false;
		var text = filter == null ? "" : filter.trim().toLowerCase();
		if (text.isEmpty())
			return showAdvanced || !definition.advanced;
		return matchesWords(definition, text.split(" "));
	}

	static function matchesWords(definition:SettingDefinition, words:Array<String>):Bool {
		var haystack =
			(definition.label + " " + definition.path + " " + definition.path.split("/").join(" ").split("_").join(" ")
			+ " " + (definition.tooltip == null ? "" : definition.tooltip)).toLowerCase();
		for (word in words)
			if (!haystack.contains(word)) return false;
		return true;
	}

	function allowedByPaths(path:String, pathSet:Null<Map<String, Bool>>):Bool
		return pathSet == null || pathSet.exists(path);

	function buildPathSet():Null<Map<String, Bool>> {
		var paths = onlyPaths;
		if (paths == null) return null;
		var set:Map<String, Bool> = new Map();
		for (p in paths) set.set(p, true);
		return set;
	}

	/** Categories that hold a visible setting, in definition order. */
	public function categories(filter:String, showAdvanced:Bool, modifiedOnly:Bool = false):Array<String> {
		var result:Array<String> = [];
		var seen:Map<String, Bool> = new Map();
		var text = filter == null ? "" : filter.trim().toLowerCase();
		var words = text.isEmpty() ? null : text.split(" ");
		var pathSet = buildPathSet();
		for (definition in store.registry.all()) {
			if (definition.internal || !allowedByPaths(definition.path, pathSet)) continue;
			if (words == null) {
				if (!showAdvanced && definition.advanced) continue;
			} else if (!matchesWords(definition, words)) continue;
			if (modifiedOnly && store.isDefault(definition.path)) continue;
			var category = categoryOf(definition);
			if (!seen.exists(category)) {
				seen.set(category, true);
				result.push(category);
			}
		}
		return result;
	}

	/** Counts share the result rows' filter, Advanced, and override rules. */
	public function categoryCounts(filter:String, showAdvanced:Bool, modifiedOnly:Bool = false):Map<String, Int> {
		var counts:Map<String, Int> = new Map();
		var text = filter == null ? "" : filter.trim().toLowerCase();
		var words = text.isEmpty() ? null : text.split(" ");
		var pathSet = buildPathSet();
		for (definition in store.registry.all()) {
			if (definition.internal || !allowedByPaths(definition.path, pathSet)) continue;
			if (words == null) {
				if (!showAdvanced && definition.advanced) continue;
			} else if (!matchesWords(definition, words)) continue;
			if (modifiedOnly && store.isDefault(definition.path)) continue;
			var category = categoryOf(definition), previous = counts.get(category);
			counts.set(category, previous == null ? 1 : previous + 1);
		}
		return counts;
	}

	/** The category's visible settings as inspector sections: unsectioned first, then in definition order. */
	public function sections(category:String, filter:String, showAdvanced:Bool,
			modifiedOnly:Bool = false):Array<PropertyInspectorSection> {
		var order:Array<String> = [];
		var groups:Array<Array<PropertyDescriptor>> = [];
		var grouped:Map<String, Array<PropertyDescriptor>> = new Map();
		for (definition in store.registry.all()) {
			if ((onlyPaths != null && onlyPaths.indexOf(definition.path) < 0) || categoryOf(definition) != category
				|| !visible(definition, filter, showAdvanced) || (modifiedOnly && store.isDefault(definition.path)))
				continue;
			var section = sectionOf(definition);
			var rows = grouped.get(section);
			if (rows == null) {
				rows = [];
				grouped.set(section, rows);
				if (section.isEmpty()) {
					order.unshift(section);
					groups.unshift(rows);
				} else {
					order.push(section);
					groups.push(rows);
				}
			}
			rows.push(descriptor(definition));
		}
		var result:Array<PropertyInspectorSection> = [];
		for (index in 0...order.length) {
			var section = order[index];
			var label = section.isEmpty()
				? labelOf(category) : [for (part in section.split("/")) SettingDefinition.labelFor(part)].join(" › ");
			result.push(new PropertyInspectorSection(section.isEmpty() ? category : category + "/" + section, label,
				groups[index]));
		}
		return result;
	}

	/**
	 * The inspector row for a setting, reused across calls so editors keep their
	 * state. Edits go straight to the store, outside undo history.
	 */
	public function descriptor(definition:SettingDefinition):PropertyDescriptor {
		var existing = descriptors.get(definition.path);
		if (existing != null)
			return existing;
		var options = new PropertyDescriptorOptions {
			category = categoryOf(definition),
			recordHistory = false,
			description = definition.tooltip,
			restartRequired = definition.restartRequired,
			modified = () -> !store.isDefault(definition.path),
			reset = () -> store.reset(definition.path),
			minimum = definition.minimum,
			maximum = definition.maximum,
			step = definition.step,
			unit = definition.unit,
			defaultValue = definition.defaultValue,
			options = definition.options,
			validator = (_, value) -> definition.validate(value)
		};
		var target = store;
		var path = definition.path;
		var created = new PropertyDescriptor(path, definition.label,
			definition.type, () -> target.get(path), (_, value:PropertyValue) -> {
				var error = target.set(path, value);
				if (error != null)
					throw new Exception(error);
			}, options);
		descriptors.set(path, created);
		return created;
	}
}
