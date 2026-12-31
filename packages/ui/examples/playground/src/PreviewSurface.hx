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
		final frame = state.previewFrame;
		if (frame == null)
			throw Exception("The preview surface needs a frame");
		final modifier = RootModifier();
		modifier.focusable = true;
		modifier.hitTestSelf = true;
		modifier.cursor = state.previewCursor;
		modifier.on(UiEventKind.PointerDown, event -> {
			event.capturePointer();
			state.sendPreviewPointer(PreviewPointer.Down, event);
			event.stopPropagation();
		});
		modifier.on(UiEventKind.PointerUp, event -> {
			state.sendPreviewPointer(PreviewPointer.Up, event);
			event.releasePointer();
			event.stopPropagation();
		});
		modifier.on(UiEventKind.PointerCancel, event -> state.sendPreviewPointer(PreviewPointer.Up, event));
		modifier.on(UiEventKind.PointerMove, event -> state.sendPreviewPointer(PreviewPointer.Move, event));
		modifier.on(UiEventKind.HoverEnter, event -> state.sendPreviewPointer(PreviewPointer.Enter, event));
		modifier.on(UiEventKind.HoverLeave, event -> state.sendPreviewPointer(PreviewPointer.Leave, event));
		modifier.on(UiEventKind.Scroll, event -> {
			state.sendPreviewWheel(event);
			event.stopPropagation();
		});
		modifier.on(UiEventKind.Focus, _ -> state.setPreviewFocus(true));
		modifier.on(UiEventKind.Blur, _ -> state.setPreviewFocus(false));
		modifier.on(UiEventKind.FocusLost, _ -> state.setPreviewFocus(false));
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
