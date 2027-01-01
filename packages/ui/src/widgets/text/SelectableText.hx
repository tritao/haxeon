package haxeon.ui.widgets.text;

import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.TextSelectionLogic.SelectionGesture;
import haxeon.ui.widgets.text.TextSelectionLogic.TextHit;
import haxeon.ui.widgets.text.TextSelectionLogic.TextLayoutCache;
import std.reactive.Signal;

/**
 * Lightweight stateful wrapper mounted only when `Text.selectable == true` outside a `SelectionArea`.
 * Keeps non-selectable `Text` completely stateless while giving selectable text per-node selection,
 * hit-testing via `TextLayout`, multi-click word/line selection, drag auto-scroll via
 * `SelectionDragController`, keyboard focus, and clipboard copy (`Ctrl+C` / `Cmd+C`, `Ctrl+A` / `Cmd+A`).
 */
internal struct SelectableText implements Stateful<SelectableTextState> implements Equatable {
	/** Component kind for selectable text mounts. */
	public static final Kind = StyleType("selectable-text");

	/** The `Text` description being rendered as selectable. */
	public final text:Text;

	public function new(text:Text) {
		this.text = text;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):SelectableTextState
		return SelectableTextState(text.value.text);

	public function updateState(state:SelectableTextState):Void
		state.adoptText(text.value.text);

