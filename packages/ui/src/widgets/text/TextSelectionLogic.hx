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
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.widgets.scroll.ScrollController;

/** Shared pointer multi-click (single/word/line) gesture policy; adapters own text boundaries and storage. */
internal class SelectionGesture {
	public var granularity:Int = 1;
	var key = "";
	var time = -1.0;
	var x = 0.0;
	var y = 0.0;
	var count = 0;
	var armed = false;
	var pending = false;
	var first = 0;
	var last = 0;

	public var anchorFirst:Int {
		inline get return first;
	}

	public var anchorLast:Int {
		inline get return last;
	}

	public function new() {}

	static function finite(value:Float):Bool
		return value == value && value - value == 0;

	public function register(key:String, timestamp:Float, x:Float, y:Float):Int {
		if (!finite(timestamp) || !finite(x) || !finite(y)) {
			cancel();
			return 1;
		}
		var dx = x - this.x, dy = y - this.y;
		var same = armed && key == this.key && time >= 0 && timestamp >= time && timestamp - time <= 0.5
			&& dx * dx + dy * dy <= 36;
		count = same ? (count >= 3 ? 1 : count + 1) : 1;
		this.key = key;
		time = timestamp;
		this.x = x;
		this.y = y;
		armed = false;
		pending = true;
		return count;
	}

	public function complete(x:Float, y:Float):Void {
		if (!pending || !finite(x) || !finite(y) || moved(x, y)) {
			cancel();
			return;
		}
		pending = false;
		armed = true;
	}

	function moved(x:Float, y:Float):Bool {
		var dx = x - this.x, dy = y - this.y;
		return dx * dx + dy * dy > 36;
	}

	public function cancelIfMoved(x:Float, y:Float):Void {
		if (pending && moved(x, y)) cancel();
	}

	public function cancel():Void {
		time = -1;
		key = "";
		count = 0;
		armed = false;
		pending = false;
	}

	public function anchor(first:Int, last:Int):Void {
		this.first = first;
		this.last = last;
	}

	public function extend(first:Int, last:Int):{anchor:Int, focus:Int} return first < this.first ? {
		anchor: this.last,
		focus: first
	} : {
		anchor: this.first,
		focus: last
	};
}

/** Resolved anchor/focus offsets and affinities for a single text node selection update. */
internal struct SelectionSpan {
	public final anchor:Int;
	public final focus:Int;
	public final anchorAffinity:Int;
	public final focusAffinity:Int;
}

/** Result of hit-testing a laid-out `Text` render node via `TextLayout`. */
internal class TextHit {
	public function new(public final position:TextPosition, public final offset:Int,
			public final layout:Null<TextLayout>, public final count:Int) {}
}

/** Retained `TextLayout` cache shared by `SelectableText` and `SelectionArea` text participants. */
internal class TextLayoutCache implements Disposable {
	var layout:Null<TextLayout> = null;
	var layoutFonts:Null<FontCollection> = null;
	var layoutUsesRuns:Bool = false;
	var layoutText:String = "";
	var layoutWidth:Float = 0.0;
	var layoutStyle:Null<TextStyle> = null;
	var layoutParagraph:Null<ParagraphStyle> = null;
	var layoutShaping:Null<Array<TextShapingRun>> = null;

	public function new() {}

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

	public function dispose():Void {
		var current = layout;
		if (current != null) {
			current.dispose();
			layout = null;
		}
		layoutFonts = null;
		layoutShaping = null;
	}
}

/** Shared text selection utilities used across `SelectableText`, `SelectionArea`, `TextInput`, and `TextField`. */
internal class TextSelectionLogic {
	/** Minimum pointer movement squared (4px) before a press over a link becomes a drag-selection. */
	public static inline final LinkDragThresholdSq:Float = 16.0;

