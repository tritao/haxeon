package runtime;

/**
 * A class, interface or enum as a runtime value, one per declaration: what `Class<T>` and `Enum<T>` hold
 * (docs/design/TYPE_VALUES.md). Every specialization of a generic declaration has the declaration's one descriptor, so two
 * class values are equal when they are the same declaration. The compiler makes every descriptor at boot, from the
 * declaration: its lists are the declared ones, whatever the build keeps, each held as one string until a program asks.
 */
class TypeDescriptor {
	/** The declaration's Haxe path, as `Type.getClassName` gives it: `Child`, `haxe.ds.StringMap`. */
	public final name:String;

	/** The descriptor of the class's base class; null for an enum, an interface or a class without one. */
	public final base:Null<TypeDescriptor>;

	/** A hash of the declaration's name, the same in every build: what a test against a held type searches on. */
	public final hash:Int;

	final ownInstanceFieldList:String;
	final classFieldList:String;
	final caseList:String;

	function new(name:String) {
		this.name = name;
		base = null;
		hash = 0;
		ownInstanceFieldList = "";
		classFieldList = "";
		caseList = "";
	}

	/** A class's instance fields: its own methods, then its own variables, then its base's, each in declaration order. */
	public function instanceFields():Array<String> {
		var fields = namesOf(ownInstanceFieldList), current = base;
		while (current != null) {
			for (field in namesOf(current.ownInstanceFieldList))
				fields.push(field);
			current = current.base;
		}
		return fields;
	}

	/** A class's own statics, in declaration order. */
	public function classFields():Array<String>
		return namesOf(classFieldList);

	/** An enum's cases, in declaration order. */
	public function cases():Array<String>
		return namesOf(caseList);

	/** The declaration's name, as a class value prints. */
	public function toString():String
		return name;

	static function namesOf(list:String):Array<String>
		return list == "" ? [] : list.split(",");
}
