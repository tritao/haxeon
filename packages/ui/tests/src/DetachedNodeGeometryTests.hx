import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;

/**
 * Regression test for RenderNode.hasResolvedGeometry() on detached nodes (e.g. during tab drag).
 * A node detached from a solved tree retains its solver reference while its layout box is detached
 * (`!box.attached && box.item == null`), so hasResolvedGeometry() must return false rather than
 * allowing callers to throw inside LayoutSolver.itemOfBox.
 */
class DetachedNodeGeometryTests {
	static function check(value:Bool, message:String):Void {
		if (!value) throw new Exception(message);
	}

	public static function checkDetachedNodeHasNoResolvedGeometry():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(200, 120);
		var view = new Column([
			new Keyed("a", new FixedBoxView("a", 80, 30)),
			new Keyed("b", new FixedBoxView("b", 80, 30))
		]);
		var root = ui.submit(view, frame);
		check(root.children.length == 2, "expected two child nodes");
		var child = root.children[0];
		check(child.hasResolvedGeometry(), "attached solved child must report resolved geometry");
		// Submitting a frame without `child` detaches its layout box from the solver while keeping box.solver.
		ui.submit(new Column([new Keyed("b", new FixedBoxView("b", 80, 30))]), frame);
		check(!child.hasResolvedGeometry(), "detached child must not report resolved geometry");
		check(child.resolved == null, "detached child resolved property must return null instead of throwing");
		ui.dispose();
		fonts.dispose();
	}
}

private class FixedBoxView implements View {
	final name:String;
	final w:Float;
	final h:Float;

	public function new(name:String, w:Float, h:Float) {
		this.name = name;
		this.w = w;
		this.h = h;
	}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(w);
		style.height = LayoutAxis.fixed(h);
		return context.createNode(context.rootId(name), LayoutVisualKind.Box, style);
	}
}

#if !wasm
@:test function detachedNodeHasNoResolvedGeometry():Void
	DetachedNodeGeometryTests.checkDetachedNodeHasNoResolvedGeometry();
#end
