package haxeon.ui.widgets.text;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.style.ComputedStyle.StyleSource;

/** Applies sparse typography to a subtree while preserving outer inheritance. */
class DefaultTextStyle implements View {
	/** What the style applies to. */
	public final child:View;

	/** The changes to the inherited text style. */
	public final style:TextStyleOverride;

	static final Source = new StyleSource("local", "default-text-style", -1, "local");

	/** Applies `style` to the text `child` builds, over what it inherits. */
	public function new(child:View, style:TextStyleOverride) {
		if (child == null || style == null)
			throw new Exception("Default text styles require a child and style");
		this.child = child;
		this.style = style;
	}

	/** Builds `child` under the inherited style with `style`'s text properties set over it. */
	public function build(context:BuildContext):ViewRoot {
		var edited = context.inheritedOrRoot().edit();
		var changes = style;
		for (declaration in changes.declarations()) declaration.applyTo(edited, Source);
		return context.withStyleParent(edited.build(), () -> child.build(context));
	}
}
