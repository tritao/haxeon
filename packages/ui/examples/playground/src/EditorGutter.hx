import LspModels.DiagnosticLevel;
import LspModels.LspDiagnostic;
import LspModels.LspFoldingRange;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutContent.LayoutMeasureResult;
import haxeon.ui.LayoutContent.LayoutMeasuredContent;
import haxeon.ui.LayoutContent.LayoutRenderableContent;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextStyle.TextAlignment;
import haxeon.ui.TextStyle.TextPaint;
import haxeon.ui.TextStyle.TextPaintRun;
import haxeon.ui.TextStyle.TextWrap;
import std.text.StringBuilder;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;
import haxeon.ui.widgets.text.TextEditorLayout;

/**
 * Retained line-number gutter + diagnostic dot lane synced to `TextField.onLayoutResolved`.
 * Adapted cleanly from Exosuit's `EditorGutter` + `GutterGeometry` in strict Haxeon.
 */
class EditorGutter implements Stateful<EditorGutterState> {
	public static final Kind = StyleType("playground-editor-gutter");
	static inline final DOT_LANE_WIDTH = 14.0;
	static inline final FOLD_LANE_WIDTH = 14.0;

	final lineCount:Int;
	final activeLine:Int;
	final fontSize:Float;
	final foreground:Color;
	final activeForeground:Color;
	final background:Color;
	final errorColor:Color;
	final warningColor:Color;
	final diagnostics:Array<LspDiagnostic>;
	final diagnosticsRevision:Int;
	final foldingRanges:Array<LspFoldingRange>;
	final foldingRevision:Int;
	final collapsedFolds:Array<TextFoldRange>;
	final collapsedFoldsRevision:Int;
	final onToggleFold:Null<LspFoldingRange->Void>;

	var labels:Null<GutterLabels> = null;
	var node:Null<RenderNode> = null;

	public function new(lineCount:Int, activeLine:Int, fontSize:Float, foreground:Color,
			activeForeground:Color, background:Color, errorColor:Color, warningColor:Color,
			diagnostics:Array<LspDiagnostic>, diagnosticsRevision:Int,
			?foldingRanges:Array<LspFoldingRange>, foldingRevision:Int = -1,
			?collapsedFolds:Array<TextFoldRange>, collapsedFoldsRevision:Int = 0,
			?onToggleFold:LspFoldingRange->Void) {
		this.lineCount = lineCount;
		this.activeLine = activeLine;
		this.fontSize = fontSize;
		this.foreground = foreground;
		this.activeForeground = activeForeground;
		this.background = background;
		this.errorColor = errorColor;
		this.warningColor = warningColor;
		this.diagnostics = diagnostics;
		this.diagnosticsRevision = diagnosticsRevision;
		this.foldingRanges = foldingRanges ?? [];
		this.foldingRevision = foldingRevision;
		this.collapsedFolds = collapsedFolds ?? [];
		this.collapsedFoldsRevision = collapsedFoldsRevision;
		this.onToggleFold = onToggleFold;
	}

	/** Geometry callback wired to `TextField.onLayoutResolved`: aligns gutter rows with the editor's scroll transform. */
	public function resolveTextLayout(layout:TextEditorLayout, geometry:ResolvedLayoutItem):Void {
		final currentLabels = labels;
		final built = node;
		if (currentLabels == null || built == null)
			return;
		final rail = built.resolved;
		if (rail == null)
			return;
		final origin = geometry.localToViewport(Point(0.0, 0.0));
		final local = rail.tryViewportToLocal(origin);
		currentLabels.resolve(layout, local == null ? 0.0 : local.y);
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):EditorGutterState {
		final fonts = context.fonts;
		if (fonts == null || fonts.isDisposed())
			throw Exception("EditorGutter requires a live FontCollection");
		return EditorGutterState(fonts);
	}

