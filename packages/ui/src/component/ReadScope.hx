package haxeon.ui.component;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
 * A view body that runs again only when something it read changed, placed at the slot of its key. Unlike a `TrackedScope`,
 * it is kept when its parent describes it again with another function, so a parent can write the body as a closure without
 * rebuilding it each time.
 *
 * The body must therefore read what it shows from tracked state. A plain value the closure captures is not seen to change;
 * pass one through `MemoScope`. When a read does change, the newest function given is the one that runs.
 */
struct ReadScope implements View implements Equatable {
	/** The kind of every read scope; each is placed at its own key's slot. */
	public static final Kind = StyleType("read-scope");

	final key:Key;
	final scope:ReadBody;

	/** A scope keyed `key` showing what `body` returns, with the fields `style` assigns laid over its root's. */
	public function new(key:String, escaping body:(BuildContext) -> View, ?style:LayoutStyle) {
		if (key == null || key.isEmpty() || body == null) throw Exception("A read scope needs a key and body");
		this.key = Key(key);
		scope = ReadBody(Handler(body), style);
	}

	/** Mounts the scope at the slot of its key. */
	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, scope);
}

/** The component a `ReadScope` mounts. */
private struct ReadBody implements Component implements Equatable {
	// A handler rather than a `Builder`: two are equal whatever they hold, and a kept body takes the newer function.
	final describeView:Handler<(BuildContext) -> View>;
	final style:Null<LayoutStyle>;

	public function kind():StyleType
		return ReadScope.Kind;

	public function body(context:BuildContext):ViewRoot
		return ScopeBody.build(context, style, () -> describeView.call(context));
}
