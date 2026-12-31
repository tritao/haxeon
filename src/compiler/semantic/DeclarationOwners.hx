package compiler.semantic;

import compiler.core.Maps;

/**
	Which source module declares each type name. The first module to declare a name owns it. A reverse index lists the
	names each module owns, so releasing one module costs its own declarations and not every declaration in the program.
 **/
class DeclarationOwners {
	var owners:Map<String, String> = [];
	var namesByModule:Map<String, Array<String>> = [];

	/**
	 * The modules whose list in `namesByModule` this table alone holds: any other list is shared with a copy, and is replaced,
	 * not appended to (`copy` then costs the two maps, not a list per module).
	 */
	var ownNames:Map<String, Bool> = [];

	/** The changes of this table and of every copy of it, each numbered as none of them was (`revision`). */
	public final lineage:DeclarationLineage;

	var changed:Int;

	/** The last changes, oldest first, and the revision they start from (`changedSince`). */
	var recent:Array<DeclarationChange> = [];

	var recentFrom:Int;

	static inline final RECENT = 64;

	/** The names released since the last `revision`, with the module that owned them: claimed again by it, nothing changed. */
	var released:Map<String, String> = [];

	public function new(?lineage:DeclarationLineage) {
		this.lineage = lineage ?? new DeclarationLineage();
		changed = this.lineage.next();
		recentFrom = changed;
	}

	public inline function get(name:String):Null<String>
		return owners.get(name);

	public inline function exists(name:String):Bool
		return owners.exists(name);

	/** Each declared name with the module that owns it. */
	public inline function keyValueIterator():KeyValueIterator<String, String>
		return owners.keyValueIterator();

	/** Record `module` as the owner of `name` unless another module already owns it. */
	public function claim(name:String, module:String):Void {
		if (owners.exists(name))
			return;
		owners.set(name, module);
		var held = namesByModule.get(module), names:Array<String>;
		if (held != null && ownNames.exists(module))
			names = held;
		else {
			names = held == null ? [] : held.copy();
			namesByModule.set(module, names);
			ownNames.set(module, true);
		}
		names.push(name);
		if (released.get(name) == module)
			released.remove(name);
		else {
			changed = lineage.next();
			note(name);
		}
	}

	/** Remembers that `name` has another owner since the revision `changed`, the newest. */
	function note(name:String):Void {
		recent.push({revision: changed, name: name});
		if (recent.length > 2 * RECENT) {
			// One revision can change several names: the oldest is forgotten with all of its names.
			var from = RECENT;
			while (from < recent.length && recent[from].revision == recent[from - 1].revision)
				from++;
			recentFrom = recent[from - 1].revision;
			recent = recent.slice(from);
		}
	}

	/**
		The names whose owner may be another than at `revision`, a revision this table or the one it is a copy of had; null when it
		had none such, or too many changes ago.
	 **/
	public function changedSince(revision:Int):Null<Array<String>> {
		var now = this.revision(), from = revision == recentFrom ? 0 : -1;
		for (index in 0...recent.length)
			if (recent[index].revision == revision)
				from = index + 1;
		return revision == now ? [] : from < 0 ? null : [for (index in from...recent.length) recent[index].name];
	}

	/** Forget every name `module` owns, as when it is parsed again or removed. */
	public function release(module:String):Void {
		var names = namesByModule.get(module);
		if (names == null)
			return;
		namesByModule.remove(module);
		for (name in names)
			if (owners.get(name) == module) {
				owners.remove(name);
				released.set(name, module);
			}
	}

	/**
		A number that stays while every name has the owner it had, and that this table and its copies had with no other owners:
		equal revisions of two tables of one lineage mean the same owners. A name released and not claimed again is a change.
	 **/
	public function revision():Int {
		if (!Maps.isEmpty(released)) {
			changed = lineage.next();
			for (name in released.keys())
				note(name);
			released = [];
		}
		return changed;
	}

	public function copy():DeclarationOwners {
		var result = new DeclarationOwners(lineage);
		result.owners = owners.copy();
		result.namesByModule = namesByModule.copy();
		ownNames = [];
		result.released = released.copy();
		result.changed = changed;
		result.recent = recent.copy();
		result.recentFrom = recentFrom;
		return result;
	}
}

/** A name that got or lost an owner, and the revision of the table since then. */
private typedef DeclarationChange = {
	final revision:Int;
	final name:String;
}

/** The numbers a table of declarations and its copies give their changes (`DeclarationOwners.revision`). */
class DeclarationLineage {
	var last = 0;

	public function new() {}

	public function next():Int
		return ++last;
}