	public function body(context:BuildContext, state:SelectableTextState):ViewRoot {
		// Depend on selection/focus revisions so only this text node rebuilds on selection changes.
		state.version.value;

		final link = text.onLink;
		var node:RenderNode;
		if (link == null) {
			node = text.makeSelectableNode(context, null);
		} else {
			final handler:Handler<(String) -> Void> = link;
			node = text.makeSelectableNode(context, target -> handler.call(target));
		}

		final id = node.id;
		final rawText = text.value.text;
		final total = rawText.codePointCount();
		final baseRuns = node.textRuns;
		final shapingRuns = baseRuns != null && baseRuns.shaping.length > 0 ? baseRuns.shaping : null;

		var selStart = state.selectionStart().clamp(0, total);
		var selEnd = state.selectionEnd().clamp(0, total);
		var hasSelection = selStart < selEnd;

		if (hasSelection) {
			var selColor = state.focused ? context.theme.textSelection : context.theme.textSelectionInactive;
			node.textRuns = TextSelectionLogic.mergeSelectionRuns(baseRuns, selStart, selEnd, selColor);
		}

		node.focusable = true;
		node.cursor = CursorShape.Text;

		var states = state.focused ? AccessibilityState.Focused : AccessibilityState.empty();
		node.semantics = Semantics(AccessibilityRole.Text, text.value.spokenText(), hasSelection ? rawText : null,
			states:, selectionStart: hasSelection ? selStart : -1, selectionEnd: hasSelection ? selEnd : -1);

		function hitTest(x:Float, y:Float, clampToClip:Bool):Null<TextHit> {
			return TextSelectionLogic.hitTestTextNode(node, context.fonts, rawText, shapingRuns,
				state.layoutCache, x, y, clampToClip);
		}

		function extendDrag(x:Float, y:Float):Void {
			var hit = hitTest(x, y, true);
			if (hit == null) return;
			if (state.extendPointerSelection(hit)) state.changed();
		}

		state.drag.configureAdapter(context.animations, () -> !state.disposed && state.dragging, () -> node.resolved,
			(x, y) -> extendDrag(x, y), delta -> TextSelectionLogic.scrollAncestor(node, delta));

		node.onResolved(_ -> state.drag.layoutResolved());

		node.on(UiEventKind.Focus, _ -> {
			if (!state.focused) {
				state.focused = true;
				state.changed();
			}
		});

		var onBlur = (_:UiEvent) -> {
			state.drag.stop();
			state.dragging = false;
			state.pendingLinkDrag = false;
			state.gesture.cancel();
			var dirty = state.focused;
			state.focused = false;
			if (state.clearSelection()) dirty = true;
			if (dirty) state.changed();
		};
		node.on(UiEventKind.Blur, onBlur);
		node.on(UiEventKind.FocusLost, onBlur);

		if (hasSelection) {
			node.onPointerDownOutside(event -> {
				if (event.button == 0) {
					state.drag.stop();
					state.dragging = false;
					state.pendingLinkDrag = false;
					state.gesture.cancel();
					if (state.clearSelection()) state.changed();
				}
			});
		}

		node.on(UiEventKind.PointerDown, event -> {
			if (event.button != 0) return;
			var hit = hitTest(event.x, event.y, false);
			if (hit == null) return;
			var extend = event.modifiers.contains(UiModifier.Shift);
			var fromLink = !event.target.equals(id);

			if (fromLink && !extend) {
				// Defer drag-selection on links until movement exceeds threshold so plain clicks activate links.
				state.gesture.cancel();
				state.dragging = false;
				state.pendingLinkDrag = true;
				state.downX = event.x;
				state.downY = event.y;
				state.downOffset = hit.offset;
				state.downAffinity = hit.position.affinity;
				event.capturePointer();
				return;
			}

			state.pendingLinkDrag = false;
			if (fromLink && extend) context.requestFocus(id);
			event.capturePointer();
			if (extend) state.gesture.cancel();
			var clicks = extend ? 1 : TextSelectionLogic.registerLayoutClick(state.gesture, hit,
				context.gestures.timeSeconds(), event.x, event.y);
			var changed = state.beginPointerSelection(hit, clicks, extend);
			state.dragging = true;
			if (changed) state.changed();
			event.preventDefault();
		});

		node.on(UiEventKind.PointerMove, event -> {
			if (state.pendingLinkDrag) {
				var dx = event.x - state.downX;
				var dy = event.y - state.downY;
				if (dx * dx + dy * dy <= TextSelectionLogic.LinkDragThresholdSq) return;
				state.pendingLinkDrag = false;
				state.dragging = true;
				state.gesture.cancel();
				state.gesture.granularity = 1;
				state.anchor = state.downOffset;
				state.focus = state.downOffset;
				state.anchorAffinity = state.downAffinity;
				state.focusAffinity = state.downAffinity;
				state.gesture.anchor(state.downOffset, state.downOffset);
				context.requestFocus(id);
				extendDrag(event.x, event.y);
				state.drag.update(event.x, event.y);
				event.preventDefault();
				return;
			}
			if (!state.dragging) return;
			state.gesture.cancelIfMoved(event.x, event.y);
			extendDrag(event.x, event.y);
			state.drag.update(event.x, event.y);
		});

		node.on(UiEventKind.PointerUp, event -> {
			if (state.pendingLinkDrag) {
				state.pendingLinkDrag = false;
				return;
			}
			if (!state.dragging) return;
			state.drag.stop();
			state.gesture.complete(event.x, event.y);
			state.dragging = false;
		});

		node.on(UiEventKind.PointerCancel, _ -> {
			state.drag.stop();
			state.pendingLinkDrag = false;
			state.gesture.cancel();
			state.dragging = false;
		});

		node.on(UiEventKind.KeyDown, event -> {
			var command = TextSelectionLogic.isPrimaryCommand(event.modifiers);
			if (command && event.key == UiKey.A) {
				var shown = node.resolved?.shownText ?? rawText;
				var count = shown.codePointCount();
				if (state.selectAll(count)) state.changed();
				event.preventDefault();
			} else if (command && event.key == UiKey.C) {
				if (state.hasSelection()) {
					var shown = node.resolved?.shownText ?? rawText;
					var selected = state.selectedText(shown);
					if (!selected.isEmpty()) context.clipboard.writeText(selected);
					event.preventDefault();
				}
			} else if (event.key == UiKey.Escape && state.hasSelection()) {
				if (state.clearSelection()) state.changed();
				event.preventDefault();
			}
		});

		return node;
	}
}

