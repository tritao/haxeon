package haxeon.ui.widgets.layout;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleSheet;

/**
 * Applies `sheet`'s rules to what `child` builds, over the theme's and the application's rules and over the sheets of
 * containers around it; local style still wins. Selectors match each node alone, so a subtree is styled without
 * passing classes down to every widget in it.
 */
struct ScopedStyleSheet implements View implements Equatable {
	/** The rules for the subtree. */
	final sheet:Shared<StyleSheet>;

	/** The sheet's revision when described: a sheet whose rules changed since is a change. */
	final revision:Int;

	/** What the rules apply to. */
	final child:Child;

	/** `child` with `sheet`'s rules. */
	public function new(sheet:StyleSheet, child:View) {
		if (sheet == null || child == null) throw Exception("Scoped style sheets require a sheet and a child");
		this.sheet = Shared(sheet);
		this.revision = sheet.revision;
		this.child = Child(child);
	}

	public function build(context:BuildContext):ViewRoot
		return context.withStyleSheet(sheet.value, () -> child.view.build(context));
}
