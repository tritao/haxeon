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
 * A view body that runs again only when its input differs (`!=`) from the last one or something it read changed, placed at
 * the slot of its key. Like a `ReadScope`, it is kept when its parent describes it again with another function; what the
 * function captures instead of taking from `input` is not seen to change.
 */
struct MemoScope<T:Equatable> implements View implements Equatable {
	/** The kind of every memo scope; each is placed at its own key's slot. */
	public static final Kind = StyleType("memo-scope");

	final key:Key;
	final scope:MemoBody<T>;

	/** A scope keyed `key` showing what `body` returns for `input`, with the fields `style` assigns laid over its root's. */
	public function new(key:String, input:T, escaping body:(T) -> View, ?style:LayoutStyle) {
		if (key == null || key.isEmpty() || body == null) throw Exception("A memo scope needs a key and body");
		this.key = Key(key);
		scope = MemoBody(input, Handler(body), style);
	}

	/** Mounts the scope at the slot of its key. */
	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, scope);
}

/** The component a `MemoScope` mounts. */
private struct MemoBody<T:Equatable> implements Component implements Equatable {
	final input:T;
	// A handler rather than a `Builder`: two are equal whatever they hold, and a kept body takes the newer function.
	final describeView:Handler<(T) -> View>;
	final style:Null<LayoutStyle>;

	public function kind():StyleType
		return MemoScope.Kind;

	public function body(context:BuildContext):ViewRoot
		return ScopeBody.build(context, style, () -> describeView.call(input));
}
