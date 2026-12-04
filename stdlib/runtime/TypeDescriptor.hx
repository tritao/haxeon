package runtime;

/**
 * A class, interface or enum as a runtime value, one per declaration: what `Class<T>` and `Enum<T>` hold
 * (docs/design/TYPE_VALUES.md). Every specialization of a generic declaration has the declaration's one descriptor, so two
 * class values are equal when they are the same declaration.
 */
class TypeDescriptor {
	/** The declaration's Haxe path, as `Type.getClassName` gives it: `Child`, `haxe.ds.StringMap`. */
	public final name:String;

	/** The descriptor of the declaration named `name`; the compiler makes one per declaration, never a program. */
	public function new(name:String) {
		this.name = name;
	}

	/** The declaration's name, as a class value prints. */
	public function toString():String
		return name;
}
