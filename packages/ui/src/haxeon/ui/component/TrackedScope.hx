package haxeon.ui.component;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** A tracked, independently re-running plain Haxe view body. */
class TrackedScope implements Component {
	final key:String;
	final describeView:Void->View;
	final style:Null<LayoutStyle>;

	/** A scope keyed `key` that runs `body` again on its own when what it read changes. */
	public function new(key:String, @:escaping body:Void->View, ?style:LayoutStyle) {
		if (key == null || key.isEmpty()
			|| body == null) throw new Exception("A re-running scope needs a key and body");
		this.key = key;
		describeView = body;
		this.style = style;
	}
	public function scopeKey():String return key;
	public function inputsEqual(previous:View):Bool {
		if (!(previous is TrackedScope)) return false;
		var other:TrackedScope = cast previous;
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
	function describe(context:BuildContext, reserved:Null<haxeon.ui.core.WidgetId>):View {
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
