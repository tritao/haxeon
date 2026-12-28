package haxeon.ui.widgets.controls;

import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;

/**
 * Called as a drag or a key press that edits a `Slider` or an `AngleDial` starts and ends, so that the caller can make all of
 * it one change: preview what `onChange` reports, and keep or drop it at the end.
 */
typedef SliderGestureHandlers = {
	/** A pointer press starts a drag, before it changes the value. Calling the event's `preventDefault` refuses the drag. */
	?onBegin:(UiEvent) -> Void,

	/**
	 * The drag ended: true when the pointer was released, false when the drag was cancelled. Cancelled, the control shows the
	 * value from before the drag again, and the caller restores its own.
	 */
	?onFinish:(Bool) -> Void,

	/** A held key is about to repeat its step; called before each one. Calling the event's `preventDefault` refuses the step. */
	?onHold:(UiEvent) -> Void,

	/** A key that edits the value was let go, whether it repeated or not, or the control lost the focus while it was down. */
	?onRelease:() -> Void
}

/** A `SliderGestureHandlers` as a description holds it. */
internal struct SliderGestures implements Equatable {
	final onBegin:Null<Handler<(UiEvent) -> Void>>;
	final onFinish:Null<Handler<(Bool) -> Void>>;
	final onHold:Null<Handler<(UiEvent) -> Void>>;
	final onRelease:Null<Handler<() -> Void>>;

	public function new(handlers:Null<SliderGestureHandlers>) {
		var begin = handlers?.onBegin;
		var finish = handlers?.onFinish;
		var hold = handlers?.onHold;
		var release = handlers?.onRelease;
		onBegin = begin == null ? null : Handler(begin);
		onFinish = finish == null ? null : Handler(finish);
		onHold = hold == null ? null : Handler(hold);
		onRelease = release == null ? null : Handler(release);
	}

	/** Announces a drag, and returns whether it may start. */
	public function begin(event:UiEvent):Bool
		return allowed(onBegin, event);

	/** Announces that the drag ended with the pointer's release. */
	public function commit():Void
		onFinish?.call(true);

	/** Announces that the drag was cancelled, and returns whether the caller drops what it changed. */
	public function cancel():Bool {
		onFinish?.call(false);
		return onFinish != null;
	}

	/**
	 * Has the keys pressed on `node` that `edits` accepts call `step`, which prevents their default, and announces the ones held
	 * and let go. `keys` outlives the node, as a widget's state does.
	 */
	public function onKeys(node:RenderNode, keys:SliderKeys, escaping edits:(UiEvent) -> Bool,
			escaping step:(UiEvent) -> Void):Void {
		node.on(UiEventKind.KeyDown, event -> {
			if (!edits(event)) return;
			keys.down = true;
			step(event);
			event.preventDefault();
		});
		node.on(UiEventKind.KeyRepeat, event -> {
			if (!edits(event)) return;
			keys.down = true;
			if (allowed(onHold, event)) step(event);
			event.preventDefault();
		});
		var release = () -> {
			if (!keys.down) return;
			keys.down = false;
			onRelease?.call();
		};
		node.on(UiEventKind.KeyUp, event -> if (edits(event)) release());
		node.on(UiEventKind.Blur, _ -> release());
		node.on(UiEventKind.FocusLost, _ -> release());
	}

	/** Calls `handler`, if there is one, with `event`, and returns whether it let the event have its effect. */
	static function allowed(handler:Null<Handler<(UiEvent) -> Void>>, event:UiEvent):Bool {
		if (handler == null) return true;
		handler.call(event);
		return !event.defaultPrevented;
	}
}

/** Whether a key that edits a control is down. */
internal class SliderKeys {
	public var down:Bool = false;

	public function new() {}
}
