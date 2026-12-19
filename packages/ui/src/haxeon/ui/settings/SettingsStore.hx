package haxeon.ui.settings;

import haxe.io.Path;
import haxeon.ui.properties.PropertyValue;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.reactive.Signal;
import sys.FileSystem;
import sys.io.File;

import haxeon.ui.settings.SettingDefinition;
/**
 * Current setting values over the registry's defaults, saved as JSON.
 *
 * Only values that differ from their default are kept and saved, so changing
 * a default in code reaches everyone who never touched that setting. Saved
 * values whose setting is not defined in this build are kept and written back
 * unchanged, because another build or a module that loads later may define
 * them. A saved value that no longer fits its setting falls back to the
 * default. Every change saves at once unless it happens inside batch().
 *
 * The same file also keeps application state that is not a setting, such as
 * recently opened files: JSON values under a key, never shown in the
 * settings dialog and never validated.
 */
class SettingsStore implements Observable {
	/** The version of the saved file's format. */
	public static inline var FORMAT_VERSION:Int = 1;

	/** The settings it holds values for. */
	public final registry:SettingsRegistry;
	/** Where values are saved; null keeps them in memory only. */
	public final file:Null<String>;
	/** Increases on every change, for views that cache what they show. */
	public var revision(default, null):Int;
	/** Why the last load or save failed, or null when it worked. */
	public var lastError(default, null):Null<String>;

	final overrides:Map<String, PropertyValue>;
	final restartBaseline:Map<String, PropertyValue> = new Map();
	final unknown:Map<String, JsonValue>;
	final state:Map<String, JsonValue>;
	final listeners:Array<SettingsListener>;
	/** One per setting read so far, advanced when it changes: a view that read a setting runs again when it does. */
	@:unobservable final versions:Map<String, Signal<Int>> = new Map();
	var batchDepth:Int;
	var dirty:Bool;

	/** A store over `registry`, loading `file` when given. */
	public function new(registry:SettingsRegistry, ?file:String) {
		if (registry == null)
			throw new Exception("Settings stores require a registry");
		this.registry = registry;
		this.file = file;
		revision = 0;
		lastError = null;
		overrides = new Map();
		unknown = new Map();
		state = new Map();
		listeners = [];
		batchDepth = 0;
		dirty = false;
		if (file != null)
			load();
		for (definition in registry.all()) if (definition.restartRequired) get(definition.path);
	}

	/** The setting's value, or its default. Throws for an undefined path. */
	public function get(path:String):PropertyValue {
		var definition = require(path);
		observe(path);
		adopt(definition);
		var value = overrides.get(path);
		var result = value == null ? definition.defaultValue : value;
		if (definition.restartRequired && !restartBaseline.exists(path)) restartBaseline.set(path, result);
		return result;
	}

	/** Preserve the running baseline when replacing a store after an external reload. */
	public function inheritRestartBaseline(previous:SettingsStore):Void {
		for (path in previous.restartBaseline.keys()) restartBaseline.set(path, previous.restartBaseline.get(path));
	}

	/** Changes from the running application's initial values; never persisted. */
	public function restartChanges():Array<SettingDefinition> {
		var result:Array<SettingDefinition> = [];
		for (definition in registry.all()) {
			if (!definition.restartRequired || definition.internal) continue;
			var current = get(definition.path);
			if (!PropertyValue.same(current, restartBaseline.get(definition.path))) result.push(definition);
		}
		return result;
	}

	/** A Bool setting's value. Throws when the setting is not a Bool. */
	public function getBool(path:String):Bool
		return switch (get(path)) {
			case Bool(value): value;
			default: throw new Exception('Setting "$path" is not a Bool');
		};

	/** An Int setting's value. Throws when the setting is not an Int. */
	public function getInt(path:String):Int
		return switch (get(path)) {
			case Int(value): value;
			default: throw new Exception('Setting "$path" is not an Int');
		};

	/** A Float setting's value. Throws when the setting is not a Float. */
	public function getFloat(path:String):Float
		return switch (get(path)) {
			case Float(value): value;
			default: throw new Exception('Setting "$path" is not a Float');
		};

	/** The text of a Text setting or the option key of an Enum setting. */
	public function getString(path:String):String
		return switch (get(path)) {
			case Text(value) | Enum(value): value;
			default: throw new Exception('Setting "$path" is not Text or Enum');
		};

