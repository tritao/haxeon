package haxeon.ui.component;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/** The body of a scope made from a plain function: `TrackedScope`, `ReadScope` and `MemoScope`. */
internal class ScopeBody {
	/** Builds the view `describe` returns as the scope's root, with the fields `style` assigns laid over its own. */
	public static function build(context:BuildContext, style:Null<LayoutStyle>, describe:() -> View):ViewRoot {
		// Description construction can build helper nodes; only the returned body's root owns this identity.
		var reserved = context.deferRootIdentity();
		var view = describeWith(context, reserved, describe);
		if (view == null) throw Exception("A re-running scope returned no view");
		var root = view.build(context).node();
		if (style != null) root.style = root.style.overriddenBy(style);
		return root;
	}

	static function describeWith(context:BuildContext, reserved:Null<NodeId>, describe:() -> View):View {
		defer context.restoreRootIdentity(reserved);
		return describe();
	}
}
