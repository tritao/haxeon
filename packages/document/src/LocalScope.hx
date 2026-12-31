package std.document;

/** The `let` bindings in effect at a place in the document, innermost first. */
internal class LocalScope {
	public final bindings:Array<LetBinding>;
	public final outer:Null<LocalScope>;

	public function new(bindings:Array<LetBinding>, outer:Null<LocalScope>) {
		this.bindings = bindings;
		this.outer = outer;
	}

	/** The innermost `let` binding with `name`, or null. */
	public function find(name:String):Null<LetBinding>
		return bindings.find(binding -> binding.name == name) ?? outer?.find(name);

	/** All `let` bindings in scope, innermost overriding outer bindings of the same name. */
	public function collect():Map<String, LetBinding> {
		final result = outer == null ? new Map<String, LetBinding>():outer.collect();
		for (binding in bindings) result.set(binding.name, binding);
		return result;
	}
}
