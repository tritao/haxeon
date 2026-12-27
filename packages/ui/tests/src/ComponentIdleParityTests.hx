import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.component.LiveText;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

/** A component mounted in memory, so real cached submissions run without a native host. */
@:access(haxeon.ui.LayoutSession)
@:access(haxeon.ui.core.UiContext)
@:access(haxeon.ui.core.ViewRoot)
class ComponentIdleParity {
	final ui:UiContext;
	final frame:LayoutFrame;
	final root:View;
	public function new(mode:Int) {
		var ui = new UiContext(new LayoutSession(cast 0)), frame = new LayoutFrame(300, 80);
		this.ui = ui;
		this.frame = frame;
		ui.buildContext.setViewport(frame.width, frame.height);
		ui.buildContext.setEnvironmentViewport(frame.width, frame.height);
		var source = new Signal<String>("one");
		var view:View = mode == 0 ? new TrackedScope("value", () -> new Text(source.value))
			: mode == 1 ? new LiveText("value", () -> source.value)
			: new TrackedScope("structure", () -> new LiveText("value", () -> source.value));
		ui.buildContext.beginFrame();
		var built = ui.buildContext.trackReads(() -> view.build(ui.buildContext).node());
		ui.submitted.root = built;
		ui.stateStore.endFrame();
		var nodes = 0;
		built.walk(_ -> nodes++);
		var root:View = new KeyedRoot("idle", () -> view);
		this.root = root;
		ui.submitted.view = root;
		ui.submitted.forRoot = true;
		ui.submitted.nodeCount = nodes;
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
/** A mounted component whose inputs did not change is reused without allocating: a tracked scope, a bound text, and both. */
@:test function mountedComponentReuseAllocatesNothing():Void
	for (mode in 0...3) {
		var parity = new ComponentIdleParity(mode);
		var result = 0;
		Expect.noAllocations('component-reuse-$mode', () -> result = parity.perform(1024));
		Expect.equal(result, 1024);
	}
#end
