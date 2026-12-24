package std.document;

/** The `defaults` blocks in effect at a place in the document, innermost first. */
internal class DefaultScope {
	final rules:Array<Block>;
	final outer:Null<DefaultScope>;

	public function new(rules:Array<Block>, outer:Null<DefaultScope>) {
		this.rules = rules;
		this.outer = outer;
	}

	/** The innermost block for a kind that has the field. */
	public function find(kind:String, name:String):Null<Block>
		return rules.find(rule -> rule.kind == kind && rule.field(name) != null) ?? outer?.find(kind, name);
}
