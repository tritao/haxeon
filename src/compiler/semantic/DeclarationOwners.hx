package compiler.semantic;

import compiler.core.Maps;

/**
	Which source module declares each type name. The first module to declare a name owns it. A reverse index lists the
	names each module owns, so releasing one module costs its own declarations and not every declaration in the program.
**/
@:nullSafety(Strict)
class DeclarationOwners {
	var owners:Map<String, String> = [];
	final namesByModule:Map<String, Array<String>> = [];

	/** The changes of this table and of every copy of it, each numbered as none of them was (`revision`). */
	public final lineage:DeclarationLineage;

	var changed:Int;

	/** The names released since the last `revision`, with the module that owned them: claimed again by it, nothing changed. */
	var released:Map<String, String> = [];

	public function new(?lineage:DeclarationLineage) {
		this.lineage = lineage ?? new DeclarationLineage();
		changed = this.lineage.next();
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
		var names = namesByModule.get(module);
		if (names == null) {
			names = [];
			namesByModule.set(module, names);
		}
		names.push(name);
		if (released.get(name) == module)
			released.remove(name);
		else
			changed = lineage.next();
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
			released = [];
			changed = lineage.next();
		}
		return changed;
	}

	public function copy():DeclarationOwners {
		var result = new DeclarationOwners(lineage);
		result.owners = owners.copy();
		for (module => names in namesByModule)
			result.namesByModule.set(module, names.copy());
		result.released = released.copy();
		result.changed = changed;
		return result;
	}
}

/** The numbers a table of declarations and its copies give their changes (`DeclarationOwners.revision`). */
@:nullSafety(Strict)
class DeclarationLineage {
	var last = 0;

	public function new() {}

	public function next():Int
		return ++last;
}
