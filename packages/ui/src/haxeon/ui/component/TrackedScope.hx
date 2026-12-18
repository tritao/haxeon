package haxeon.ui.component;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;

/** A tracked, independently re-running plain Haxe view body, placed at the slot of its key. */
class TrackedScope implements View {
	/** The kind of every re-running scope; each is placed at its own key's slot. */
	public static final Kind = new StyleType("tracked-scope");

	final key:Key;
	final scope:TrackedBody;

	/** A scope keyed `key` that runs `body` again on its own when what it read changes. */
	public function new(key:String, @:escaping body:Void->View, ?style:LayoutStyle) {
		if (key == null || key.isEmpty()
			|| body == null) throw new Exception("A re-running scope needs a key and body");
		this.key = new Key(key);
		scope = new TrackedBody(body, style);
	}

	/** Mounts the scope at the slot of its key. */
	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, scope);
}

/** The component a `TrackedScope` mounts: it runs the body and returns what the body describes. */
private class TrackedBody implements Component {
	final describeView:Void->View;
	final style:Null<LayoutStyle>;

	public function new(@:escaping body:Void->View, style:Null<LayoutStyle>) {
		describeView = body;
		this.style = style;
	}

	public function kind():StyleType return TrackedScope.Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is TrackedBody)) return false;
		var other:TrackedBody = cast previous;
		return describeView == other.describeView && style == other.style;
	}

	public function body(context:BuildContext):ViewRoot {
		// Description construction can build helper nodes; only the returned body's root owns this identity.
		var reserved = context.deferRootIdentity();
		var result = describe(context, reserved);
		if (result == null) throw new Exception("A re-running scope returned no view");
		var root = result.build(context).node();
		if (style != null) root.style = root.style.overriddenBy(style);
		return root;
	}

	function describe(context:BuildContext, reserved:Null<haxeon.ui.core.NodeId>):View {
		try {
			var result = describeView();
			context.restoreRootIdentity(reserved);
			return result;
		} catch (error:Exception) {
			context.restoreRootIdentity(reserved);
			throw error;
		}
	}
}