	public function body(context:BuildContext, state:EditorGutterState):ViewRoot {
		final retained = state.labels;
		labels = retained;
		retained.update(lineCount, activeLine, fontSize, foreground, activeForeground,
			errorColor, warningColor, diagnostics, diagnosticsRevision, foldingRanges, foldingRevision,
			collapsedFolds, collapsedFoldsRevision);

		final totalWidth = DOT_LANE_WIDTH + retained.railWidth() + FOLD_LANE_WIDTH;
		final style = LayoutStyle {
			width = LayoutAxis.fixed(totalWidth),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			clipVertical = true,
			background = background
		};
		final built = context.createNode(context.rootId("playground-gutter"), LayoutVisualKind.Box, style);
		built.styleId = 'gutter:$diagnosticsRevision:$foldingRevision:$collapsedFoldsRevision';
		built.hitTestSelf = onToggleFold != null;
		final toggle = onToggleFold;
		if (toggle != null) {
			final cb:LspFoldingRange->Void = toggle;
			built.on(UiEventKind.PointerDown, event -> {
				if (event.button != 0)
					return;
				final rail = built.resolved;
				if (rail == null)
					return;
				final local = rail.tryViewportToLocal(Point(event.x, event.y));
				if (local == null)
					return;
				final range = retained.foldRangeAtPointer(local.x, local.y);
				if (range != null) {
					cb(range);
					event.preventDefault();
					event.stopPropagation();
				}
			});
		}
		node = built;

		final contentStyle = LayoutStyle {
			width = LayoutAxis.fixed(totalWidth),
			height = LayoutAxis.grow(),
			clipVertical = true
		};
		final customNode = context.createNode(context.id("playground-gutter-labels"), LayoutVisualKind.Custom,
			contentStyle);
		customNode.hitTestSelf = false;
		customNode.intrinsicContent = retained.content;
		built.add(customNode);
		return built;
	}
}

class EditorGutterState implements Disposable {
	public final labels:GutterLabels;

	public function new(fonts:FontCollection) {
		labels = GutterLabels(fonts);
	}

	public function dispose():Void {
		labels.dispose();
	}
}

private class GutterRunSlot {
	public final layout:TextLayout;
	public var text:String = "";
	public var lineHeight:Float = -1.0;
	public var fontSize:Float = -1.0;
	public var baseline:Float = 0.0;
	public var activeStart:Int = -1;
	public var activeEnd:Int = -1;
	public var colorInitialized:Bool = false;

	public function new(layout:TextLayout) {
		this.layout = layout;
	}
}

class GutterLabels implements Disposable {
	static inline final DOT_LANE_WIDTH = 14.0;
	static inline final FOLD_LANE_WIDTH = 14.0;
	public final content:LayoutRenderableContent;

	final fonts:FontCollection;
	final measureLayout:TextLayout;
	final measurement:LayoutMeasuredContent;
	final slots:Array<GutterRunSlot> = [];

	var editorLayout:Null<TextEditorLayout> = null;
	var originY:Float = 0.0;
	var count:Int = -1;
	var digits:Int = 2;
	var numWidth:Float = 24.0;
	var fontSize:Float = 14.0;
	var activeLine:Int = 0;
	var foreground:Color = Color.rgba(0.5, 0.5, 0.5, 1.0);
	var activeForeground:Color = Color.rgba(0.9, 0.9, 0.9, 1.0);
	var errorColor:Color = Color.rgba(0.95, 0.35, 0.38, 1.0);
	var warningColor:Color = Color.rgba(0.95, 0.72, 0.25, 1.0);
	var lineSeverity:Map<Int, DiagnosticLevel> = [];
	var diagnosticsRevision:Int = -1;
	var foldingRanges:Array<LspFoldingRange> = [];
	var foldByStartLine:Map<Int, LspFoldingRange> = [];
	var foldingRevision:Int = -1;
	var collapsedStartLines:Map<Int, Bool> = [];
	var collapsedFoldsRevision:Int = -1;

