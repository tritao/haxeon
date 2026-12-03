import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.component.BoundText;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.text.Text;
#if !wasm
import std.process.Environment;
#end
import std.reactive.Signal;
import std.text.Numbers;

/** Mount either component in memory, then exercise real cached submissions without a native host. */
@:access(haxeon.ui.LayoutSession)
@:access(haxeon.ui.core.UiContext)
@:access(haxeon.ui.core.ViewRoot)
class ComponentIdleParity {
	static var ui:UiContext;
	static var frame:LayoutFrame;
	static var body:Void->View;
	static var root:View;
	static var source:Signal<String>;
	public static function prepare(mode:Int):Void {
		ui = new UiContext(new LayoutSession(cast 0));
		frame = new LayoutFrame(300, 80);
		ui.buildContext.setViewport(frame.width, frame.height);
		ui.buildContext.setEnvironmentViewport(frame.width, frame.height);
		source = new Signal<String>("one");
		var view:View = mode == 0 ? new TrackedScope("value", () -> new Text(source.value))
			: mode == 1 ? new BoundText("value", () -> source.value)
			: new TrackedScope("structure", () -> new BoundText("value", () -> source.value));
		body = () -> view;
		ui.buildContext.beginFrame();
		ui.submitted.root = ui.buildContext.trackReads(() -> view.build(ui.buildContext).node());
		ui.buildContext.captureRootDependencies();
		ui.stateStore.endFrame();
		var nodes = 0;
		ui.root.walk(_ -> nodes++);
		root = new KeyedRoot("idle", body);
		ui.submitted.view = root;
		ui.submitted.forRoot = true;
		ui.submitted.nodeCount = nodes;
		ui.submitted.frameWidth = frame.width;
		ui.submitted.frameHeight = frame.height;
		ui.submitted.interactionRevision = ui.interactionStates.revision;
		ui.submitted.styleRevision = ui.buildContext.styleRevision;
		ui.submitted.gestureRevision = ui.gestures.revision;
		ui.submitted.theme = ui.buildContext.theme;
		ui.submitted.styleSheet = ui.buildContext.styleSheet;
		ui.verifyRetentionEvery = 1;
		ui.submit(root, frame);
	}
	public static function perform(count:Int):Int {
		for (_ in 0...count) if (ui.submit(root, frame) != ui.root) return -1;
		return count;
	}
	// Wasm runs the exports from the harness (tools/test-component-idle-parity.sh); a Wasm module has no arguments.
	static function main():Int {
		#if wasm
		return 42;
		#else
		prepare(Numbers.parseInt(Environment.arguments()[0]).unwrap());
		hl.Gc.censusStart(0);
		var result = perform(1024);
		hl.Gc.censusStop();
		hl.Gc.censusDump(Environment.arguments()[1]);
		return result == 1024 ? 42 : 1;
		#end
	}
}
