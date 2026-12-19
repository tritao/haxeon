package haxeon.ui.widgets.layout;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleSheet;

/**
 * Applies `sheet`'s rules to what `child` builds, over the theme's and the application's rules and over the sheets of
 * containers around it; local style still wins. Selectors match each node alone, so a subtree is styled without
 * passing classes down to every widget in it.
 */
class ScopedStyleSheet implements View {
	/** The rules for the subtree. */
	public final sheet:StyleSheet;

	/** What the rules apply to. */
	public final child:View;

	/** `child` with `sheet`'s rules. */
	public function new(sheet:StyleSheet, child:View) {
		if (sheet == null || child == null) throw new Exception("Scoped style sheets require a sheet and a child");
		this.sheet = sheet;
		this.child = child;
	}

	public function build(context:BuildContext):ViewRoot
		return context.withStyleSheet(sheet, () -> child.build(context));
}