	public function new(fonts:FontCollection) {
		this.fonts = fonts;
		measureLayout = TextLayout.create(fonts, "99", 1.0,
			TextStyle(fontSize, FontFamily.Monospace), ParagraphStyle(TextWrap.None));
		measurement = LayoutMeasuredContent(_ -> LayoutMeasureResult(DOT_LANE_WIDTH + railWidth() + FOLD_LANE_WIDTH,
			1.0));
		content = LayoutRenderableContent(measurement, (canvas, geometry) -> {
			final editor = editorLayout;
			if (editor == null || editor.paragraphCount <= 0)
				return;
			final visible = geometry.visibleLocalBounds();
			final totalLines = editor.paragraphCount;
			var first = (editor.paragraphIndexAtY(visible.y - originY) - 1).max(0);
			if (editor.isLineHidden(first))
				first = editor.nextVisibleLine(first, -1);
			final maxDrawY = visible.y + visible.height + fontSize * 2.0;

			// Collect visible logical lines and their Y offsets in viewport order, skipping folded blocks.
			final visibleLines:Array<Int> = [];
			final lineYs:Array<Float> = [];
			var cursorLine = first;
			var guard = 0;
			while (cursorLine < totalLines && guard < 512) {
				guard++;
				if (!editor.isLineHidden(cursorLine)) {
					final caretY = editor.paragraphCaret(cursorLine).y;
					final lineY = originY + caretY;
					if (lineY > maxDrawY)
						break;
					visibleLines.push(cursorLine);
					lineYs.push(caretY);
				}
				if (cursorLine >= totalLines - 1)
					break;
				final next = editor.nextVisibleLine(cursorLine, 1);
				if (next <= cursorLine)
					break;
				cursorLine = next;
			}
			if (visibleLines.length == 0)
				return;

			final foldRailX = DOT_LANE_WIDTH + railWidth() + 4.0;
			final activeRange = innermostFoldingRange(activeLine);
			final activeIsCollapsed = activeRange != null && collapsedStartLines.exists(activeRange.startLine);
			final subtleRail = Color.rgba(foreground.red, foreground.green, foreground.blue,
				foreground.alpha * 0.5);
			final activeRail = Color.rgba(activeForeground.red, activeForeground.green, activeForeground.blue,
				activeForeground.alpha * 0.65);
			final collapsedChevron = Color.rgba(activeForeground.red, activeForeground.green, activeForeground.blue,
				activeForeground.alpha * 0.92);
			final firstVisible = visibleLines[0];
			final lastVisible = visibleLines[visibleLines.length - 1];

			// Batch consecutive uniformly-spaced line numbers into multiline TextLayouts (typically 1 total,
			// avoiding per-line glyph atlas allocations on Web while staying pixel-exact across CodeLens gaps).
			var runIdx = 0;
			var runStart = 0;
			while (runStart < visibleLines.length) {
				var runEnd = runStart + 1;
				var step = 0.0;
				if (runEnd < visibleLines.length) {
					final delta = lineYs[runEnd] - lineYs[runStart];
					if (delta > 1.0) {
						step = delta;
						runEnd++;
						while (runEnd < visibleLines.length
							&& Math.abs((lineYs[runEnd] - lineYs[runEnd - 1]) - step) <= 0.5)
							runEnd++;
					}
				}

				final sb = StringBuilder();
				var cpOffset = 0;
				var activeStart = -1;
				var activeEnd = -1;
				for (i in runStart...runEnd) {
					if (i > runStart) {
						sb.append("\n");
						cpOffset++;
					}
					final line = visibleLines[i];
					final label = '${line + 1}'.padStart(digits, " ");
					if (line == activeLine) {
						activeStart = cpOffset;
						activeEnd = cpOffset + label.byteLength();
					}
					sb.append(label);
					cpOffset += label.byteLength();
				}
				final runText = sb.toString();

				while (slots.length <= runIdx) {
					final tl = TextLayout.create(fonts, "", 10000.0,
						TextStyle(fontSize, FontFamily.Monospace), ParagraphStyle(TextWrap.None));
					tl.setColor(foreground);
					slots.push(GutterRunSlot(tl));
				}
				final slot = slots[runIdx];
				final stepKey = runEnd - runStart > 1 ? step : 0.0;
				final needsUpdate = slot.text != runText || slot.fontSize != fontSize
					|| Math.abs(slot.lineHeight - stepKey) > 0.25;
				if (needsUpdate) {
					final para = ParagraphStyle(TextWrap.None, TextAlignment.Start, stepKey > 0.0 ? stepKey : null);
					slot.layout.update(runText, 10000.0, TextStyle(fontSize, FontFamily.Monospace), para);
					slot.baseline = slot.layout.caret(TextPosition(0, 0)).y;
					slot.text = runText;
					slot.fontSize = fontSize;
					slot.lineHeight = stepKey;
					slot.colorInitialized = false;
				}
				if (!slot.colorInitialized || slot.activeStart != activeStart || slot.activeEnd != activeEnd) {
					slot.layout.setColor(foreground);
					if (activeEnd > activeStart)
						slot.layout.setPaintRuns([TextPaintRun(activeStart, activeEnd,
							TextPaint.colored(activeForeground))]);
					else
						slot.layout.setPaintRuns([]);
					slot.activeStart = activeStart;
					slot.activeEnd = activeEnd;
					slot.colorInitialized = true;
				}
				final runDrawY = originY + lineYs[runStart] - slot.baseline;
				canvas.drawText(slot.layout, DOT_LANE_WIDTH, runDrawY);

				for (i in runStart...runEnd) {
					final line = visibleLines[i];
					final drawY = originY + lineYs[i] - slot.baseline;

					// Draw diagnostic indicator dot in the left margin lane.
					final sev = lineSeverity.get(line);
					if (sev != null) {
						final dotColor = sev == Error ? errorColor : warningColor;
						canvas.fillRect(Rect(4.0, drawY + fontSize * 0.45, 6.0, 6.0), dotColor);
					}

					// Draw clickable fold chevron (▸ collapsed / ▾ expanded) in the fold lane.
					final isCollapsed = editor.foldStartingAt(line) != null || collapsedStartLines.exists(line);
					if (foldByStartLine.exists(line) || isCollapsed) {
						final cy = drawY + fontSize * 0.48;
						if (isCollapsed) {
							canvas.fillRect(Rect(foldRailX - 2.0, cy - 3.5, 1.5, 7.0), collapsedChevron);
							canvas.fillRect(Rect(foldRailX - 0.5, cy - 2.0, 1.5, 4.0), collapsedChevron);
							canvas.fillRect(Rect(foldRailX + 1.0, cy - 0.75, 1.5, 1.5), collapsedChevron);
						} else {
							final chevColor = activeRange != null
								&& activeRange.startLine == line ? activeRail : subtleRail;
							canvas.fillRect(Rect(foldRailX - 3.5, cy - 1.5, 7.0, 1.5), chevColor);
							canvas.fillRect(Rect(foldRailX - 2.0, cy, 4.0, 1.5), chevColor);
							canvas.fillRect(Rect(foldRailX - 0.5, cy + 1.5, 1.5, 1.5), chevColor);
						}
					}
				}

				runIdx++;
				runStart = runEnd;
			}
			// Dispose excess run layouts so CodeLens splits never retain unused glyph atlases.
			while (slots.length > runIdx && slots.length > 2) {
				final extra = slots.pop();
				if (extra != null)
					extra.layout.dispose();
			}

			// Draw continuous vertical scope rail for the innermost enclosing expanded folding range.
			if (activeRange != null && !activeIsCollapsed && activeRange.endLine >= firstVisible
				&& activeRange.startLine <= lastVisible) {
				final y0 = activeRange.startLine >= 0 && activeRange.startLine < totalLines
					&& !editor.isLineHidden(activeRange.startLine)
					? originY + editor.paragraphCaret(activeRange.startLine).y + 4.0
					: visible.y - 4.0;
				var endIdx = activeRange.endLine.min(totalLines - 1);
				if (editor.isLineHidden(endIdx))
					endIdx = editor.nextVisibleLine(endIdx, -1);
				final y1 = endIdx >= 0
					? originY + editor.paragraphCaret(endIdx).y + fontSize * 1.15
					: visible.y + visible.height + 4.0;
				final top = y0.max(visible.y - 4.0);
				final bottom = y1.min(visible.y + visible.height + 4.0);
				if (bottom > top) {
					canvas.fillRect(Rect(foldRailX, top, 1.5, bottom - top), activeRail);
					if (activeRange.endLine >= firstVisible && activeRange.endLine <= lastVisible)
						canvas.fillRect(Rect(foldRailX - 2.0, y1 - 1.5, 4.5, 1.5), activeRail);
				}
			}
		});
	}

