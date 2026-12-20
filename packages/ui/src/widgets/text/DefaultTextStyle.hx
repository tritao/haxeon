package haxeon.ui.widgets.text;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.style.ComputedStyle.StyleSource;

/** Applies sparse typography to a subtree while preserving outer inheritance. */
struct DefaultTextStyle implements View implements Equatable {
	/** What the style applies to. */
	final child:Child;

	/** The changes to the inherited text style. */
	public final style:TextStyleOverride;

	static final Source = StyleSource("local", "default-text-style", -1, "local");

	/** Applies `style` to the text `child` builds, over what it inherits. */
	public function new(child:View, style:TextStyleOverride) {
		if (child == null || style == null)
			throw Exception("Default text styles require a child and style");
		this.child = Child(child);
		this.style = style;
	}

	/** Builds `child` under the inherited style with `style`'s text properties set over it. */
	public function build(context:BuildContext):ViewRoot {
		var edited = context.inheritedOrRoot().edit();
		edited.rootSize = context.rootSize();
		var changes = style;
		for (declaration in changes.declarations()) declaration.applyTo(edited, Source);
		return context.withStyleParent(edited.build(), () -> child.view.build(context));
	}
}
