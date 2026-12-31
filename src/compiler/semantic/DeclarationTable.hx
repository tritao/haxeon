package compiler.semantic;

import compiler.core.InternalError;
import compiler.core.OverlayMap;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.semantic.DeclarationFacts.FactAspect;

/**
 * Declarations of one kind by canonical name, whose lookups are reads of the unit being typed (`DeclarationReads`): `get`
 * reads the declaration (aspect `aspect`), `exists` reads whether it is there (aspect `presence`: a class's shape, what a
 * reference to it means, or a function's signature), and walking the table
 * reads every declaration of the kind (aspect `Kind`); `readAll` walks them with their names. `entry` and `has` read nothing, for the code that records a narrower
 * read itself (name resolution reads a shape) or that runs outside every unit.
 */
class DeclarationTable<T> {
	final entries:Map<String, T>;

	/**
	 * What `entries` is read through: a snapshot's changes over it (`SemanticProgram.signatures`); null for a table that is
	 * `entries` alone. A table with one is not written.
	 */
	public var overlay:Null<OverlayMap<T>> = null;

	final entriesById:Null<SymbolMap<T>>;
	final aspect:FactAspect;
	final presence:FactAspect;
	final kind:String;

	/** Where reads are recorded; null where nothing records (a program no session types). */
	public var reads:Null<DeclarationReads> = null;

	/**
	 * Optional lazy materializer invoked on a lookup miss (`get`, `exists`, `header`, `entry`, `has`) before re-checking
	 * `entries` (ADR 0025, F5.3b). Null in eager/warm builds: hits incur zero overhead and misses a single null check.
	 */
	public var onMiss:Null<(String) -> Void> = null;

	/** Optional lazy materializer invoked before whole-table map access (`readAll`, `withoutReads`, `copy`). */
	public var onReadAll:Null<() -> Void> = null;

	public function new(aspect:FactAspect, presence:FactAspect, kind:String, ?over:Map<String, T>,
			indexBySymbol:Bool = false, ?overById:SymbolMap<T>) {
		entries = over == null ? [] : over;
		if (overById != null) {
			entriesById = overById;
		} else if (indexBySymbol) {
			var byId = new SymbolMap<T>();
			if (over != null)
				for (name => value in over)
					byId.set(SymbolTable.intern(name), value);
			entriesById = byId;
		} else {
			entriesById = null;
		}
		this.aspect = aspect;
		this.presence = presence;
		this.kind = kind;
	}

	inline function lookup(name:String):Null<T> {
		var changed = overlay;
		return changed == null ? entries.get(name) : changed.get(name);
	}

	inline function contains(name:String):Bool {
		var changed = overlay;
		return changed == null ? entries.exists(name) : changed.exists(name);
	}

	inline function all():Map<String, T> {
		var changed = overlay;
		return changed == null ? entries : changed.flattened();
	}

