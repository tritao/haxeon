package compiler.semantic;

/** Source names and built-in companions referenced by a module's syntax. */
class ScannedDependencies {
	public final required:Map<String, Bool> = [];
	public final optional:Map<String, Bool> = [];
	public final companionOwners:Map<String, Bool> = [];

	/** What a body names, member by member, when the scan is asked for it (`DemandedBodies`); null for a module's loading. */
	public final references:Null<BodyReferences>;

	public function new(withReferences = false)
		references = withReferences ? new BodyReferences() : null;

	/** Empties this for another scan. */
	public function clear():Void {
		required.clear();
		optional.clear();
		companionOwners.clear();
		var held = references;
		if (held != null) {
			held.names.clear();
			held.types.clear();
			held.methods.clear();
		}
	}
}

/** The names a body uses, at the grain demand typing reaches by (docs/design/DEMAND_TYPING.md). */
class BodyReferences {
	/** Each qualified name it calls or reads: a function, a static field, or a type used as a value. */
	public final names:Map<String, Bool> = [];

	/** Each type it writes: in an annotation, a `new`, a cast or a type test. */
	public final types:Map<String, Bool> = [];

	/** Each method name it calls on a value, which a static extension can answer. */
	public final methods:Map<String, Bool> = [];

	public function new() {}
}