	/** Returns the folding range whose fold-lane chevron was clicked at gutter-local `(x, y)`, or null. */
	public function foldRangeAtPointer(localX:Float, localY:Float):Null<LspFoldingRange> {
		final editor = editorLayout;
		if (editor == null || editor.paragraphCount <= 0)
			return null;
		final foldLaneLeft = DOT_LANE_WIDTH + railWidth() - 4.0;
		if (localX < foldLaneLeft)
			return null;
		final line = editor.paragraphIndexAtY(localY - originY);
		final existing = foldByStartLine.get(line);
		if (existing != null)
			return existing;
		final collapsed = editor.foldStartingAt(line);
		if (collapsed != null)
			return LspFoldingRange(collapsed.startLine, 0, collapsed.endLine, 0, "");
		return null;
	}

	function innermostFoldingRange(line:Int):Null<LspFoldingRange> {
		var best:Null<LspFoldingRange> = null;
		var bestSpan = 0;
		for (r in foldingRanges) {
			if (line < r.startLine || line > r.endLine)
				continue;
			final span = r.endLine - r.startLine;
			if (best == null || span < bestSpan) {
				best = r;
				bestSpan = span;
			}
		}
		return best;
	}

	public function railWidth():Float
		return numWidth + 14.0;

	public function resolve(editor:TextEditorLayout, nextOriginY:Float):Void {
		editorLayout = editor;
		originY = nextOriginY;
		content.invalidatePaint();
	}

