package compiler.semantic;

import compiler.core.Source.SourceSpan;

/**
 * A module's variable or function named through the module's name (`Settings.hits` with `import pack.Settings`, where module
 * pack.Settings has no type of that name or its type has no such static): a Haxeon extension that Haxe rejects, which the lint rule
 * `module-namespace` reports. Haxe's forms are an import of the member (`import pack.Settings.hits`) or its full path.
 */
typedef ModuleNamespaceUse = {
	/** The path as written, from the module's name: `Settings.hits`. */
	final written:String;

	/** The member it names: `pack.Settings.hits`. */
	final member:String;

	final span:SourceSpan;
}

/**
 * The names that resolve to declarations at one point in a module: its explicit imports, the program's types, its own
 * declarations, and (in a nested table) a class's or function's type parameters.
 *
 * A module's table used to be a map filled with every type of the program (some 3,000 entries), and each class and
 * generic function copied it again: millions of insertions per compile. Here the program-wide and package-wide maps are
 * attached as read-only layers that are shared, and only the entries a module sets itself are stored in it.
 *
 * Lookup order is the entries set here, then the attached layers in the order they were attached, then the enclosing
 * table. That is the order the maps were filled in before: a layer was added only for names nothing earlier had, so
 * `attach` must be called at the point where the names would have been copied in.
 */
class AliasTable {
	static inline final SMALL_LOCAL_LIMIT = 8;
	static inline final LAYER_ANY = 0;
	static inline final LAYER_DOTTED = 1;
	static inline final LAYER_PLAIN = 2;

	final parent:Null<AliasTable>;
	var layers:Null<Array<Map<String, String>>> = null;
	var layerKinds:Null<Array<Int>> = null;
	var localKey0:Null<String> = null;
	var localVal0:Null<String> = null;
	var localKeys:Null<Array<String>> = null;
	var localValues:Null<Array<String>> = null;
	var localMap:Null<Map<String, String>> = null;
	var removed:Null<Map<String, Bool>> = null;

	/** Where each module-level variable is stored (ModuleFields): `pack.Mod.x` => `pack.Mod$fields.x`; shared, read-only. */
	var moduleFieldStorage:Null<Map<String, String>> = null;
	var typeStatics:Null<Map<String, Bool>> = null;
	var moduleMembers:Null<Map<String, Bool>> = null;
	var patternConstants:Null<Map<String, Bool>> = null;
	var namespaceUses:Null<Array<ModuleNamespaceUse>> = null;

	/** The qualified constants whose bare imports can occur in a pattern. */
	public function usePatternConstants(constants:Map<String, Bool>):Void
		patternConstants = constants;

	public function isPatternConstant(path:String):Bool {
		var constants = patternConstants, table = parent;
		while (constants == null && table != null) {
			constants = table.patternConstants;
			table = table.parent;
		}
		return constants != null && constants.exists(path);
	}

	/** A table with no names that resolves through `parent`, if any, and that `set` and `remove` change without touching it. */
	public function new(?parent:AliasTable) {
		this.parent = parent;
	}

	/** A table that starts from `entries` and leaves that map unchanged; names set later are kept apart from it. */
	public static function of(entries:Map<String, String>):AliasTable {
		var table = new AliasTable();
		table.attach(entries);
		return table;
	}

	/** Adds a shared, read-only map after the layers attached so far. */
	public function attach(layer:Map<String, String>):Void
		attachWithKind(layer, LAYER_ANY);

	/** Adds a shared, read-only map whose keys all contain `.`, skipped when looking up plain names. */
	public function attachDotted(layer:Map<String, String>):Void
		attachWithKind(layer, LAYER_DOTTED);

	/** Adds a shared, read-only map whose keys never contain `.`, skipped when looking up dotted names. */
	public function attachPlain(layer:Map<String, String>):Void
		attachWithKind(layer, LAYER_PLAIN);

	function attachWithKind(layer:Map<String, String>, kind:Int):Void {
		var list = layers;
		var kinds = layerKinds;
		if (list == null || kinds == null) {
			layers = [layer];
			layerKinds = [kind];
		} else {
			list.push(layer);
			kinds.push(kind);
		}
	}

	public function get(name:String):Null<String> {
		var table:Null<AliasTable> = this;
		var hasDot = -1;
		while (table != null) {
			var k0 = table.localKey0;
			if (k0 != null) {
				if (k0 == name)
					return table.localVal0;
			} else {
				var map = table.localMap;
				if (map != null) {
					var value = map.get(name);
					if (value != null)
						return value;
				} else {
					var keys = table.localKeys;
					var values = table.localValues;
					if (keys != null && values != null) {
						for (i in 0...keys.length)
							if (keys[i] == name)
								return values[i];
					}
				}
			}
			var hidden = table.removed;
			if (hidden != null && hidden.exists(name))
				return null;
			var tableLayers = table.layers;
			var kinds = table.layerKinds;
			if (tableLayers != null && kinds != null) {
				for (i in 0...tableLayers.length) {
					var kind = kinds[i];
					if (kind != LAYER_ANY) {
						if (hasDot < 0)
							hasDot = name.contains(".") ? 1 : 0;
						if ((kind == LAYER_DOTTED && hasDot == 0) || (kind == LAYER_PLAIN && hasDot == 1))
							continue;
					}
					var value = tableLayers[i].get(name);
					if (value != null)
						return value;
				}
			}
			table = table.parent;
		}
		return null;
	}

	public function exists(name:String):Bool
		return get(name) != null;

