import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;

/**
 * One control in a window, driven by input events. Every event is followed by a frame, so a drag goes on across the
 * control's own rebuilds, and each frame is checked against a full rebuild.
 */
class ControlHarness {
	public final ui:UiContext;

	final kind:StyleType;
	final make:() -> View;
	var generation = 0;

	/** Shows the control of `kind` in what `make` returns, focused when it takes the focus. Text needs a `ui` with fonts. */
	public function new(kind:StyleType, @:escaping make:() -> View, ?ui:UiContext) {
		this.ui = ui ?? new UiContext(LayoutSession.create());
		this.kind = kind;
		this.make = make;
		this.ui.verifyRetentionEvery = 1;
		frame();
		this.ui.focusWidget(node().id);
		frame();
	}

	/** Has the caller describe the control again, with its value of now. */
	public function describe():Void {
		generation++;
		frame();
	}

	/** Runs a frame, in which only what changed is built again. */
	public function frame():Void
		ui.submit(new KeyedRoot('$generation', () -> new Column([new Keyed("control", make())])),
			new LayoutFrame(300.0, 200.0));

	/** The control's node. */
	public function node():RenderNode {
		var found:Null<RenderNode> = null;
		ui.root?.walk(node -> if (found == null && node.styleType == kind) found = node);
		return found ?? throw new Exception('No $kind is shown');
	}

	/** The value the control tells assistive technology. */
	public function value():Float {
		var semantics:Null<Semantics> = node().semantics;
		return semantics?.numericValue ?? throw new Exception("The control has no value");
	}

	public function geometry():ResolvedLayoutItem
		return node().resolved ?? throw new Exception("The control is not laid out");

	/** Presses `key`, repeats it `repeats` times and lets it go. */
	public function press(key:UiKey, ?modifiers:UiModifier, repeats:Int = 0):Void {
		keyDown(key, modifiers);
		for (_ in 0...repeats) send(UiEventKind.KeyRepeat, key, modifiers);
		send(UiEventKind.KeyUp, key, modifiers);
	}

	public function keyDown(key:UiKey, ?modifiers:UiModifier):Void
		send(UiEventKind.KeyDown, key, modifiers);

	function send(event:UiEventKind, key:UiKey, modifiers:Null<UiModifier>):Void {
		ui.key(event, key, modifiers ?? UiModifier.empty());
		frame();
	}

	public function down(x:Float, y:Float, ?modifiers:UiModifier, button:Int = 0):Void {
		ui.pointerDown(x, y, button, modifiers ?? UiModifier.empty());
		frame();
	}

	public function move(x:Float, y:Float, ?modifiers:UiModifier):Void {
		ui.pointerMove(x, y, modifiers ?? UiModifier.empty());
		frame();
	}

	public function up(x:Float, y:Float, ?modifiers:UiModifier, button:Int = 0):Void {
		ui.pointerUp(x, y, button, modifiers ?? UiModifier.empty());
		frame();
	}

	/** Ends the pointer's drag without a release. */
	public function cancel():Void {
		ui.pointerCancel(0, 0.0, 0.0);
		frame();
	}
}