	/** Fast `SymbolId`-keyed lookup matching `get(id.name())` without hashing or comparing `String`s. */
	public function getById(id:SymbolId):T {
		var recorder = reads;
		if (recorder != null && recorder.recording && !recorder.unitsOnly)
			recorder.readBySymbol(aspect, id);
		var byId = entriesById;
		if (byId == null)
			return entry(id.name());
		var found:Null<T> = byId.get(id);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(id.name());
				found = byId.get(id);
			}
		}
		return cast found;
	}

	/** Fast `SymbolId`-keyed presence check matching `exists(id.name())`. */
	public function existsById(id:SymbolId):Bool {
		var recorder = reads;
		if (recorder != null && recorder.recording && !recorder.unitsOnly)
			recorder.readBySymbol(presence, id);
		var byId = entriesById;
		if (byId == null)
			return has(id.name());
		if (byId.exists(id))
			return true;
		var miss = onMiss;
		if (miss != null) {
			miss(id.name());
			return byId.exists(id);
		}
		return false;
	}

	/** Fast `SymbolId`-keyed header lookup matching `header(id.name())`. */
	public function headerById(id:SymbolId):T {
		var recorder = reads;
		if (recorder != null && recorder.recording && !recorder.unitsOnly)
			recorder.readBySymbol(presence, id);
		var byId = entriesById;
		if (byId == null)
			return entry(id.name());
		var found:Null<T> = byId.get(id);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(id.name());
				found = byId.get(id);
			}
		}
		return cast found;
	}

	/** Fast `SymbolId`-keyed lookup reading nothing, matching `entry(id.name())`. */
	public function entryById(id:SymbolId):T {
		var byId = entriesById;
		if (byId == null)
			return entry(id.name());
		var found:Null<T> = byId.get(id);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(id.name());
				found = byId.get(id);
			}
		}
		return cast found;
	}

	/** Fast `SymbolId`-keyed presence check reading nothing, matching `has(id.name())`. */
	public function hasById(id:SymbolId):Bool {
		var byId = entriesById;
		if (byId == null)
			return has(id.name());
		if (byId.exists(id))
			return true;
		var miss = onMiss;
		if (miss != null) {
			miss(id.name());
			return byId.exists(id);
		}
		return false;
	}

	/** The declaration named `name`, or null: typed as a map's lookup is, which the code that reads it checks. */
	public function get(name:String):T {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(aspect, name);
		var found:Null<T> = lookup(name);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(name);
				found = lookup(name);
			}
		}
		return cast found;
	}

	public function exists(name:String):Bool {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(presence, name);
		if (contains(name))
			return true;
		var miss = onMiss;
		if (miss != null) {
			miss(name);
			return contains(name);
		}
		return false;
	}

	/**
	 * The declaration named `name`, for code that reads only what `exists` reads of it (a class's kind and metadata, not its
	 * members): a read of that.
	 */
	public function header(name:String):T {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(presence, name);
		var found:Null<T> = lookup(name);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(name);
				found = lookup(name);
			}
		}
		return cast found;
	}

	/** As `header` for a declaration whose presence is already known. */
	public function requiredHeader(name:String):T {
		var found = header(name);
		if (found == null)
			throw new compiler.core.InternalError('Missing declaration "$name"');
		return found;
	}

	/** The declaration named `name`, which must exist: a read, as `get`. */
	public function required(name:String):T {
		var found = get(name);
		if (found == null)
			throw new compiler.core.InternalError('Missing declaration "$name"');
		return found;
	}

	/** The declaration named `name`, reading nothing. */
	public function entry(name:String):T {
		var found:Null<T> = lookup(name);
		if (found == null) {
			var miss = onMiss;
			if (miss != null) {
				miss(name);
				found = lookup(name);
			}
		}
		return cast found;
	}

	/** Whether a declaration is named `name`, reading nothing. */
	public function has(name:String):Bool {
		if (contains(name))
			return true;
		var miss = onMiss;
		if (miss != null) {
			miss(name);
			return contains(name);
		}
		return false;
	}

	/** The declarations as a map, whose lookups read nothing: for an analysis whose answers are facts of their own (purity, never
	 * returns), and for the program's set-up.
	 */
	public function withoutReads():Map<String, T> {
		var materializeAll = onReadAll;
		if (materializeAll != null)
			materializeAll();
		return all();
	}

	/** The declarations already materialized in this table, without triggering `onReadAll` or recording reads. */
	public inline function loadedEntries():Map<String, T>
		return all();

	/**
	 * `loadedEntries` without the changes of an `overlay`, for a reader that looks declarations up through this table and takes
	 * the map only to have one: making the changes' copy would cost the whole program.
	 */
	public inline function baseEntries():Map<String, T>
		return entries;

	public inline function set(name:String, value:T):Void {
		if (overlay != null)
			throw new InternalError('Declaration "$name" set in a shared table');
		entries.set(name, value);
		var byId = entriesById;
		if (byId != null)
			byId.set(SymbolTable.intern(name), value);
	}

	public inline function remove(name:String):Bool {
		if (overlay != null)
			throw new InternalError('Declaration "$name" removed from a shared table');
		var byId = entriesById;
		if (byId != null) {
			var sym = SymbolTable.known(name);
			if (!sym.isNone())
				byId.remove(sym);
		}
		return entries.remove(name);
	}

	/** The declarations as a map, read as a whole: what code that searches them all reads. */
	public function readAll():Map<String, T> {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(FactAspect.Kind, kind);
		var materializeAll = onReadAll;
		if (materializeAll != null)
			materializeAll();
		return all();
	}

	/** A view over the same immutable `entries` map with its own read recorder, for parallel workers. */
	public function withReads(reads:Null<DeclarationReads>):DeclarationTable<T> {
		var made = new DeclarationTable<T>(aspect, presence, kind, entries, false, entriesById);
		made.overlay = overlay;
		made.reads = reads;
		made.onMiss = onMiss;
		made.onReadAll = onReadAll;
		return made;
	}

	/** A table with the same declarations, which can be changed without changing this one. */
	public function copy():DeclarationTable<T> {
		var materializeAll = onReadAll;
		if (materializeAll != null)
			materializeAll();
		var byIdCopy = entriesById == null ? null : entriesById.copy();
		var made = new DeclarationTable<T>(aspect, presence, kind, all().copy(), false, byIdCopy);
		made.reads = reads;
		made.onMiss = onMiss;
		made.onReadAll = onReadAll;
		return made;
	}
}