	public function set(name:String, target:String):Void {
		var map = localMap;
		if (map != null) {
			map.set(name, target);
		} else {
			var keys = localKeys;
			if (keys == null) {
				var k0 = localKey0;
				var v0 = localVal0;
				if (k0 == null || k0 == name || v0 == null) {
					localKey0 = name;
					localVal0 = target;
				} else {
					localKeys = [k0, name];
					localValues = [v0, target];
					localKey0 = null;
					localVal0 = null;
				}
			} else {
				var values = localValues;
				if (values == null)
					throw new compiler.core.InternalError("AliasTable localValues missing");
				var found = false;
				for (i in 0...keys.length)
					if (keys[i] == name) {
						values[i] = target;
						found = true;
						break;
					}
				if (!found) {
					if (keys.length < SMALL_LOCAL_LIMIT) {
						keys.push(name);
						values.push(target);
					} else {
						map = [];
						for (i in 0...keys.length)
							map.set(keys[i], values[i]);
						map.set(name, target);
						localMap = map;
						localKeys = null;
						localValues = null;
					}
				}
			}
		}
		if (removed != null)
			removed.remove(name);
	}

	/** Whether this table sets `name` itself (a module's own declaration, an import's marker), not through a layer or parent. */
	public function setsOwn(name:String):Bool {
		var k0 = localKey0;
		if (k0 != null)
			return k0 == name;
		var map = localMap;
		if (map != null)
			return map.exists(name);
		var keys = localKeys;
		if (keys != null)
			for (i in 0...keys.length)
				if (keys[i] == name)
					return true;
		return false;
	}

	/** Hides `name` from this table, however it would otherwise resolve. */
	public function remove(name:String):Void {
		var k0 = localKey0;
		if (k0 != null) {
			if (k0 == name) {
				localKey0 = null;
				localVal0 = null;
			}
		} else {
			var map = localMap;
			if (map != null) {
				map.remove(name);
			} else {
				var keys = localKeys;
				var values = localValues;
				if (keys != null && values != null) {
					for (i in 0...keys.length)
						if (keys[i] == name) {
							var last = keys.length - 1;
							if (i != last) {
								keys[i] = keys[last];
								values[i] = values[last];
							}
							keys.pop();
							values.pop();
							break;
						}
				}
			}
		}
		if (!exists(name))
			return;
		if (removed == null)
			removed = [];
		removed.set(name, true);
	}

	/** Whether `remove` hides `name` in this table or one it is nested in. */
	public function hides(name:String):Bool {
		var table:Null<AliasTable> = this;
		while (table != null) {
			var hidden = table.removed;
			if (hidden != null && hidden.exists(name))
				return true;
			table = table.parent;
		}
		return false;
	}

	/**
	 * Resolves module-level variables, by their names as module members, to the hidden class that stores them. `statics`
	 * names those that share their name with a static of the module's own class (`pack.Store.count`), and `members` every
	 * module-level variable and function by its path as a module member (`pack.Settings.hits`, `pack.Settings.record`).
	 */
	public function useModuleFieldStorage(storage:Map<String, String>, statics:Map<String, Bool>,
			members:Map<String, Bool>):Void {
		moduleFieldStorage = compiler.core.Maps.isEmpty(storage) ? null : storage;
		typeStatics = compiler.core.Maps.isEmpty(statics) ? null : statics;
		moduleMembers = compiler.core.Maps.isEmpty(members) ? null : members;
	}

	/** Whether `path` (`pack.Store.count`) is a static of the module's own class as well as a module-level variable. */
	public function isTypeStatic(path:String):Bool {
		var statics = typeStatics, table = parent;
		while (statics == null && table != null) {
			statics = table.typeStatics;
			table = table.parent;
		}
		return statics != null && statics.exists(path);
	}

	/** Whether `path` (`pack.Settings.hits`) is a module-level variable or function, by its path as a module member. */
	public function isModuleMember(path:String):Bool {
		var members = moduleMembers, table = parent;
		while (members == null && table != null) {
			members = table.moduleMembers;
			table = table.parent;
		}
		return members != null && members.exists(path);
	}

	/** Collects the module-namespace uses that canonicalizing through this table and the tables nested in it finds into `uses`. */
	public function recordNamespaceUses(uses:Array<ModuleNamespaceUse>):Void
		namespaceUses = uses;

	/** Records `use` where `recordNamespaceUses` asked, if anything did. */
	public function noteNamespaceUse(use:ModuleNamespaceUse):Void {
		var uses = namespaceUses, table = parent;
		while (uses == null && table != null) {
			uses = table.namespaceUses;
			table = table.parent;
		}
		if (uses != null)
			uses.push(use);
	}

	/**
	 * `path` with a module-level variable it starts with (`pack.Mod.x`, `pack.Mod.x.push`) named where it is stored
	 * (`pack.Mod$fields.x`, `pack.Mod$fields.x.push`); `path` itself otherwise.
	 */
	public function moduleFieldPath(path:String):String {
		if (!path.contains("."))
			return path;
		var storage = moduleFieldStorage, table = parent;
		while (storage == null && table != null) {
			storage = table.moduleFieldStorage;
			table = table.parent;
		}
		if (storage == null)
			return path;
		var end = path.find(".");
		while (end != null) {
			end = path.find(".", path.indexAfter(end));
			var prefix = end == null ? path : path.slice(path.startIndex(), end), stored = storage.get(prefix);
			if (stored != null)
				return end == null ? stored : stored + path.slice(end);
		}
		return path;
	}

	/** A table for a nested scope: it sees everything this one does and changes only itself. */
	public function child():AliasTable
		return new AliasTable(this);
}
