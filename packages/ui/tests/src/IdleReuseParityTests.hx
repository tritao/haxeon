import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import std.test.Expect;

/** An already submitted tree, seeded so the real reuse branch runs without a native host. */
@:access(haxeon.ui.LayoutSession)
@:access(haxeon.ui.core.UiContext)
class IdleReuseParity {
	final ui:UiContext;
	final frame:LayoutFrame;
	final root:View;
	public function new() {
		var session = new LayoutSession(cast 0);
		var ui = new UiContext(session), frame = new LayoutFrame(300, 80);
		this.ui = ui;
		this.frame = frame;
		ui.buildContext.setViewport(frame.width, frame.height);
		ui.buildContext.setEnvironmentViewport(frame.width, frame.height);
		ui.submitted.root = new RenderNode(new NodeId(1), LayoutVisualKind.Box);
		// The seeded frame is reused, so the body never runs.
		var root:View = new KeyedRoot("idle", () -> throw new Exception("An unchanged root ran its body"));
		this.root = root;
		ui.submitted.view = root;
		ui.submitted.forRoot = true;
		ui.submitted.nodeCount = 1;
		ui.submitted.frameWidth = frame.width;
		ui.submitted.frameHeight = frame.height;
		ui.submitted.framePixelScale = frame.pixelScale;
		ui.submitted.interactionRevision = ui.interactionStates.revision;
		ui.submitted.styleRevision = ui.buildContext.styleRevision;
		ui.submitted.gestureRevision = ui.gestures.revision;
		ui.submitted.theme = ui.buildContext.theme;
		ui.submitted.styleSheet = ui.buildContext.styleSheet;
		ui.verifyRetentionEvery = 1;
		ui.submit(root, frame);
	}
	public function perform(count:Int):Int {
		for (_ in 0...count) {
			if (ui.submit(root, frame) != ui.root) return -1;
		}
		return count;
	}
}

// Reads NativeKit's clock; a Wasm test run has no native libraries.
#if !wasm
/** An unchanged root submitted again reuses the frame without allocating. */
@:test function unchangedReuseAllocatesNothing():Void {
	var parity = new IdleReuseParity();
	var result = 0;
	Expect.noAllocations("idle-reuse", () -> result = parity.perform(1024));
	Expect.equal(result, 1024);
}
#end
