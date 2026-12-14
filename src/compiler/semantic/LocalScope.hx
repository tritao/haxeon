package compiler.semantic;

/**
 * The names in scope while a body is canonicalized: each maps to true (a module-level name that qualifies) or false (a local that
 * shadows it). A nested scope is a node over its parent, so binding the names of a block or a parameter list costs only those names;
 * it used to copy the whole enclosing scope (the module's every name) for each one.
 */
@:nullSafety(Strict)
private class LocalScopeNode {
	public final parent:Null<LocalScopeNode>;
	public final own:Map<String, Bool>;

	public function new(own:Map<String, Bool>, parent:Null<LocalScopeNode>) {
		this.own = own;
		this.parent = parent;
	}
}

@:nullSafety(Strict)
abstract LocalScope(LocalScopeNode) {
	inline function new(node:LocalScopeNode)
		this = node;

	/** A scope that is `names` and nothing else: the module's table, shared, not copied. */
	public static function ofNames(names:Map<String, Bool>):LocalScope
		return new LocalScope(new LocalScopeNode(names, null));

	/** An empty child scope over this one, ready to receive local bindings without touching this scope. */
	public function child():LocalScope
		return new LocalScope(new LocalScopeNode([], this));

	/** This scope with `names` bound as locals (each maps to false). The scope itself is unchanged. */
	public function bind(names:Array<Null<String>>):LocalScope {
		var own:Null<Map<String, Bool>> = null;
		for (name in names)
			if (name != null && get(name) != false) {
				if (own == null)
					own = [];
				own.set(name, false);
			}
		return own == null ? abstract : new LocalScope(new LocalScopeNode(own, this));
	}

	/** This scope with a single `name` bound as a local. Returns this scope unchanged when already bound or null. */
	public function bindOne(name:Null<String>):LocalScope {
		if (name == null || get(name) == false)
			return abstract;
		var own:Map<String, Bool> = [];
		own.set(name, false);
		return new LocalScope(new LocalScopeNode(own, this));
	}

	/** This scope with up to two names bound as locals. Returns this scope unchanged when already bound or null. */
	public function bindTwo(first:Null<String>, second:Null<String>):LocalScope {
		var needFirst = first != null && get(first) != false,
			needSecond = second != null && get(second) != false;
		if (!needFirst && !needSecond)
			return abstract;
		var own:Map<String, Bool> = [];
		if (needFirst && first != null)
			own.set(first, false);
		if (needSecond && second != null)
			own.set(second, false);
		return new LocalScope(new LocalScopeNode(own, this));
	}

	public function exists(name:String):Bool {
		var node:Null<LocalScopeNode> = this;
		while (node != null) {
			if (node.own.exists(name))
				return true;
			node = node.parent;
		}
		return false;
	}

	/** The innermost entry for `name`: false for a local, true for a qualifying module name, null when absent. */
	public function get(name:String):Null<Bool> {
		var node:Null<LocalScopeNode> = this;
		while (node != null) {
			var value = node.own.get(name);
			if (value != null)
				return value;
			node = node.parent;
		}
		return null;
	}

	/** Sets `name` in this scope's own table; callers only set on a scope they created with `bind`. */
	public inline function set(name:String, value:Bool):Void
		this.own.set(name, value);
}
