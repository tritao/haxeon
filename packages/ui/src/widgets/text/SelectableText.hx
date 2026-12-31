package haxeon.ui.widgets.text;

import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextStyle.TextDecorationLine;
import haxeon.ui.TextStyle.TextPaint;
import haxeon.ui.TextStyle.TextPaintRun;
import haxeon.ui.TextStyle.TextShapingRun;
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
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.TextEditorState.SelectionGesture;
import std.reactive.Signal;

/**
 * Lightweight stateful wrapper mounted only when `Text.selectable == true`.
 * Keeps non-selectable `Text` completely stateless while giving selectable text per-node selection,
 * hit-testing via `TextLayout`, multi-click word/line selection, drag auto-scroll via
 * `SelectionDragController`, keyboard focus, and clipboard copy (`Ctrl+C` / `Cmd+C`, `Ctrl+A` / `Cmd+A`).
 */
internal struct SelectableText implements Stateful<SelectableTextState> implements Equatable {
	/** Component kind for selectable text mounts. */
	public static final Kind = StyleType("selectable-text");

	/** Minimum pointer movement squared (4px) before a press over a link becomes a drag-selection. */
	static inline final LinkDragThresholdSq:Float = 16.0;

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
			node.textRuns = SelectableTextState.mergeSelectionRuns(baseRuns, selStart, selEnd, selColor);
		}

		node.focusable = true;
		node.cursor = CursorShape.Text;

		var states = state.focused ? AccessibilityState.Focused : AccessibilityState.empty();
		node.semantics = Semantics(AccessibilityRole.Text, text.value.spokenText(), states:,
			selectionStart: hasSelection ? selStart : -1,
			selectionEnd: hasSelection ? selEnd : -1);

		function hitTest(x:Float, y:Float, clampToClip:Bool):Null<TextHit> {
			var geometry = node.resolved;
			var fonts = context.fonts;
			if (geometry == null || fonts == null || fonts.isDisposed()) return null;
			var shown = geometry.shownText ?? rawText;
			var count = shown.codePointCount();
			if (count == 0) return TextHit(TextPosition(0, 0), 0, null, 0);
			if (!geometry.canMapViewport()) return null;

			var nodeStyle = node.style;
			var padding = nodeStyle.padding;
			var innerWidth = (geometry.width - padding.left - padding.right).max(0.0);
			var innerHeight = (geometry.height - padding.top - padding.bottom).max(0.0);
			var layoutWidth = innerWidth > 0.0 ? innerWidth : 1.0;

			// If truncated (`geometry.shownText != null`), fall back to plain shaping for the cut text.
			var activeShaping = geometry.shownText == null ? shapingRuns : null;
			var layout = state.ensureLayout(fonts, shown, layoutWidth, node.textStyle, node.paragraphStyle,
				activeShaping);

			var originX = padding.left;
			var originY = padding.top;
			var measuredHeight = layout.measure().height;
			var freeHeight = (innerHeight - measuredHeight).max(0.0);
			if (freeHeight > 0.0) {
				if (nodeStyle.direction == LayoutDirection.LeftToRight) {
					switch nodeStyle.childAlignY {
						case LayoutAlignmentY.Center: originY += freeHeight * 0.5;
						case LayoutAlignmentY.End: originY += freeHeight;
						default:
					}
				} else {
					switch nodeStyle.childDistribution {
						case LayoutDistribution.Center: originY += freeHeight * 0.5;
						case LayoutDistribution.End: originY += freeHeight;
						default:
					}
				}
			}

			var sampleY = y;
			if (clampToClip) {
				var clip = geometry.clipBounds;
				if (clip.height > 0.0) sampleY = clip.y.max((clip.y + clip.height).min(y));
			}
			var localX = geometry.viewportToLocalX(x, sampleY) - originX;
			var localY = geometry.viewportToLocalY(x, sampleY) - originY;
			var position = layout.hitTest(localX, localY);
			var offset = layout.offsetFromPosition(position).clamp(0, count);
			return TextHit(position, offset, layout, count);
		}

		function extendDrag(x:Float, y:Float):Void {
			var hit = hitTest(x, y, true);
			if (hit == null) return;
			if (state.extendPointerSelection(hit)) state.changed();
		}

		state.drag.configureAdapter(context.animations, () -> !state.disposed && state.dragging, () -> node.resolved,
			(x, y) -> extendDrag(x, y), delta -> scrollAncestor(node, delta));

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
			var clicks = extend ? 1 : state.registerPointerClick(hit, context.gestures.timeSeconds(), event.x, event.y);
			var changed = state.beginPointerSelection(hit, clicks, extend);
			state.dragging = true;
			if (changed) state.changed();
			event.preventDefault();
		});

		node.on(UiEventKind.PointerMove, event -> {
			if (state.pendingLinkDrag) {
				var dx = event.x - state.downX;
				var dy = event.y - state.downY;
				if (dx * dx + dy * dy <= LinkDragThresholdSq) return;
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
			var command = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
			var noExtraMods = !event.modifiers.contains(UiModifier.Shift) && !event.modifiers.contains(UiModifier.Alt);
			if (command && noExtraMods && event.key == UiKey.A) {
				var shown = node.resolved?.shownText ?? rawText;
				var count = shown.codePointCount();
				if (state.selectAll(count)) state.changed();
				event.preventDefault();
			} else if (command && noExtraMods && event.key == UiKey.C) {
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

	static function scrollAncestor(node:RenderNode, delta:Float):Bool {
		var current = node.parent;
		while (current != null) {
			var controller = current.scroll as? ScrollController;
			if (controller != null && controller.maxScrollY > 0.0) {
				return controller.jumpTo(controller.offsetX, controller.offsetY + delta);
			}
			current = current.parent;
		}
		return false;
	}
}

private class TextHit {
	public function new(public final position:TextPosition, public final offset:Int,
			public final layout:Null<TextLayout>, public final count:Int) {}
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

	var lastText:String;
	var layout:Null<TextLayout> = null;
	var layoutFonts:Null<FontCollection> = null;
	var layoutUsesRuns:Bool = false;
	var layoutText:String = "";
	var layoutWidth:Float = 0.0;
	var layoutStyle:Null<TextStyle> = null;
	var layoutParagraph:Null<ParagraphStyle> = null;
	var layoutShaping:Null<Array<TextShapingRun>> = null;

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
		return sliceCodePoints(text, start, end);
	}

	static function sliceCodePoints(value:String, start:Int, end:Int):String {
		if (start >= end) return "";
		var s = start < 0 ? 0 : start;
		var stop = value.endIndex();
		var startIdx = stop;
		var endIdx = stop;
		var current = 0;
		for (index in value.indices()) {
			if (current == s) startIdx = index;
			if (current == end) {
				endIdx = index;
				break;
			}
			current++;
		}
		return startIdx == endIdx ? "" : value.slice(startIdx, endIdx);
	}

	public function registerPointerClick(hit:TextHit, timestamp:Float, x:Float, y:Float):Int {
		var layout = hit.layout;
		if (layout == null || hit.count == 0) {
			gesture.cancel();
			return 1;
		}
		var word = layout.wordRange(hit.position);
		return gesture.register(word[0] + ":" + word[1], timestamp, x, y);
	}

	public function beginPointerSelection(hit:TextHit, clicks:Int, extend:Bool):Bool {
		gesture.granularity = extend ? 1 : clicks;
		var nextAnchor = anchor;
		var nextFocus = focus;
		var nextAnchorAffinity = anchorAffinity;
		var nextFocusAffinity = focusAffinity;
		var layout = hit.layout;

		if (gesture.granularity == 2 && layout != null && hit.count > 0) {
			var word = layout.wordRange(hit.position);
			nextAnchor = word[0].clamp(0, hit.count);
			nextFocus = word[1].clamp(0, hit.count);
			nextAnchorAffinity = 0;
			nextFocusAffinity = 0;
		} else if (gesture.granularity == 3 && layout != null && hit.count > 0) {
			var line = layout.lineRangeAt(hit.offset);
			nextAnchor = line.start.clamp(0, hit.count);
			nextFocus = line.end.clamp(0, hit.count);
			nextAnchorAffinity = 0;
			nextFocusAffinity = 0;
		} else if (extend) {
			nextAnchor = anchor.clamp(0, hit.count);
			nextFocus = hit.offset;
			nextFocusAffinity = hit.position.affinity;
		} else {
			nextAnchor = hit.offset;
			nextFocus = hit.offset;
			nextAnchorAffinity = hit.position.affinity;
			nextFocusAffinity = hit.position.affinity;
		}

		var changed = nextAnchor != anchor || nextFocus != focus || nextAnchorAffinity != anchorAffinity
			|| nextFocusAffinity != focusAffinity;
		anchor = nextAnchor;
		focus = nextFocus;
		anchorAffinity = nextAnchorAffinity;
		focusAffinity = nextFocusAffinity;
		gesture.anchor(selectionStart(), selectionEnd());
		return changed;
	}

	public function extendPointerSelection(hit:TextHit):Bool {
		var nextAnchor = anchor;
		var nextFocus = focus;
		var nextAnchorAffinity = anchorAffinity;
		var nextFocusAffinity = focusAffinity;
		var layout = hit.layout;

		if (gesture.granularity == 2 && layout != null && hit.count > 0) {
			var word = layout.wordRange(hit.position);
			var range = gesture.extend(word[0].clamp(0, hit.count), word[1].clamp(0, hit.count));
			nextAnchor = range.anchor;
			nextFocus = range.focus;
			nextAnchorAffinity = 0;
			nextFocusAffinity = 0;
		} else if (gesture.granularity == 3 && layout != null && hit.count > 0) {
			var line = layout.lineRangeAt(hit.offset);
			var range = gesture.extend(line.start.clamp(0, hit.count), line.end.clamp(0, hit.count));
			nextAnchor = range.anchor;
			nextFocus = range.focus;
			nextAnchorAffinity = 0;
			nextFocusAffinity = 0;
		} else {
			nextAnchor = anchor.clamp(0, hit.count);
			nextFocus = hit.offset;
			nextFocusAffinity = hit.position.affinity;
		}

		if (nextAnchor == anchor && nextFocus == focus && nextAnchorAffinity == anchorAffinity
			&& nextFocusAffinity == focusAffinity) {
			return false;
		}
		anchor = nextAnchor;
		focus = nextFocus;
		anchorAffinity = nextAnchorAffinity;
		focusAffinity = nextFocusAffinity;
		return true;
	}

	public function ensureLayout(fonts:FontCollection, text:String, width:Float, textStyle:TextStyle,
			paragraph:ParagraphStyle, shaping:Null<Array<TextShapingRun>>):TextLayout {
		var usesRuns = shaping != null && shaping.length > 0;
		var current = layout;
		if (current != null && (layoutFonts != fonts || layoutUsesRuns != usesRuns)) {
			current.dispose();
			current = null;
			layout = null;
		}
		if (current == null) {
			var made = usesRuns && shaping != null
				? TextLayout.createRuns(fonts, text, width, shaping, paragraph)
				: TextLayout.create(fonts, text, width, textStyle, paragraph);
			layout = made;
			layoutFonts = fonts;
			layoutUsesRuns = usesRuns;
			layoutText = text;
			layoutWidth = width;
			layoutStyle = textStyle;
			layoutParagraph = paragraph;
			layoutShaping = shaping?.copy();
			return made;
		}
		var needsUpdate = layoutText != text || layoutWidth != width || layoutParagraph != paragraph
			|| (!usesRuns && layoutStyle != textStyle)
			|| (usesRuns && !sameShapingRuns(layoutShaping, shaping));
		if (needsUpdate) {
			if (usesRuns && shaping != null) current.updateRuns(text, width, shaping, paragraph);
			else current.update(text, width, textStyle, paragraph);
			layoutText = text;
			layoutWidth = width;
			layoutStyle = textStyle;
			layoutParagraph = paragraph;
			layoutShaping = shaping?.copy();
		}
		return current;
	}

	static function sameShapingRuns(left:Null<Array<TextShapingRun>>, right:Null<Array<TextShapingRun>>):Bool {
		if (left == right) return true;
		if (left == null || right == null || left.length != right.length) return false;
		for (index in 0...left.length) {
			if (!left[index].same(right[index])) return false;
		}
		return true;
	}

	/**
	 * Merges a `[selStart, selEnd)` selection mark highlight into existing `TextRuns` without changing shaping runs
	 * or losing existing span colors, decorations, or marks.
	 */
	public static function mergeSelectionRuns(base:Null<TextRuns>, selStart:Int, selEnd:Int,
			selColor:Color):Null<TextRuns> {
		if (selStart >= selEnd) return base;
		var shaping = base == null || base.shaping.length == 0 ? null : base.shaping;
		var selPaint = TextPaint(null, TextDecorationLine.None, null, selColor);
		var existing = base?.paint;
		if (existing == null || existing.length == 0) {
			return TextRuns(shaping, [TextPaintRun(selStart, selEnd, selPaint)]);
		}
		var merged:Array<TextPaintRun> = [];
		var cursor = selStart;
		for (run in existing) {
			if (run.end <= selStart || run.start >= selEnd) {
				if (run.start >= selEnd && cursor < selEnd) {
					merged.push(TextPaintRun(cursor, selEnd, selPaint));
					cursor = selEnd;
				}
				merged.push(run);
				continue;
			}
			if (run.start < selStart) {
				merged.push(run.withRange(run.start, selStart));
			}
			var overlapStart = run.start.max(selStart);
			if (cursor < overlapStart) {
				merged.push(TextPaintRun(cursor, overlapStart, selPaint));
			}
			var overlapEnd = run.end.min(selEnd);
			if (overlapStart < overlapEnd) {
				var existingMark = run.paint.mark;
				var mark = existingMark == null ? selColor : selColor.compositeOver(existingMark);
				merged.push(TextPaintRun(overlapStart, overlapEnd,
					TextPaint(run.paint.color, run.paint.decoration, run.paint.decorationColor, mark)));
				cursor = overlapEnd;
			}
			if (run.end > selEnd) {
				merged.push(run.withRange(selEnd, run.end));
			}
		}
		if (cursor < selEnd) {
			merged.push(TextPaintRun(cursor, selEnd, selPaint));
		}
		return TextRuns(shaping, merged);
	}

	public function releaseBuild():Void {
		drag.releaseBuild();
		dragging = false;
		pendingLinkDrag = false;
	}

	public function dispose():Void {
		drag.dispose();
		var current = layout;
		if (current != null) {
			current.dispose();
			layout = null;
		}
		layoutFonts = null;
		layoutShaping = null;
		disposed = true;
	}
}