	/** Stores the value and returns null, or returns why it was refused and leaves the setting alone. */
	public function set(path:String, value:PropertyValue):Null<String> {
		var definition = require(path);
		var error = definition.validate(value);
		if (error != null)
			return error;
		adopt(definition);
		var normalized = definition.normalize(value);
		if (normalized == null)
			return "Value type does not match the setting";
		var previous = get(path);
		if (PropertyValue.same(previous, normalized)
			&& (!definition.preserveExplicitDefault || overrides.exists(path)))
			return null;
		if (!definition.preserveExplicitDefault && PropertyValue.same(definition.defaultValue, normalized))
			overrides.remove(path);
		else
			overrides.set(path, normalized);
		changed(path);
		return null;
	}

	/** Returns the setting to its default. */
	public function reset(path:String):Void {
		var definition = require(path);
		if (definition.restartRequired) get(path);
		adopt(definition);
		if (overrides.remove(path))
			changed(path);
	}

	/** Resets every setting at or below the prefix. */
	public function resetUnder(prefix:String):Void
		batch(() -> {
			for (definition in registry.under(prefix))
				reset(definition.path);
		});

	/** Whether the setting holds its default. */
	public function isDefault(path:String):Bool {
		adopt(require(path));
		observe(path);
		return !overrides.exists(path);
	}

	/**
	 * Calls the listener with the path of every setting that changes at or
	 * below the prefix; an empty prefix hears every change. Returns a function
	 * that removes the listener.
	 */
	public function onChanged(prefix:String, @:escaping listener:String->Void):Void->Void {
		if (listener == null)
			throw new Exception("Settings listeners cannot be null");
		var entry = new SettingsListener(prefix == null ? "" : prefix, listener);
		listeners.push(entry);
		return () -> listeners.remove(entry);
	}

	/** Application state saved under the key, or null. */
	public function getState(key:String):Null<JsonValue>
		return state.get(key);

	/** Saves application state under the key; null (or a JSON `Null`) removes it. Listeners are not told. */
	public function setState(key:String, value:Null<JsonValue>):Void {
		if (key == null || key.isEmpty())
			throw new Exception("State keys cannot be empty");
		if (value == null || value.match(JsonValue.Null))
			state.remove(key);
		else
			state.set(key, value);
		dirty = true;
		if (batchDepth == 0)
			save();
	}

	/** Runs the work and saves once at the end instead of after every change. */
	public function batch(work:Void->Void):Void {
		batchDepth++;
		try {
			work();
		} catch (error:Exception) {
			batchDepth--;
			if (batchDepth == 0 && dirty)
				save();
			throw error;
		}
		batchDepth--;
		if (batchDepth == 0 && dirty)
			save();
	}

	/**
	 * Writes every changed value, plus saved values this build does not
	 * define, through a temporary file so a crash never leaves half a file.
	 * Returns false (and sets lastError) when writing fails; settings are a
	 * convenience, so failing to save must not disturb the caller.
	 */
	public function save():Bool {
		dirty = false;
		var file = this.file;
		if (file == null)
			return true;
		// A path both saved unknown and now set cannot happen: adopting a definition takes its path out of `unknown`.
		var values = [for (path => value in unknown) new JsonField(path, value)];
		for (path => value in overrides) {
			var encoded = encode(value);
			if (encoded != null)
				values.push(new JsonField(path, encoded));
		}
		values.sort(byName);
		var saved = [for (key => value in state) new JsonField(key, value)];
		saved.sort(byName);
		var document = JsonValue.Object(JsonObject.of([
			new JsonField("version", JsonValue.Integer(FORMAT_VERSION)),
			new JsonField("values", JsonValue.Object(JsonObject.of(values))),
			new JsonField("state", JsonValue.Object(JsonObject.of(saved)))
		]));
		var temporary = file + ".tmp";
		try {
			createDirectories(Path.directory(file));
			File.saveContent(temporary, Json.print(document, "\t"));
			FileSystem.rename(temporary, file);
			lastError = null;
			return true;
		} catch (error:Exception) {
			lastError = 'Could not save settings to "$file": $error';
			return false;
		}
	}