	/** Returns the substring of `value` spanning code point indices `[start, end)`. */
	public static function sliceCodePoints(value:String, start:Int, end:Int):String {
		if (value == null || start >= end) return "";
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

	/** Scrolls the nearest vertically scrollable ancestor of `node` by `delta` logical pixels. */
	public static function scrollAncestor(node:RenderNode, delta:Float):Bool {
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

	/** True when `Ctrl` or `Super`/`Cmd` is held without `Shift` or `Alt`. */
	public static inline function isPrimaryCommand(modifiers:UiModifier):Bool {
		return (modifiers.contains(UiModifier.Control) || modifiers.contains(UiModifier.Super))
			&& !modifiers.contains(UiModifier.Shift)
			&& !modifiers.contains(UiModifier.Alt);
	}

	/**
	 * Hit-tests a laid-out `Text` render node at viewport coordinates `(x, y)` using `cache`.
	 * Returns null when layout geometry or fonts are unavailable.
	 */
	public static function hitTestTextNode(node:RenderNode, fonts:Null<FontCollection>, rawText:String,
			shapingRuns:Null<Array<TextShapingRun>>, cache:TextLayoutCache, x:Float, y:Float,
			clampToClip:Bool):Null<TextHit> {
		var geometry = node.resolved;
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
		var layout = cache.ensureLayout(fonts, shown, layoutWidth, node.textStyle, node.paragraphStyle,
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

	/** Registers a click on a laid-out `TextHit` and returns click count (1 = single, 2 = word, 3 = line). */
	public static function registerLayoutClick(gesture:SelectionGesture, hit:TextHit, timestamp:Float,
			x:Float, y:Float, ?scopePrefix:String):Int {
		var layout = hit.layout;
		if (layout == null || hit.count == 0) {
			gesture.cancel();
			return 1;
		}
		var word = layout.wordRange(hit.position);
		var prefix = scopePrefix ?? "";
		return gesture.register(prefix + word[0] + ":" + word[1], timestamp, x, y);
	}

	/** Computes the anchor/focus span for pointer down at `hit` with click granularity `clicks`. */
	public static function beginSelection(gesture:SelectionGesture, hit:TextHit, clicks:Int, extend:Bool,
			currentAnchor:Int, currentAnchorAffinity:Int):SelectionSpan {
		gesture.granularity = extend ? 1 : clicks;
		var layout = hit.layout;
		var nextAnchor:Int;
		var nextFocus:Int;
		var nextAnchorAffinity:Int;
		var nextFocusAffinity:Int;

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
			nextAnchor = currentAnchor.clamp(0, hit.count);
			nextFocus = hit.offset;
			nextAnchorAffinity = currentAnchorAffinity;
			nextFocusAffinity = hit.position.affinity;
		} else {
			nextAnchor = hit.offset;
			nextFocus = hit.offset;
			nextAnchorAffinity = hit.position.affinity;
			nextFocusAffinity = hit.position.affinity;
		}

		var start = nextAnchor < nextFocus ? nextAnchor : nextFocus;
		var end = nextAnchor < nextFocus ? nextFocus : nextAnchor;
		gesture.anchor(start, end);
		return SelectionSpan(nextAnchor, nextFocus, nextAnchorAffinity, nextFocusAffinity);
	}

	/** Computes the updated anchor/focus span while dragging to `hit` under `gesture`'s granularity. */
	public static function extendSelection(gesture:SelectionGesture, hit:TextHit, currentAnchor:Int,
			currentAnchorAffinity:Int):SelectionSpan {
		var layout = hit.layout;
		if (gesture.granularity == 2 && layout != null && hit.count > 0) {
			var word = layout.wordRange(hit.position);
			var range = gesture.extend(word[0].clamp(0, hit.count), word[1].clamp(0, hit.count));
			return SelectionSpan(range.anchor, range.focus, 0, 0);
		}
		if (gesture.granularity == 3 && layout != null && hit.count > 0) {
			var line = layout.lineRangeAt(hit.offset);
			var range = gesture.extend(line.start.clamp(0, hit.count), line.end.clamp(0, hit.count));
			return SelectionSpan(range.anchor, range.focus, 0, 0);
		}
		return SelectionSpan(currentAnchor.clamp(0, hit.count), hit.offset, currentAnchorAffinity,
			hit.position.affinity);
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
}