	public function update(nextCount:Int, nextActiveLine:Int, nextFontSize:Float,
			nextFg:Color, nextActiveFg:Color, nextErr:Color, nextWarn:Color,
			diagnostics:Array<LspDiagnostic>, nextDiagRev:Int,
			nextFolding:Array<LspFoldingRange>, nextFoldRev:Int,
			nextCollapsed:Array<TextFoldRange>, nextCollapsedRev:Int):Void {
		var dirty = false;
		if (fontSize != nextFontSize) {
			fontSize = nextFontSize;
			final style = TextStyle(fontSize, FontFamily.Monospace);
			measureLayout.update("99", 1.0, style, ParagraphStyle(TextWrap.None));
			for (slot in slots)
				slot.fontSize = -1.0;
			count = -1;
			dirty = true;
		}
		final safeCount = nextCount < 1 ? 1 : nextCount;
		if (count != safeCount) {
			digits = '$safeCount'.byteLength().max(2);
			var sample = "";
			for (_ in 0...digits)
				sample += "9";
			measureLayout.setText(sample);
			numWidth = measureLayout.measure().width;
			count = safeCount;
			measurement.invalidate();
			dirty = true;
		}
		if (activeLine != nextActiveLine) {
			activeLine = nextActiveLine;
			dirty = true;
		}
		if (foreground != nextFg || activeForeground != nextActiveFg) {
			foreground = nextFg;
			activeForeground = nextActiveFg;
			for (slot in slots)
				slot.colorInitialized = false;
			dirty = true;
		}
		errorColor = nextErr;
		warningColor = nextWarn;
		if (diagnosticsRevision != nextDiagRev) {
			diagnosticsRevision = nextDiagRev;
			lineSeverity = [];
			for (d in diagnostics) {
				final existing = lineSeverity.get(d.line);
				if (existing == null || d.severity == Error)
					lineSeverity.set(d.line, d.severity);
			}
			dirty = true;
		}
		if (foldingRevision != nextFoldRev) {
			foldingRevision = nextFoldRev;
			foldingRanges = nextFolding;
			foldByStartLine = [];
			for (r in nextFolding) {
				final prev = foldByStartLine.get(r.startLine);
				if (prev == null || r.endLine > prev.endLine)
					foldByStartLine.set(r.startLine, r);
			}
			dirty = true;
		}
		if (collapsedFoldsRevision != nextCollapsedRev) {
			collapsedFoldsRevision = nextCollapsedRev;
			collapsedStartLines = [];
			for (r in nextCollapsed)
				collapsedStartLines.set(r.startLine, true);
			dirty = true;
		}
		if (dirty)
			content.invalidatePaint();
	}

	public function dispose():Void {
		measureLayout.dispose();
		for (slot in slots)
			slot.layout.dispose();
		slots.truncate(0);
	}
}