	/** Paths of every saved value this build does not define. */
	public function unknownPaths():Array<String>
		return sortedKeys(unknown);

	function load():Void {
		var file = this.file;
		if (file == null || !FileSystem.exists(file))
			return;
		// A damaged or unreadable file only resets these conveniences; the next save replaces it.
		var content:String;
		try content = File.getContent(file) catch (error:Exception) {
			lastError = 'Could not read settings from "$file": $error';
			return;
		}
		var raw = switch Json.parse(content) {
			case Ok(value): value;
			case Err(error):
				lastError = 'Could not read settings from "$file": $error';
				return;
		}
		var valuesField = raw.field("values");
		var values = valuesField == null ? null : valuesField.asObject();
		if (values == null) {
			lastError = 'Could not read settings from "$file": missing "values" object';
			return;
		}
		for (field in values)
			unknown.set(field.name, field.value);
		var savedField = raw.field("state");
		var saved = savedField == null ? null : savedField.asObject();
		if (saved != null)
			for (field in saved)
				state.set(field.name, field.value);
	}

	/** Decodes a saved value once its setting is defined; a value that no longer fits is dropped. */
	function adopt(definition:SettingDefinition):Void {
		var saved = unknown.get(definition.path);
		if (saved == null)
			return;
		var decoded = decode(definition, saved);
		unknown.remove(definition.path);
		var normalized = decoded == null ? null : definition.normalize(decoded);
		if (decoded != null && normalized != null && definition.validate(decoded) == null
			&& (definition.preserveExplicitDefault || !PropertyValue.same(definition.defaultValue, normalized)))
			overrides.set(definition.path, normalized);
	}

	/** Records that the running computation read the setting at `path`. */
	function observe(path:String):Void {
		var version = versions.get(path);
		if (version == null) {
			version = new Signal(0);
			versions.set(path, version);
		}
		_ = version.value;
	}

	function changed(path:String):Void {
		revision++;
		var version = versions.get(path);
		if (version != null)
			version.update(revision);
		dirty = true;
		for (entry in listeners.copy())
			if (SettingsRegistry.covers(entry.prefix, path))
				entry.listener(path);
		if (batchDepth == 0)
			save();
	}

	function require(path:String):SettingDefinition {
		var definition = registry.get(path);
		if (definition == null)
			throw new Exception('Unknown setting "$path"');
		return definition;
	}

	static function decode(definition:SettingDefinition, raw:JsonValue):Null<PropertyValue> {
		return switch raw {
			case JsonValue.Bool(flag): PropertyValue.Bool(flag);
			case JsonValue.Integer(integer) if (integer >= -2147483648 && integer <= 2147483647):
				PropertyValue.Int(integer.toInt());
			case JsonValue.Integer(integer): PropertyValue.Float(integer.toFloat());
			case JsonValue.Number(number): PropertyValue.Float(number);
			case JsonValue.Text(text) if (definition.type == PropertyType.Enum): PropertyValue.Enum(text);
			case JsonValue.Text(text): PropertyValue.Text(text);
			case _: null;
		}
	}

	/** The value as saved, or null for a kind of value a setting never saves. */
	static function encode(value:PropertyValue):Null<JsonValue>
		return switch (value) {
			case Bool(data): JsonValue.Bool(data);
			case Int(data): JsonValue.Integer(data);
			case Float(data): JsonValue.Number(data);
			case Text(data) | Enum(data): JsonValue.Text(data);
			default: null;
		};

	static function byName(first:JsonField, second:JsonField):Int
		return first.name < second.name ? -1 : first.name > second.name ? 1 : 0;

	static function sortedKeys<T>(map:Map<String, T>):Array<String> {
		var keys = [for (key in map.keys()) key];
		keys.sort((first, second) -> Reflect.compare(first, second));
		return keys;
	}

	static function createDirectories(directory:String):Void {
		if (directory == null || directory.isEmpty() || FileSystem.exists(directory))
			return;
		createDirectories(Path.directory(directory));
		FileSystem.createDirectory(directory);
	}
}

private class SettingsListener {
	public final prefix:String;
	public final listener:String->Void;

	public function new(prefix:String, @:escaping listener:String->Void) {
		this.prefix = prefix;
		this.listener = listener;
	}
}
