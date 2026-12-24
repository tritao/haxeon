package std.document;

/** The `defaults` blocks in effect at a place in the document, innermost first. */
internal class DefaultScope {
	final rules:Array<Block>;
	final outer:Null<DefaultScope>;

	public function new(rules:Array<Block>, outer:Null<DefaultScope>) {
		this.rules = rules;
		this.outer = outer;
	}

	public function find(kind:String, name:String):Null<Field> {
		final own = rules.find(rule -> rule.kind == kind)?.field(name);
		return own ?? outer?.find(kind, name);
	}
}