/** Retained selection, gesture, and cached `TextLayout` state for one mounted selectable `Text`. */
internal class SelectableTextState implements Disposable implements BuildCallbacks {
	/** Bumped whenever selection or focus state changes so the selectable text scope rebuilds. */
	public final version:Signal<Int> = Signal(0);

	var changes:Int = 0;

	public var anchor:Int = 0;
	public var focus:Int = 0;
	public var anchorAffinity:Int = 0;
	public var focusAffinity:Int = 0;
	public var focused:Bool = false;
	public var dragging:Bool = false;
	public var pendingLinkDrag:Bool = false;
	public var downX:Float = 0.0;
	public var downY:Float = 0.0;
	public var downOffset:Int = 0;
	public var downAffinity:Int = 0;
	public var disposed:Bool = false;

	public final gesture:SelectionGesture = SelectionGesture();
	public final drag:SelectionDragController = SelectionDragController();
	public final layoutCache:TextLayoutCache = TextLayoutCache();

	var lastText:String;

	public function new(initialText:String) {
		lastText = initialText ?? "";
	}

	public function changed():Void
		version.value = ++changes;

	/** Resets selection safely when the displayed text changes. Idempotent for `updateState`. */
	public function adoptText(next:String):Void {
		var value = next ?? "";
		if (value == lastText) return;
		lastText = value;
		anchor = 0;
		focus = 0;
		anchorAffinity = 0;
		focusAffinity = 0;
		dragging = false;
		pendingLinkDrag = false;
		gesture.cancel();
		drag.stop();
	}

	public inline function selectionStart():Int
		return anchor < focus ? anchor : focus;

	public inline function selectionEnd():Int
		return anchor < focus ? focus : anchor;

	public inline function hasSelection():Bool
		return anchor != focus;

	public function clearSelection():Bool {
		if (anchor == 0 && focus == 0 && anchorAffinity == 0 && focusAffinity == 0) return false;
		var hadSelection = anchor != focus;
		anchor = 0;
		focus = 0;
		anchorAffinity = 0;
		focusAffinity = 0;
		return hadSelection;
	}

	public function selectAll(count:Int):Bool {
		var end = count < 0 ? 0 : count;
		if (anchor == 0 && focus == end) return false;
		anchor = 0;
		focus = end;
		anchorAffinity = 0;
		focusAffinity = 0;
		return true;
	}

	public function selectedText(text:String):String {
		if (text == null || text.isEmpty() || !hasSelection()) return "";
		var count = text.codePointCount();
		var start = selectionStart().clamp(0, count);
		var end = selectionEnd().clamp(0, count);
		if (start >= end) return "";
		return TextSelectionLogic.sliceCodePoints(text, start, end);
	}

	public function beginPointerSelection(hit:TextHit, clicks:Int, extend:Bool):Bool {
		var next = TextSelectionLogic.beginSelection(gesture, hit, clicks, extend, anchor, anchorAffinity);
		var changed = next.anchor != anchor || next.focus != focus
			|| next.anchorAffinity != anchorAffinity || next.focusAffinity != focusAffinity;
		anchor = next.anchor;
		focus = next.focus;
		anchorAffinity = next.anchorAffinity;
		focusAffinity = next.focusAffinity;
		return changed;
	}

	public function extendPointerSelection(hit:TextHit):Bool {
		var next = TextSelectionLogic.extendSelection(gesture, hit, anchor, anchorAffinity);
		if (next.anchor == anchor && next.focus == focus
			&& next.anchorAffinity == anchorAffinity && next.focusAffinity == focusAffinity) {
			return false;
		}
		anchor = next.anchor;
		focus = next.focus;
		anchorAffinity = next.anchorAffinity;
		focusAffinity = next.focusAffinity;
		return true;
	}

	public function releaseBuild():Void {
		drag.releaseBuild();
		dragging = false;
		pendingLinkDrag = false;
	}

	public function dispose():Void {
		drag.dispose();
		layoutCache.dispose();
		disposed = true;
	}
}
