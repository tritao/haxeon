package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;

/** Horizontal composition over a generic box render node. */
class Row implements View {
	final key:Key;
	final children:Array<KeyedView>;

	/** The row's box: its children laid out left to right, with its gap, padding and alignment. */
	public final style:LayoutStyle;

	static final EmptyChildren:Array<KeyedView> = [];

	/** A row of `children`, each keyed so its state survives reordering. */
	public function new(key:String, children:Array<KeyedView>, ?style:LayoutStyle) {
		this.key = new Key(key);
		this.children = children == null ? EmptyChildren : children;
		this.style = style ?? new LayoutStyle();
		this.style.direction = LayoutDirection.LeftToRight;
	}

	static final Tags = ["row"];

	public function body(context:BuildContext):ViewRoot
		return LinearLayout.build(context, key, Tags, style, children);
}
