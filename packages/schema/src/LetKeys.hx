package std.schema;

import std.document.LetBinding;

/** The keys a checked document's `let` bindings are evaluated under, which no formula can spell. */
internal class LetKeys {
	/** Each registered binding under its key. */
	public final bindings:Map<String, LetBinding> = [];

	final keys:Map<LetBinding, String> = [];

	public function new() {}

	/** Names a binding written in `owner`, a file or a block. */
	public function register(binding:LetBinding, owner:String):Void {
		final key = '$$let:$owner:${binding.name}';
		keys.set(binding, key);
		bindings.set(key, binding);
	}

	public function key(binding:LetBinding):Null<String> return keys.get(binding);

	/** The keys that the names of the `visible` bindings stand for. */
	public function scope(visible:Map<String, LetBinding>):Map<String, String> {
		final resolved:Map<String, String> = [];
		for (name => binding in visible) {
			final target = keys.get(binding);
			if (target != null) resolved.set(name, target);
		}
		return resolved;
	}
}
