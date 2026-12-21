package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.gestures.GestureRecognizer;

/** Attaches gesture recognizers (taps, long presses, drags, swipes, pinches) to a child view. */
struct GestureDetector implements View implements Equatable {
	static final SlotKey = haxeon.ui.core.Key("gesture-detector");

	final child:Child;
	final recognizers:Array<GestureRecognizer>;

	/** The box around `child`. */
	public final style:LayoutStyle;

	/**
	 * Shows `child`, feeding its pointer events to `recognizers`. The detector keeps `recognizers` as its own: pass a new
	 * array for new recognizers.
	 */
	public function new(child:View, recognizers:Array<GestureRecognizer>, ?style:LayoutStyle) {
		if (child == null) throw Exception("GestureDetector requires a child view");
		this.child = Child(child);
		this.recognizers = recognizers == null ? [] : recognizers;
		this.style = style ?? LayoutStyle();
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var node = context.createNode(context.rootId("gesture-detector"), LayoutVisualKind.Box, style);
			node.hitTestSelf = false;
			var content = context.buildKeyed(Key("content"), child.view);
			node.add(content);
			var arena = context.gestures;
			node.on(UiEventKind.PointerDown, event -> {
				if (event.button == 0) {
					event.capturePointer();
					arena.pointerDown(content.id, event, recognizers);
				}
			});
			node.on(UiEventKind.PointerMove, event -> {
				arena.pointerMove(event);
			});
			node.on(UiEventKind.PointerUp, event -> {
				arena.pointerUp(event);
			});
			node.on(UiEventKind.PointerCancel, event -> {
				arena.pointerCancel(event.pointerId);
			});
			return node;
		});
	}
}
