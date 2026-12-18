package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;

/** A view placed in its own slot: under a stable key among its siblings, or anywhere a body places two of a kind. */
class KeyedView implements View {
	/** The view's key among its siblings. */
	public final key:Key;

	/** The view placed. */
	public final view:View;

	/** `view` under the key `key`. Throws when `key` is empty or there is no view. */
	public function new(key:String, view:View) {
		if (view == null)
			throw new Exception("A keyed view requires a view");
		this.key = new Key(key);
		this.view = view;
	}

	/** Builds the view in the slot of its key. */
	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, view);
}
