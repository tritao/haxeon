import haxe.Exception;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.Animation;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import std.reactive.Signal;

/** Moves a bar's width one pixel a frame, through a signal the bar reads, when `writes` is set. */
private class Mover implements Animation {
	public final width:Signal<Int>;
	public var writes = false;

	public function new(width:Signal<Int>)
		this.width = width;

	public function advance(deltaSeconds:Float):Bool {
		if (writes) width.value = width.value + 1;
		return true;
	}
}

/** A component that reads the animated width. */
private struct Bar implements Component implements Equatable {
	public static final Kind = new StyleType("animation-bar");
	public static var runs = 0;

	final width:Signal<Int>;

	public function new(width:Signal<Int>)
		this.width = width;

	public function kind():StyleType
		return Kind;

	public function equals(other:Bar):Bool
		return width == other.width;

	public function body(context:BuildContext):ViewRoot {
		runs++;
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(10 + width.value);
		style.height = LayoutAxis.fixed(10);
		return context.createNode(context.rootId("bar"), LayoutVisualKind.Box, style);
	}
}

/** The root, a component over the animated width as an application's root is: a frame that is not reused builds it again. */
private struct Screen implements Component implements Equatable {
	public static final Kind = new StyleType("animation-screen");
	public static var runs = 0;

	final width:Signal<Int>;

	public function new(width:Signal<Int>)
		this.width = width;

	public function kind():StyleType
		return Kind;

	public function equals(other:Screen):Bool
		return width == other.width;

	public function body(context:BuildContext):ViewRoot {
		runs++;
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(300);
		style.height = LayoutAxis.fixed(200);
		var root = context.createNode(context.rootId("screen"), LayoutVisualKind.Box, style);
		root.add(context.build(new Bar(width)));
		return root;
	}
}

/**
 * An animation that needs frames reaches the view only through what it writes: a frame in which it writes nothing reuses the
 * submitted tree and layout as they were, and one in which it writes runs again only the component that read it.
 */
class AnimationFrameTests {
	public static function checkAnimationFrames():Void {
		var stage = run();
		if (stage != 42)
			throw new Exception("Animation frames rebuilt more than what the animation wrote, at stage " + stage);
	}

	static function run():Int {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 200);
		frame.deltaSeconds = 1.0 / 60.0;
		var width = new Signal(0), mover = new Mover(width);
		var screen = new Screen(width);
		Screen.runs = 0;
		Bar.runs = 0;
		ui.submit(screen, frame);
		ui.animations.track(mover);
		if (!ui.needsAnimationFrame) return 1;
		for (_ in 0...3) {
			ui.submit(screen, frame);
			var metrics = ui.frameMetrics;
			if (metrics == null || !metrics.reusedSubmission) return 2;
		}
		if (Screen.runs != 1 || Bar.runs != 1) return 3;
		mover.writes = true;
		for (_ in 0...3) ui.submit(screen, frame);
		var submitted = ui.root;
		var bar = submitted == null ? null : submitted.children[0];
		if (Screen.runs != 1 || Bar.runs != 4 || bar == null || bar.style.width.value != 13) return 4;
		if (ui.verifyRetention(frame) != null) return 5;
		ui.dispose();
		return 42;
	}
}

// A layout session needs the native UI library; a Wasm test run has none.
#if !wasm
@:test function animationFrames():Void
	AnimationFrameTests.checkAnimationFrames();
#end
