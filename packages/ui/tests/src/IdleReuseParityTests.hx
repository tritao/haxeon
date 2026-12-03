import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

/** An already submitted tree, seeded so the real reuse branch runs without a native host. */
@:access(haxeon.ui.LayoutSession)
@:access(haxeon.ui.core.UiContext)
class IdleReuseParity {
	static var ui:UiContext;
	static var frame:LayoutFrame;
	static var body:Void->View;
	static var root:View;
	public static function prepare():Void {
		var session = new LayoutSession(cast 0);
		ui = new UiContext(session);
		frame = new LayoutFrame(300, 80);
		ui.buildContext.setViewport(frame.width, frame.height);
		ui.buildContext.setEnvironmentViewport(frame.width, frame.height);
		body = () -> null;
		ui.submitted.root = new RenderNode(new WidgetId(1), LayoutVisualKind.Box);
		root = new KeyedRoot("idle", body);
		ui.submitted.view = root;
		ui.submitted.forRoot = true;
		ui.submitted.nodeCount = 1;
		ui.submitted.frameWidth = frame.width;
		ui.submitted.frameHeight = frame.height;
		ui.submitted.interactionRevision = ui.interactionStates.revision;
		ui.submitted.styleRevision = ui.buildContext.styleRevision;
		ui.submitted.gestureRevision = ui.gestures.revision;
		ui.submitted.theme = ui.buildContext.theme;
		ui.submitted.styleSheet = ui.buildContext.styleSheet;
		ui.buildContext.captureRootDependencies();
		ui.verifyRetentionEvery = 1;
		ui.submit(root, frame);
	}
	public static function perform(count:Int):Int {
		for (_ in 0...count) if (ui.submit(root, frame) != ui.root) return -1;
		return count;
	}
}

// Reads NativeKit's clock; a Wasm test run has no native libraries.
#if !wasm
/** An unchanged root submitted again reuses the frame without allocating. */
@:test function unchangedReuseAllocatesNothing():Void {
	IdleReuseParity.prepare();
	var result = 0;
	Allocations.expectNone("idle-reuse", () -> result = IdleReuseParity.perform(1024));
	Expect.equal(result, 1024);
}
#end
