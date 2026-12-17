import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.component.BoundText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.theme.Theme;
import std.reactive.Signal;
import std.test.Expect;

/** A failed binding must not suppress the next host frame request. */
@:access(haxeon.ui.LayoutSession) @:access(haxeon.ui.core.UiContext) @:access(haxeon.ui.core
	.ViewRoot) class BoundTextFailureMain {
	public static function boundTextFailure():Void {
		var ui = new UiContext(new LayoutSession(cast 0));
		var frame = new LayoutFrame(300, 80), source = new Signal<Int>(1), scheduled = 0;
		ui.onAnimationFrameRequested = () -> scheduled++;
		var view:View = new BoundText("value", () -> {
			var value = source.value;
			if (value == 2) throw new Exception("expected binding failure");
			return '$value';
		});
		ui.buildContext.setViewport(frame.width, frame.height);
		ui.buildContext.setEnvironmentViewport(frame.width, frame.height);
		ui.buildContext.beginFrame();
		var node = ui.buildContext.trackReads(() -> view.build(ui.buildContext).node());
		ui.buildContext.captureRootDependencies();
		ui.stateStore.endFrame();
		// Mount the prepared node in the real context, so the retry exercises its binding-only frame.
		ui.submitted.root = node;
		var submitted = new KeyedRoot("cache", () -> view);
		ui.submitted.view = submitted;
		ui.submitted.forRoot = true;
		ui.submitted.nodeCount = 1;
		ui.submitted.frameWidth = frame.width;
		ui.submitted.frameHeight = frame.height;
		ui.submitted.interactionRevision = ui.interactionStates.revision;
		ui.submitted.styleRevision = ui.buildContext.styleRevision;
		ui.submitted.gestureRevision = ui.gestures.revision;
		ui.submitted.theme = ui.buildContext.theme;
		ui.submitted.styleSheet = ui.buildContext.styleSheet;
		source.value = 2;
		if (scheduled != 1) return Expect.fail("check 1");
		var failed = false;
		try ui.submit(submitted, frame) catch (_:Exception) failed = true;
		if (!failed) return Expect.fail("check 2");
		source.value = 3;
		if (scheduled != 2) return Expect.fail("check 3");
		ui.buildContext.flushBindings(node);
		if (node.layout.text != "3" || node.semantics == null
			|| node.semantics.label != "3") return Expect.fail("check 4");
		return rebindFailure() ? 42 : 5;
	}

	static function rebindFailure():Bool {
		var store = new StateStore(), context = new BuildContext(store, null, null, null, Theme.light());
		var source = new Signal<Int>(1);
		context.beginFrame();
		var first = new BoundText("replace", () -> '${source.value}');
		var node = context.trackReads(() -> first.build(context).node());
		store.endFrame();
		context.beginFrame();
		var rejectedSource = new Signal<Int>(0);
		var broken = new BoundText("replace", () -> {
			var _ = rejectedSource.value;
			throw new Exception("expected rebind failure");
		});
		var failed = false;
		try context.trackReads(() -> broken.build(context).node()) catch (_:Exception) failed = true;
		store.endFrame();
		var connected = source.hasFieldReaders(0) && !rejectedSource.hasFieldReaders(0);
		source.value = 2;
		var recovered = true;
		try context.flushBindings(node) catch (_:Exception) recovered = false;
		var valid = failed && connected && recovered && node.layout.text == "2";
		context.dispose();
		return valid;
	}
}

// Reads NativeKit's clock; a Wasm test run has no native libraries.
#if !wasm
@:test function boundTextFailure():Void
	BoundTextFailureMain.boundTextFailure();
#end
