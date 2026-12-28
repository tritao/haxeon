import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.theme.Theme;

/** Builds views as frames do, without laying them out, so that a test can count which bodies run. */
class ScopeHarness {
	public final context:BuildContext;

	final store = new StateStore();
	var root:Null<RenderNode> = null;

	public function new() context = new BuildContext(store, null, null, null, Theme.light());

	/** Builds `view` as a parent that describes it again does, and returns its root. */
	public function show(view:View):RenderNode {
		context.beginFrame();
		var built = context.trackReads(() -> view.build(context).node());
		store.endFrame();
		root = built;
		return built;
	}

	/** Runs the scopes whose reads changed, as the next frame does, and returns the root of the last view shown. */
	public function flush():RenderNode {
		var shown = root ?? throw new Exception("Nothing is shown");
		context.flushComponentScopes(shown);
		shown = context.currentRoot(shown);
		root = shown;
		return shown;
	}
}
