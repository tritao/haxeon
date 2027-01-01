import PlaygroundPreview.PreviewPointer;
import PlaygroundState;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.ImageView;

/** The running program's latest frame, drawn in the canvas; pointer and focus input over it goes to its worker. */
class PreviewSurface implements View {
	final app:PlaygroundState;

	public function new(app:PlaygroundState)
		this.app = app;

	public function build(context:BuildContext):ViewRoot {
		final state = app;
		final frame = state.preview.frame;
		if (frame == null)
			throw Exception("The preview surface needs a frame");
		state.preview.surfaceBuilt = true;
		final modifier = RootModifier();
		modifier.focusable = true;
		modifier.hitTestSelf = true;
		modifier.cursor = state.preview.cursor;
		modifier.on(UiEventKind.PointerDown, event -> {
			event.capturePointer();
			state.preview.sendPointer(PreviewPointer.Down, event);
			event.stopPropagation();
		});
		modifier.on(UiEventKind.PointerUp, event -> {
			state.preview.sendPointer(PreviewPointer.Up, event);
			event.releasePointer();
			event.stopPropagation();
		});
		modifier.on(UiEventKind.PointerCancel, event -> state.preview.sendPointer(PreviewPointer.Up, event));
		modifier.on(UiEventKind.PointerMove, event -> state.preview.sendPointer(PreviewPointer.Move, event));
		modifier.on(UiEventKind.HoverEnter, event -> state.preview.sendPointer(PreviewPointer.Enter, event));
		modifier.on(UiEventKind.HoverLeave, event -> state.preview.sendPointer(PreviewPointer.Leave, event));
		modifier.on(UiEventKind.Scroll, event -> {
			state.preview.sendWheel(event);
			event.stopPropagation();
		});
		modifier.on(UiEventKind.Focus, _ -> state.preview.setFocus(true));
		modifier.on(UiEventKind.Blur, _ -> state.preview.setFocus(false));
		modifier.on(UiEventKind.FocusLost, _ -> state.preview.setFocus(false));
		// The page forwards the keys themselves. Plain ones stop here; shortcuts still reach the playground.
		modifier.on(UiEventKind.KeyDown, keepKey);
		modifier.on(UiEventKind.KeyRepeat, keepKey);
		return context.build(ImageView(frame, "Running UI program", LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		}), modifier);
	}

	static function keepKey(event:UiEvent):Void {
		if (event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super))
			return;
		event.preventDefault();
		event.stopPropagation();
	}
}
