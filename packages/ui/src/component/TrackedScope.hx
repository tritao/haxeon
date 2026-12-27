package haxeon.ui.component;
import haxeon.ui.core.Builder;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;

/**
 * A tracked, independently re-running plain Haxe view body, placed at the slot of its key. Two are equal when their keys
 * and styles are and they run the same body function.
 */
struct TrackedScope implements View implements Equatable {
	/** The kind of every re-running scope; each is placed at its own key's slot. */
	public static final Kind = StyleType("tracked-scope");

	final key:Key;
	final scope:TrackedBody;

	/** A scope keyed `key` that runs `body` again on its own when what it read changes. */
	public function new(key:String, escaping body:() -> View, ?style:LayoutStyle) {
		if (key == null || key.isEmpty()
			|| body == null) {
			throw Exception("A re-running scope needs a key and body");
		}
		this.key = Key(key);
		scope = TrackedBody(body, style);
	}

	/** Mounts the scope at the slot of its key. */
	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, scope);
}

/** The component a `TrackedScope` mounts: it runs the body and returns what the body describes. */
private struct TrackedBody implements Component implements Equatable {
	// What the body shows is what this function returns, so a new function is a new description.
	final describeView:Builder<() -> View>;

	public function new(escaping body:() -> View, final style:Null<LayoutStyle>) {
		describeView = Builder(body);
	}

	public function kind():StyleType return TrackedScope.Kind;

	public function body(context:BuildContext):ViewRoot {
		// Description construction can build helper nodes; only the returned body's root owns this identity.
		var reserved = context.deferRootIdentity();
		var result = describe(context, reserved);
		if (result == null) throw Exception("A re-running scope returned no view");
		var root = result.build(context).node();
		if (style != null) root.style = root.style.overriddenBy(style);
		return root;
	}

	function describe(context:BuildContext, reserved:Null<haxeon.ui.core.NodeId>):View {
		try {
			var result = describeView.call();
			context.restoreRootIdentity(reserved);
			return result;
		} catch (error:Exception) {
			context.restoreRootIdentity(reserved);
			throw error;
		}
	}
}
