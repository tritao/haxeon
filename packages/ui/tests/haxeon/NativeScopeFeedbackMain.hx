import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.BoundText;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleState;
import std.reactive.Signal;

/** A component the outer scope describes with equal inputs every time, so its body is kept. */
class FeedbackBody implements View {
	final value:Int;
	final revision:Signal<Int>;
	public function new(value:Int, revision:Signal<Int>) {
		this.value = value;
		this.revision = revision;
	}
	public function scopeKey():Null<String> return "body";
	public function inputsEqual(previous:View):Bool {
		if (!Std.isOfType(previous, FeedbackBody)) return false;
		var other:FeedbackBody = cast previous;
		return value == other.value && revision == other.revision;
	}
	public function body(context:BuildContext):ViewRoot return new FeedbackGeometry(revision).build(context);
}

class FeedbackGeometry implements View {
	final revision:Signal<Int>;
	public function new(revision:Signal<Int>) this.revision = revision;
	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(100);
		style.height = LayoutAxis.fixed(100);
		var root = context.createNode(context.rootId("viewport"), LayoutVisualKind.Box, style);
		root.states = context.interactionStates.get(root.id);
		var barStyle = new LayoutStyle();
		// The bar shows once the first frame is built: its body reruns alone for it, and the outer scope after it.
		var shown = context.state(context.id("bar-shown"), false);
		barStyle.width = LayoutAxis.fixed(5);
		barStyle.height = LayoutAxis.fixed(shown.value ? 40 : 0);
		barStyle.positioning = LayoutPositioning.Absolute;
		barStyle.positionX = shown.value ? 50 : 0;
		barStyle.visible = shown.value;
		root.add(context.createNode(context.rootId("bar"), LayoutVisualKind.Box, barStyle));
		context.afterBuild(() -> {
			if (!shown.value) shown.update(true);
			if (revision.value == 0) revision.value = 1;
		});
		return root;
	}
}

class NativeScopeFeedbackMain {
	static function main():Int {
		var session = LayoutSession.create(), ui = new UiContext(session), revision = new Signal<Int>(0);
		var view:View = new TrackedScope("feedback", () -> {
			var _ = revision.value;
			return new FeedbackBody(1, revision);
		});
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(200, 200);
		var builds = 0;
		function build():View {
			builds++;
			return view;
		}
		ui.submit(new KeyedRoot("feedback", build), frame);
		var before = builds;
		var mounted = ui.root;
		if (mounted == null) return 3;
		ui.interactionStates.set(mounted.id, StyleState.Pressed);
		revision.value = 2;
		ui.submit(new KeyedRoot("feedback", build), frame);
		// The local update needs no outer build; every-frame verification still performs its fresh build.
		if (builds != before + 1) return 2;
		mounted = ui.root;
		if (mounted == null) return 4;
		ui.interactionStates.set(mounted.id, StyleState.empty());
		before = builds;
		ui.submit(new KeyedRoot("feedback", build), frame);
		if (builds != before + 1) return 5;
		var valid = ui.verifyRetention(frame) == null;
		ui.dispose();
		session.dispose();
		return valid && liveText() ? 42 : 1;
	}

	static function liveText():Bool {
		var fontPath = Sys.getEnv("NKUI_TEST_FONT_PATH");
		if (fontPath == null) return false;
		var fonts = FontCollection.create();
		fonts.add(fontPath);
		var session = LayoutSession.create(), ui = new UiContext(session, fonts);
		ui.verifyRetentionEvery = 1;
		var source = new Signal<String>("one"), frame = new LayoutFrame(200, 100);
		var view:View = new BoundText("live", () -> source.value);
		// A component root, so frames that only update the binding keep the mounted node.
		var root:View = new KeyedRoot("live", () -> view);
		ui.submit(root, frame);
		var mounted = ui.root;
		if (mounted == null) return false;
		var revision = mounted.contentRevision;
		source.value = "a much longer value";
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null) {
			Sys.println("LIVE TEXT missing changed root");
			return false;
		}
		if (mounted.layout.text != source.value || mounted.contentRevision != revision + 1) {
			Sys.println("LIVE TEXT changed: text="
				+ mounted.layout.text + " revision=" + revision + "->" + mounted.contentRevision);
			return false;
		}
		revision = mounted.contentRevision;
		source.value = "temporary";
		source.value = "a much longer value";
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null || mounted.contentRevision != revision) {
			Sys.println("LIVE TEXT unchanged revision");
			return false;
		}
		// A binding's announced text must never hide an unrelated style mutation. On the root of a component it is caught as a
		// caller's change to that root.
		var width = mounted.layout.style.width;
		var mountedStyle = mounted.layout.style;
		mountedStyle.width = LayoutAxis.fixed(111);
		mounted.layout.style = mountedStyle;
		source.value = "another value";
		var rejected = false;
		try ui.submit(root, frame) catch (error:Dynamic) {
			var message = Std.string(error);
			rejected = message.indexOf("changed outside a build") >= 0 || message.indexOf("A caller changed") >= 0;
		}
		var mountedStyle = mounted.layout.style;
		mountedStyle.width = width;
		mounted.layout.style = mountedStyle;
		// The rejected frame is built again before the next case.
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null) return false;
		mounted.layout.text = "unannounced text";
		ui.buildContext.requestBindingFrame();
		var textRejected = false;
		try ui.submit(root, frame) catch (error:Dynamic) {
			textRejected = Std.string(error).indexOf("changed outside a build") >= 0;
		}
		ui.dispose();
		session.dispose();
		fonts.dispose();
		if (!rejected) Sys.println("LIVE TEXT unrelated style edit was not rejected");
		if (!textRejected) Sys.println("LIVE TEXT unannounced text edit was not rejected");
		return rejected && textRejected;
	}
}
