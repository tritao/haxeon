package haxeon.ui.host;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.layout.Box;

/**
 * A `UiApplication` that is one function from its `UiContext` to the window's view, shown over a window filled with the
 * theme's surface color. `UiHost.runView` runs one; make it yourself for another host, such as `UiHost.open` or
 * `EmbeddedUiHost`.
 *
 * The function runs again when observed state it read changes (a `Signal`, a `Derived`), from input or not, and frames in
 * between reuse what it built. A change to a plain variable is not seen.
 */
class ViewApplication implements UiApplication implements std.Disposable {
	final ui:UiContext;
	final root:View;

	/** An application showing what `build` returns, with `host`'s fonts and `theme`, or the default theme. */
	public function new(host:UiHostContext, escaping build:(UiContext) -> View, ?theme:Theme) {
		var look = theme ?? Theme();
		ui = UiContext(null, host.fonts, look);
		root = ClosureView(ui, build, look);
	}

	/** The context the view is built in. */
	public function context():UiContext return ui;

	/** Submits the view for this frame. */
	public function submit(frame:LayoutFrame):RenderNode return ui.submit(root, frame);

	/** Releases the context and the state its views kept. */
	public function dispose():Void ui.dispose();
}

/** The application's root component: one instance, so it is kept until something its function read changes. */
private struct ClosureView implements Component {
	/** The style type of the root component. */
	public static final Kind = StyleType("view-application");

	public function new(public final ui:UiContext, @:escaping public final content:(UiContext) -> View,
			public final theme:Theme) {}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot
		return Box(LayoutAxis.grow(), LayoutAxis.grow(), theme.tokens.surface, child: content(ui)).build(context);
}
