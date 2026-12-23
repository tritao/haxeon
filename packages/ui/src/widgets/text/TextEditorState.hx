package haxeon.ui.widgets.text;

import haxeon.platform.input.TextEdit;
import haxeon.ui.core.NodeId;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRangeRect;
import haxeon.editor.TextDocument;
import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutContent;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle;
import haxeon.ui.editing.EditHistory;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.semantics.Semantics.LiveSemantics;
import nativekit.ffi.NativeKitTypes.TextEditAction;
import haxeon.editor.CodepointOffset;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.core.TextInputBridge;

/** Persistent editable text, selection and IME composition state for one widget ID. */
class TextEditorState implements SemanticsValueSource implements Disposable {
  /** Bumped by `changed` whenever the editor's state changes, so the field showing it builds again. */
  public final version:std.reactive.Signal<Int> = std.reactive.Signal(0);

  /** The last value a field's caller gave, which `adoptExternal` compares against. */
  var adoptedValue:Null<String> = null;

  var changes:Int = 0;

  /** Tells the field showing this editor that its state changed. */
  public function changed():Void version.value = ++changes;

  /**
	 * Takes the caller's `value` when it differs from the last one it gave, like `syncExternal`; the same value again
	 * keeps what the user typed since. Returns whether the text changed.
	 */
  public function adoptExternal(value:String, ?deferHistoryClear:Bool = false):Bool {
    var next = value == null ? "" : value;
    if (next == adoptedValue) return false;
    adoptedValue = next;
    return syncExternal(next, deferHistoryClear);
  }

  static inline var caretBlinkHalfPeriod:Float = 0.5;
  // Real width arrives during measurement. Avoid a one-pixel provisional
  // layout that creates a visual line per character across large documents.
  static inline var initialLayoutWidth:Float = 1.0e30;
  // Full text is exposed directly for small/medium documents; larger documents expose a bounded
  // surrounding window around the caret so typing never marshals the whole document string.
  static inline var maxFullSemanticsCodepoints:Int = 8192;
  static inline var semanticsWindowRadius:Int = 2048;

  /** The text being edited. */
  public var text:String {
    get return offsets.text;
  }

  /** Where the selection starts, in codepoints: the smaller of its ends. */
  public private(set) var selectionStart:Int;

  /** Where the selection ends, in codepoints: the larger of its ends; the caret when it equals the start. */
  public private(set) var selectionEnd:Int;

  /** Where the input method's composition starts; equal to its end when there is none. */
  public private(set) var compositionStart:Int;

  /** Where the composition ends. */
  public private(set) var compositionEnd:Int;

  /** The selection's fixed end, where it started. */
  public private(set) var selectionAnchor:Int;

  /** The selection's moving end, where the caret is. */
  public private(set) var selectionFocus:Int;
  internal private(set) var selectionAnchorLayoutOffset:Int;
  internal private(set) var selectionFocusLayoutOffset:Int;
  internal private(set) var selectionAnchorAffinity:Int;
  internal private(set) var selectionFocusAffinity:Int;
  internal private(set) var lastEditTransaction:Null<TextEditTransaction>;
  /** Horizontal scroll offset in the editor's content coordinate space (used when wrapping is off). */
  public private(set) var scrollOffsetX:Float;
  /** Vertical scroll offset in the editor's content coordinate space. */
  public private(set) var scrollOffsetY:Float;
  /** Read-only logs keep the newest text in view until the user scrolls away from the end. */
  public var tailFollowing:Bool = false;
  var tailEnabled:Bool = false;

  /** Whether the editor has keyboard focus, which shows its caret. */
  public var focused:Bool;
  internal var draggingSelection:Bool;

  /** How the text is laid out: hit testing, carets and word and line ranges. */
  public final layout:TextEditorLayout;
  internal final renderContent:LayoutRenderableContent;
  var presentationRevision:Int = -1;
  var surroundingWindow:Null<TextInputWindow>;
  var surroundingRevision:Int = -1;
  var surroundingDocument:Null<TextDocumentBuffer>;

  /** The font, size and spacing. */
  public var textStyle:TextStyle;

  /** Wrapping, alignment and line height. */
  public var paragraphStyle:ParagraphStyle;
  /** Cached conversions between document code points, UTF-8 bytes and UTF-16 units. */
  var offsets:TextDocumentBuffer;
  var sharedDocument:Null<TextDocument>;
  /** The document, revision, and window bounds that `semanticsRevision` last counted. */
  var semanticsDocument:Null<TextDocumentBuffer>;
  var semanticsDocumentRevision:Int;
  var semanticsWindowStartCached:Int;
  var semanticsWindowEndCached:Int;
  var semanticsRevision:Int;
  /** Measurement-only provider for widgets that place painting in separate layers. */
  public final renderMeasurement:LayoutMeasuredContent;
  var renderColor:Color;
  var lastLayoutWidth:Float;
  var lastLayoutRevision:Int;
  final pointerGesture = haxeon.ui.widgets.text.TextEditorState.SelectionGesture();
  var viewportWidth:Float;
  var viewportHeight:Float;
  var caretRevealPending:Bool = false;
  var desiredVerticalX:Float;
  var hasDesiredVerticalX:Bool;
  var caretBlinkResetTime:Float;
  var disposed:Bool;
  // Bit 0: local history enabled; bit 1: deferred clear; bit 2: deferred group break.
  var historyFlags:Int = 1;
  internal var historyEnabled:Bool {
    inline get return (historyFlags & 1) != 0;
  }
  final history = EditHistory(256, 2097152);
  var replayingHistory:Bool = false;
  var lastHistoryEdit:Null<FieldHistoryEdit>;

  internal function configureHistory(enabled:Bool):Void {
    if (historyEnabled != enabled) {
      history.clear();
      lastHistoryEdit = null;
      historyFlags = enabled ? 1 : 0;
    }
  }

  internal function breakHistoryGroup(?deferUntilResolved:Bool = false):Void {
    if (deferUntilResolved) historyFlags |= 4;
    else {
      history.breakCoalescing();
      historyFlags &= ~4;
    }
    lastHistoryEdit = null;
  }

  /** Undoes the last edit step. Returns whether there was one. */
  public function undo():Bool {
    ensureLive();
    if (offsets.revision != lastLayoutRevision) syncBuffer(offsets, offsets.revision);
    lastHistoryEdit = null;
    return historyEnabled && history.undo();
  }

  /** Redoes the last undone step. Returns whether there was one. */
  public function redo():Bool {
    ensureLive();
    if (offsets.revision != lastLayoutRevision) syncBuffer(offsets, offsets.revision);
    lastHistoryEdit = null;
    return historyEnabled && history.redo();
  }

  function replayHistory(edit:FieldHistoryEdit, backwards:Bool):Void {
    var removed = backwards ? edit.inserted : edit.removed;
    var inserted = backwards ? edit.removed : edit.inserted;
    var selection = backwards ? edit.before : edit.after;
    replayingHistory = true;
    defer replayingHistory = false;
    applyTransaction(TextEditTransaction(edit.start, edit.start + removed.codePointCount(),
      inserted,
      selection.anchor.min(selection.focus), selection.anchor.max(selection.focus),
      false, -1, -1, selection.focusAffinity));
    setAnchoredSelection(selection);
  }

  function recordHistory(transaction:TextEditTransaction, before:TextSelection):Void {
    if (!historyEnabled || replayingHistory) return;
    var edit = FieldHistoryEdit(transaction, before,
      TextSelection(selectionAnchor, selectionFocus, selectionAnchorAffinity, selectionFocusAffinity));
    var previous = lastHistoryEdit;
    var compositionJoin = previous != null && previous.composing && edit.composition && edit.start == previous.start
      && edit.removed == previous.inserted;
    var join = transaction.historyKind == TextEditorHistoryKind.Typing && previous != null && previous.typing
      && edit.removed == "" && previous.removed == "" && edit.start
      == previous.start + previous.inserted.codePointCount() && edit.time - previous.time < 1.0
      && previous.inserted.codePointCount() + edit.inserted.codePointCount() < 4096
      && !previous.inserted.contains(" ") && !edit.inserted.contains(" ") && !previous.inserted.contains("\n")
      && !edit.inserted.contains("\n");
    join = join || compositionJoin;
    if (!join) history.breakCoalescing();
    // At most four bytes a code point.
    var bytes = 256 + (edit.removed.codePointCount() + edit.inserted.codePointCount()) * 4;
    if (join && previous != null)
      bytes += 256 + (previous.removed.codePointCount() + previous.inserted.codePointCount()) * 4;
    if (bytes > history.maxEstimatedBytes) {
      history.clear();
      lastHistoryEdit = null;
      return;
    }
    history.record(EditOperation("Edit text", () -> replayHistory(edit, false),
      () -> replayHistory(edit, true), edit.typing ? "typing" : edit.composition ? "composition" : null,
      next -> {
        var following:FieldHistoryEdit = cast next.mergeData;
        edit.inserted = edit.composition ? following.inserted : edit.inserted + following.inserted;
        edit.composing = following.composing;
        edit.after = following.after;
        edit.time = following.time;
        return true;
      }, edit, bytes));
    lastHistoryEdit = join ? previous : edit;
  }

  /** An editor of `text`, laid out with `fonts`. */
  public function new(fonts:FontCollection, text:String, ?textStyle:TextStyle,
      ?paragraphStyle:ParagraphStyle, ?document:TextDocument) {
    if (fonts == null || fonts.isDisposed())
      throw Exception("Text editor requires a live font collection");
    var initialText = text == null ? "" : text;
    sharedDocument = document;
    offsets = document == null ? TextDocumentBuffer(initialText) : document.storage();
    this.textStyle = textStyle == null ? TextStyle() : textStyle;
    this.paragraphStyle = paragraphStyle == null ? ParagraphStyle() : paragraphStyle;
    var end = offsets.codepointCount;
    selectionStart = end;
    selectionEnd = end;
    selectionAnchor = end;
    selectionFocus = end;
    selectionAnchorLayoutOffset = end;
    selectionFocusLayoutOffset = end;
    selectionAnchorAffinity = 0;
    selectionFocusAffinity = 0;
    lastEditTransaction = null;
    scrollOffsetX = 0.0;
    scrollOffsetY = 0.0;
    compositionStart = -1;
    compositionEnd = -1;
    focused = false;
    draggingSelection = false;
    layout = TextEditorLayout(fonts, initialText, initialLayoutWidth, this.textStyle,
      this.paragraphStyle, offsets);
    renderColor = Color.rgba(1.0, 1.0, 1.0, 1.0);
    renderMeasurement = LayoutMeasuredContent((constraints:LayoutMeasureConstraints) -> {
      // Layout may measure at widths it does not keep; only the resolved width (`updateLayout`) moves the viewport.
      if (constraints.maxWidth.isFinite() && constraints.maxWidth > 0.0)
        layoutAt(constraints.maxWidth);
      return layout.measureForConstraints(constraints);
    });
    renderContent = LayoutRenderableContent(renderMeasurement, (canvas, geometry) -> {
      var visible = geometry.visibleLocalBounds();
      canvas.translate(-scrollOffsetX, -scrollOffsetY);
      layout.paint(canvas, renderColor, scrollOffsetY + visible.y,
        scrollOffsetY + visible.y + visible.height, scrollOffsetX + visible.x,
        scrollOffsetX + visible.x + visible.width, false);
    });
    lastLayoutWidth = initialLayoutWidth;
    lastLayoutRevision = offsets.revision;
    viewportWidth = 0.0;
    viewportHeight = 0.0;
    desiredVerticalX = 0.0;
    hasDesiredVerticalX = false;
    caretBlinkResetTime = 0.0;
    semanticsDocument = null;
    semanticsDocumentRevision = -1;
    semanticsWindowStartCached = -1;
    semanticsWindowEndCached = -1;
    semanticsRevision = 0;
    disposed = false;
  }

  /**
	 * Replaces the text with `value`, changed outside the editor, keeping the selection where it can. Returns whether
	 * it changed.
	 */
  public function syncExternal(value:String, ?deferHistoryClear:Bool = false):Bool {
    ensureLive();
    if (sharedDocument != null) {
      offsets = TextDocumentBuffer(offsets.text);
      sharedDocument = null;
    }
    var next = value == null ? "" : value;
    if (next == offsets.text)
      return false;
    if (deferHistoryClear) historyFlags |= 2;
    else {
      history.clear();
      historyFlags &= ~2;
    }
    lastHistoryEdit = null;
    cancelPointerClick();
    offsets.replace(0, offsets.codepointCount, next);
    var caret = offsets.codepointCount;
    selectionStart = caret;
    selectionEnd = caret;
    selectionAnchor = caret;
    selectionFocus = caret;
    selectionAnchorLayoutOffset = caret;
    selectionFocusLayoutOffset = caret;
    selectionAnchorAffinity = 0;
    selectionFocusAffinity = 0;
    resetVerticalNavigation();
    clearComposition();
    layout.updateDocument(offsets, lastLayoutWidth.max(1.0), textStyle, paragraphStyle);
    clampScrollOffset();
    renderMeasurement.invalidate();
    lastLayoutRevision = offsets.revision;
    return true;
  }

  /** Uses a caller-owned document as the source of truth for this editor. */
  /** Presentation callbacks may change without text or measurement changing. */
  public function configurePresentation(foreground:Null<(Int, Int) -> Array<TextPaintRun>>,
      decorations:Null<(Int, Int) -> Array<TextDecoration>>, revision:Int):Void {
    ensureLive();
    if (revision != presentationRevision || foreground != layout.paintRunProvider
      || decorations != layout.decorationProvider)
      renderContent.invalidatePaint();
    layout.paintRunProvider = foreground;
    layout.decorationProvider = decorations;
    presentationRevision = revision;
  }

  internal function syncDocument(document:TextDocument, ?deferHistoryClear:Bool = false):Bool {
    if (document == null)
      throw Exception("Text editor document cannot be null");
    sharedDocument = document;
    return syncBuffer(document.storage(), document.revision, deferHistoryClear);
  }

  function syncBuffer(nextOffsets:TextDocumentBuffer, sharedRevision:Int, ?deferHistoryClear:Bool = false):Bool {
    ensureLive();
    if (offsets == nextOffsets && sharedRevision == lastLayoutRevision)
      return false;
    if (deferHistoryClear) historyFlags |= 2;
    else {
      history.clear();
      historyFlags &= ~2;
    }
    lastHistoryEdit = null;
    cancelPointerClick();
    var sameDocument = offsets == nextOffsets;
    if (offsets != nextOffsets) {
      offsets = nextOffsets;
      var caret = offsets.codepointCount;
      setSelection(caret, caret);
      clearComposition();
    } else {
      setSelection(selectionStart.clamp(0, offsets.codepointCount),
        selectionEnd.clamp(0, offsets.codepointCount));
      clearComposition();
    }
    if (sameDocument)
      relayoutDocument(lastLayoutWidth.max(1.0));
    else
      layout.updateDocument(offsets, lastLayoutWidth.max(1.0), textStyle, paragraphStyle);
    clampScrollOffset();
    renderMeasurement.invalidate();
    lastLayoutRevision = offsets.revision;
    clampScrollOffset();
    return true;
  }

  /** Finishes a document synchronization deferred by a tracked widget build. */
  public function finishBuildSynchronization():Void {
    if ((historyFlags & 6) == 0) return;
    if ((historyFlags & 2) != 0) history.clear();
    if ((historyFlags & 4) != 0) history.breakCoalescing();
    historyFlags &= ~6;
  }

  function replaceOffsets(start:Int, end:Int, value:String):Bool {
    var shared = sharedDocument;
    return shared == null ? offsets.replace(start, end, value) : shared.replace(start, end, value);
  }

  internal function updateLayout(width:Float):Void {
    layoutAt(width);
    // Groups shaped above the viewport since the last frame moved what it shows; follow them, then anchor there.
    scrollOffsetY += layout.takeScrollShift();
    clampScrollOffset();
    layout.scrollAnchorY = scrollOffsetY;
  }

  /** Lays the current document out at `width`, leaving the viewport where it is. */
  function layoutAt(width:Float):Void {
    ensureLive();
    var nextWidth = width.max(1.0);
    if (nextWidth != lastLayoutWidth || offsets.revision != lastLayoutRevision) {
      relayoutDocument(nextWidth);
      renderMeasurement.invalidate();
      lastLayoutWidth = nextWidth;
      lastLayoutRevision = offsets.revision;
    }
  }

  /** Brings the layout of the current document up to its revision at `width`. One edit since the last layout, at the
		same width, is applied to the paragraphs it touched; anything else lays the document out again. A caller that
		edits the document itself (an edit-intent handler) then costs what the edit touched, not the document's size. */
  function relayoutDocument(width:Float):Void {
    var edit = width == lastLayoutWidth ? offsets.editSince(lastLayoutRevision) : null;
    if (edit != null)
      layout.setTextAfterEdit(offsets, edit.start, edit.oldEnd, edit.start, edit.newEnd,
        edit.previousCodepointCount);
    else
      layout.updateDocument(offsets, width, textStyle, paragraphStyle);
  }

  /** Updates inherited typography without replacing the retained editor state. */
  public function updateStyle(nextTextStyle:TextStyle, nextParagraphStyle:ParagraphStyle):Bool {
    ensureLive();
    if (nextTextStyle == null || nextParagraphStyle == null)
      throw Exception("Text editor styles cannot be null");
    var changed = textStyle.font != nextTextStyle.font || textStyle.fontSize != nextTextStyle.fontSize
      || textStyle.letterSpacing != nextTextStyle.letterSpacing || paragraphStyle.wrap != nextParagraphStyle.wrap
      || paragraphStyle.alignment != nextParagraphStyle.alignment || paragraphStyle.lineHeight
      != nextParagraphStyle.lineHeight || paragraphStyle.direction != nextParagraphStyle.direction
      || paragraphStyle.tabWidth != nextParagraphStyle.tabWidth;
    if (!changed)
      return false;
    textStyle = nextTextStyle;
    paragraphStyle = nextParagraphStyle;
    layout.updateDocument(offsets, lastLayoutWidth.max(1.0), textStyle, paragraphStyle);
    clampScrollOffset();
    renderMeasurement.invalidate();
    lastLayoutRevision = offsets.revision;
    clampScrollOffset();
    return true;
  }

  /** Inserts committed text over the current selection. */
  public function insert(value:String, kind:TextEditorHistoryKind = TextEditorHistoryKind.Typing):Bool {
    if (value == null || value.isEmpty())
      return false;
    return replace(selectionStart, selectionEnd, value, kind);
  }

  /** Replaces a code-point range and places a collapsed caret after the insertion. */
  public function replace(start:Int, end:Int, value:String,
      kind:TextEditorHistoryKind = TextEditorHistoryKind.Generic):Bool {
    ensureLive();
    var count = offsets.codepointCount;
    var first = start.clamp(0, count);
    var last = end.clamp(0, count);
    if (last < first) {
      var swap = first;
      first = last;
      last = swap;
    }
    var caret = first + (value == null ? 0 : value.codePointCount());
    return applyTransaction(TextEditTransaction(first, last, value, caret, caret, false, -1, -1, 0, null,
      kind));
  }

  /** Applies one replacement and its resulting selection and composition together. */
  public function applyTransaction(transaction:TextEditTransaction):Bool {
    ensureLive();
    if (transaction == null) return false;
    lastEditTransaction = null;
    var historyBefore = TextSelection(selectionAnchor, selectionFocus, selectionAnchorAffinity,
      selectionFocusAffinity);
    var count = offsets.codepointCount;
    var first = (transaction.replacementStart:Int).clamp(0, count);
    var last = (transaction.replacementEnd:Int).clamp(0, count);
    if (last < first) {
      var swap = first;
      first = last;
      last = swap;
    }
    var replacement = transaction.replacementText == null ? "" : transaction.replacementText;
    var replacedText = offsets.sliceCodepoints(first, last);
    var textChanged = replacedText != replacement;
    var previousStart = selectionStart;
    var previousEnd = selectionEnd;
    var previousCompositionStart = compositionStart;
    var previousCompositionEnd = compositionEnd;
    var previousAnchorAffinity = selectionAnchorAffinity;
    var previousFocusAffinity = selectionFocusAffinity;
    if (textChanged) {
      var oldDocumentLength = offsets.codepointCount;
      cancelPointerClick();
      replaceOffsets(first, last, replacement);
      var newEnd = first + replacement.codePointCount();
      layout.setTextAfterEdit(offsets, first, last, first, newEnd,
        oldDocumentLength);
      renderMeasurement.invalidate();
      lastLayoutRevision = offsets.revision;
    }
    setSelection(transaction.selectionStart, transaction.selectionEnd,
      transaction.selectionAffinity);
    if (transaction.hasComposition && transaction.compositionStart >= 0
      && transaction.compositionEnd >= transaction.compositionStart)
      setComposition(transaction.compositionStart, transaction.compositionEnd);
    else
      clearComposition();
    if (textChanged)
      lastEditTransaction = TextEditTransaction(first, last, replacement,
        selectionStart, selectionEnd, compositionStart >= 0, compositionStart,
        compositionEnd, selectionFocusAffinity, transaction.compositionAttributes,
        transaction.historyKind, replacedText);
    var appliedEdit = lastEditTransaction;
    if (textChanged && appliedEdit != null) recordHistory(appliedEdit, historyBefore);
    if (!transaction.hasComposition
      && transaction.historyKind == TextEditorHistoryKind.Composition) breakHistoryGroup();
    return textChanged || previousStart != selectionStart || previousEnd != selectionEnd
      || previousAnchorAffinity != selectionAnchorAffinity || previousFocusAffinity != selectionFocusAffinity
      || previousCompositionStart != compositionStart || previousCompositionEnd != compositionEnd;
  }

  internal function documentOffsets():TextDocumentBuffer {
    ensureLive();
    return offsets;
  }

  internal function setRenderColor(color:Null<Color>):Void {
    ensureLive();
    if (color == null)
      return;
    if (std.Equality.equals(renderColor, color))
      return;
    renderColor = color;
    renderMeasurement.invalidate();
  }

  /** How many codepoints the text has. */
  public function documentLength():Int {
    ensureLive();
    return offsets.codepointCount;
  }

  internal function documentRevision():Int {
    ensureLive();
    return offsets.revision;
  }

  /** Returns surrounding text while keeping selection and composition in the window. */
  /**
		The text around the caret for platform text input: up to `maxBefore` and `maxAfter` code points either side of the
		selection's focus, widened to hold a composition. The window does not grow with the selection, so a large one is
		reported clamped into it; a selection within the bounds is reported whole.
	**/
  internal function surroundingText(maxBefore:Int, maxAfter:Int):TextInputWindow {
    ensureLive();
    var first = selectionFocus;
    var last = selectionFocus;
    if (compositionStart >= 0 && compositionEnd >= compositionStart) {
      first = first.min(compositionStart);
      last = last.max(compositionEnd);
    }
    var start = (first - maxBefore.max(0)).max(0);
    var end = offsets.codepointCount.min(last + maxAfter.max(0));
    var reportedStart = start.max(end.min(selectionStart));
    var reportedEnd = start.max(end.min(selectionEnd));
    var cached = surroundingWindow;
    if (cached != null && surroundingDocument == offsets && surroundingRevision == offsets.revision
      && cached.start == start && cached.end == end) {
      if (cached.selectionStart == reportedStart && cached.selectionEnd == reportedEnd) return cached;
      surroundingWindow = TextInputWindow(cached.text, start, end, reportedStart, reportedEnd);
      return surroundingWindow;
    }
    surroundingDocument = offsets;
    surroundingRevision = offsets.revision;
    surroundingWindow = TextInputWindow(offsets.sliceCodepoints(start, end), start, end, reportedStart,
      reportedEnd);
    return surroundingWindow;
  }

  /** Applies one transactional NativeKit composition/edit update. */
  public function applyTextEdit(edit:TextEdit):Bool {
    ensureLive();
    if (edit == null)
      return false;
    var historyKind = textEditHistoryKind(edit.historyKind);
    if (historyKind == TextEditorHistoryKind.Generic && (edit.action == TextEditAction.Compose
      || (edit.action == TextEditAction.Commit && compositionStart >= 0)))
      historyKind = TextEditorHistoryKind.Composition;
    #if wasm
    // Browser typing and custom-editor navigation reach the same event
    // queue. Resolve ordinary insertions against the selection after
    // preceding events have run, even if the DOM still has the old caret.
    if (edit.action == TextEditAction.Commit && historyKind == TextEditorHistoryKind.Paste)
      return insert(edit.text ?? "", historyKind);
    if (edit.action == TextEditAction.Commit
      && (historyKind == TextEditorHistoryKind.Typing || historyKind == TextEditorHistoryKind.Generic))
      return insert(edit.text ?? "", selectionStart == selectionEnd
        ? TextEditorHistoryKind.Typing : TextEditorHistoryKind.Generic);
    if (edit.action == TextEditAction.Compose
      || (edit.action == TextEditAction.Commit && historyKind == TextEditorHistoryKind.Composition)) {
      var first = compositionStart >= 0 ? compositionStart : selectionStart;
      var last = compositionStart >= 0 ? compositionEnd : selectionEnd;
      var offset = first - edit.replaceStart;
      return applyTransaction(TextEditTransaction(first, last, edit.text,
        edit.selectionStart + offset, edit.selectionEnd + offset,
        edit.action == TextEditAction.Compose,
        edit.compositionStart < 0 ? -1 : edit.compositionStart + offset,
        edit.compositionEnd < 0 ? -1 : edit.compositionEnd + offset,
        edit.selectionAffinity, null, historyKind));
    }
    #end
    var previousStart = selectionStart;
    var previousEnd = selectionEnd;
    var previousCompositionStart = compositionStart;
    var previousCompositionEnd = compositionEnd;
    var previousAnchorAffinity = selectionAnchorAffinity;
    var previousFocusAffinity = selectionFocusAffinity;
    switch (edit.action) {
      case TextEditAction.Compose | TextEditAction.Commit | TextEditAction.Delete:
        return applyTransaction(TextEditTransaction(edit.replaceStart, edit.replaceEnd,
          edit.action == TextEditAction.Delete ? "" : edit.text,
          edit.selectionStart, edit.selectionEnd, edit.action == TextEditAction.Compose,
          edit.compositionStart, edit.compositionEnd, edit.selectionAffinity,
          null, historyKind));
      case TextEditAction.SetSelection:
        setSelection(edit.selectionStart, edit.selectionEnd, edit.selectionAffinity);
        setComposition(edit.compositionStart, edit.compositionEnd);
      case TextEditAction.SetComposition:
        setComposition(edit.compositionStart, edit.compositionEnd);
      case TextEditAction.FinishComposition:
        breakHistoryGroup();
        clearComposition();
        setSelection(edit.selectionStart, edit.selectionEnd, edit.selectionAffinity);
      case _:
        return false;
    }
    return previousStart != selectionStart || previousEnd != selectionEnd
      || previousAnchorAffinity != selectionAnchorAffinity || previousFocusAffinity != selectionFocusAffinity
      || previousCompositionStart != compositionStart || previousCompositionEnd != compositionEnd;
  }

  /** Imports an external anchored selection only when its logical value differs. */
  public function setAnchoredSelection(value:TextSelection, ?deferHistoryBreak:Bool = false):Bool {
    ensureLive();
    if (value == null) throw Exception("Anchored selection is required");
    if (value.anchor == selectionAnchor && value.focus == selectionFocus
      && value.anchorAffinity == selectionAnchorAffinity && value.focusAffinity == selectionFocusAffinity)
      return false;
    placeCaret(value.anchor, false, value.anchorAffinity, deferHistoryBreak);
    placeCaret(value.focus, true, value.focusAffinity, deferHistoryBreak);
    resetCaretBlink(PlatformClock.now());
    return true;
  }

  /** Selects from `start` to `end`, in codepoints, clamped to the text. Returns whether the selection changed. */
  public function setSelection(start:Int, end:Int, ?focusAffinity:Int = 0):Bool {
    ensureLive();
    var count = offsets.codepointCount;
    var first = start.clamp(0, count);
    var last = end.clamp(0, count);
    if (first > last) {
      var swap = first;
      first = last;
      last = swap;
    }
    var changed = first != selectionStart || last != selectionEnd || selectionAnchor != first
      || selectionFocus != last || selectionAnchorLayoutOffset != first || selectionFocusLayoutOffset != last
      || selectionAnchorAffinity != (first == last ? focusAffinity : 0)
      || selectionFocusAffinity != focusAffinity;
    selectionStart = first;
    selectionEnd = last;
    selectionAnchor = first;
    selectionFocus = last;
    selectionAnchorLayoutOffset = first;
    selectionFocusLayoutOffset = last;
    selectionAnchorAffinity = first == last ? focusAffinity : 0;
    selectionFocusAffinity = focusAffinity;
    resetVerticalNavigation();
    return changed;
  }

  static function textEditHistoryKind(value:nativekit.ffi.NativeKitTypes.TextEditHistoryKind):TextEditorHistoryKind {
    return switch (value) {
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Typing: TextEditorHistoryKind.Typing;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.DeleteBackward: TextEditorHistoryKind.DeleteBackward;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.DeleteForward: TextEditorHistoryKind.DeleteForward;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Paste: TextEditorHistoryKind.Paste;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Autocorrect: TextEditorHistoryKind.Autocorrect;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Composition: TextEditorHistoryKind.Composition;
      case nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Generic: TextEditorHistoryKind.Generic;
      default: throw Exception("Invalid native text edit history kind");
    };
  }

  /** Selects the whole text. Returns whether the selection changed. */
  public function selectAll():Bool {
    preserveViewport();
    breakHistoryGroup();
    var first = selectionStart != 0 || selectionEnd != offsets.codepointCount || selectionAnchor != 0
      || selectionFocus != offsets.codepointCount || selectionAnchorLayoutOffset != 0
      || selectionFocusLayoutOffset != offsets.codepointCount || selectionAnchorAffinity != 0
      || selectionFocusAffinity != 0;
    selectionAnchor = 0;
    selectionFocus = offsets.codepointCount;
    selectionAnchorLayoutOffset = 0;
    selectionFocusLayoutOffset = selectionFocus;
    selectionStart = 0;
    selectionEnd = selectionFocus;
    selectionAnchorAffinity = 0;
    selectionFocusAffinity = 0;
    resetVerticalNavigation();
    return first;
  }

  /** Places a caret and optionally extends the existing anchored selection. */
  public function placeCaret(offset:Int, extend:Bool, affinity:Int = 0, deferHistoryBreak:Bool = false):Bool {
    ensureLive();
    breakHistoryGroup(deferHistoryBreak);
    resetVerticalNavigation();
    var next = (layout.alignGrapheme(offset.clamp(0, offsets.codepointCount))).clamp(0, offsets.codepointCount);
    var previousFocusLayoutOffset = selectionFocusLayoutOffset;
    var previousAnchorLayoutOffset = selectionAnchorLayoutOffset;
    var previousAnchorAffinity = selectionAnchorAffinity;
    if (!extend) {
      selectionAnchor = next;
      selectionAnchorLayoutOffset = next;
      selectionAnchorAffinity = affinity;
    } else if (selectionStart == selectionEnd) {
      selectionAnchor = selectionFocus;
      selectionAnchorLayoutOffset = previousFocusLayoutOffset;
      selectionAnchorAffinity = selectionFocusAffinity;
    }
    selectionFocus = next;
    selectionFocusLayoutOffset = next;
    var changed = selectionAnchorLayoutOffset != previousAnchorLayoutOffset || selectionFocusLayoutOffset
      != previousFocusLayoutOffset || selectionAnchorAffinity != previousAnchorAffinity
      || selectionFocusAffinity != affinity;
    selectionFocusAffinity = affinity;
    var first = selectionAnchor < next ? selectionAnchor : next;
    var last = selectionAnchor > next ? selectionAnchor : next;
    changed = changed || first != selectionStart || last != selectionEnd;
    selectionStart = first;
    selectionEnd = last;
    return changed;
  }

  /** Moves by grapheme; a non-extended move collapses an existing selection first. */
  public function moveCaret(direction:Int, extend:Bool):Bool {
    ensureLive();
    if (direction == 0)
      return false;
    resetVerticalNavigation();
    var next:Int;
    if (!extend && selectionStart != selectionEnd)
      next = direction < 0 ? selectionStart : selectionEnd;
    else
      next = direction < 0 ? layout.previousGrapheme(selectionFocus) : layout.nextGrapheme(selectionFocus);
    cancelPointerClick();
    return moveFocusTo(next, extend);
  }

  /** Moves by Skribidi word boundaries; direction is -1 or +1. */
  public function moveCaretByWord(direction:Int, extend:Bool, macStyle:Bool = false):Bool {
    ensureLive();
    if (direction == 0)
      return false;
    resetVerticalNavigation();
    var next = !extend && selectionStart != selectionEnd
      ? (direction < 0 ? selectionStart : selectionEnd)
      : layout.moveWord(selectionFocus, direction, macStyle);
    cancelPointerClick();
    return moveFocusTo(next, extend);
  }

  /** Moves by paragraph for Control+Up/Down or macOS Option+Up/Down. */
  public function moveCaretByParagraph(direction:Int, extend:Bool,
      macStyle:Bool = false):Bool {
    ensureLive();
    if (direction == 0)
      return false;
    resetVerticalNavigation();
    var next = !extend && selectionStart != selectionEnd
      ? (direction < 0 ? selectionStart : selectionEnd)
      : layout.moveParagraph(selectionFocus, direction, macStyle);
    cancelPointerClick();
    return moveFocusTo(next, extend);
  }

  /** Moves to the nearest visual line while preserving the requested x column. */
  public function moveCaretVertically(direction:Int, extend:Bool):Bool {
    ensureLive();
    if (direction == 0)
      return false;
    if (!extend && selectionStart != selectionEnd) {
      resetVerticalNavigation();
      return moveFocusTo(direction < 0 ? selectionStart : selectionEnd, false);
    }

    var current = focusPosition();
    var currentCaret = layout.caret(current);
    if (!hasDesiredVerticalX) {
      desiredVerticalX = currentCaret.x;
      hasDesiredVerticalX = true;
    }
    var lineStep = paragraphStyle.lineHeight == null
      ? absolute(currentCaret.descender - currentCaret.ascender) : paragraphStyle.lineHeight;
    lineStep = lineStep.max(1.0);

    var candidate:Null<TextPosition> = null;
    // Hit testing at the next baseline handles wrapped visual lines and keeps
    // the shaping engine's bidi affinity. A small widening probe is useful at
    // line boundaries where hit testing deliberately favors the current line.
    for (probe in 0...5) {
      var distance = lineStep * (1.0 + probe * 0.25);
      var hit = layout.hitTest(desiredVerticalX, currentCaret.y + direction * distance);
      var hitCaret = layout.caret(hit);
      if ((direction < 0 && hitCaret.y < currentCaret.y - 0.01)
        || (direction > 0 && hitCaret.y > currentCaret.y + 0.01)) {
        candidate = hit;
        break;
      }
    }
    if (candidate == null)
      return false;

    var currentRange = layout.lineRangeAt(current.offset);
    var candidateRange = layout.lineRangeAt(candidate.offset);
    if (currentRange.start == candidateRange.start && currentRange.end == candidateRange.end)
      return false;
    cancelPointerClick();
    var changed = placeCaretAt(candidate, extend);
    // placeCaretAt resets navigation state as a normal horizontal/pointer
    // move would. Restore the column for a continued up/down sequence.
    hasDesiredVerticalX = true;
    return changed;
  }

  /** Moves to the start or end of the current visual line. */
  public function moveCaretToLineBoundary(endOfLine:Bool, extend:Bool):Bool {
    ensureLive();
    var range = layout.lineRangeAt(selectionFocusLayoutOffset);
    var target = endOfLine ? trimLineBreak(range.end, range.start) : range.start;
    resetVerticalNavigation();
    return placeCaret(target, extend);
  }

  /** Enables or disables tail following; enabling it starts pinned to the end. */
  public function configureTail(enabled:Bool):Void {
    if (enabled == tailEnabled)
      return;
    tailEnabled = enabled;
    tailFollowing = enabled;
  }

  /** Updates whether tail following stays pinned after a user scroll, only when tail following is enabled. */
  public function updateTailFollowing():Void {
    if (tailEnabled)
      tailFollowing = isScrolledToEnd();
  }

  /** Records the viewport height without moving the scroll position to reveal the caret. */
  public function setViewportHeight(height:Float):Void {
    ensureLive();
    if (!height.isFinite() || height <= 0.0 || viewportHeight == height)
      return;
    viewportHeight = height;
    renderMeasurement.invalidate();
    clampScrollOffset();
  }

  internal function setViewportWidth(width:Float):Void {
    ensureLive();
    if (!width.isFinite() || width <= 0.0 || viewportWidth == width)
      return;
    viewportWidth = width;
    renderMeasurement.invalidate();
    clampScrollOffset();
  }

  /** Largest vertical scroll offset for the current viewport and layout. */
  internal function maxScrollY():Float
    return viewportHeight <= 0.0 ? 0.0 : (layout.measure().height - viewportHeight).max(0.0);

  /** Largest horizontal scroll offset when wrapping is disabled. */
  internal function maxScrollX():Float
    return (paragraphStyle.wrap != TextWrap.None || viewportWidth <= 0.0)
      ? 0.0 : (layout.measure().width - viewportWidth).max(0.0);

  /** Scrolls the viewport horizontally when wrapping is off, without disturbing the selection. */
  public function scrollByX(delta:Float):Bool {
    ensureLive();
    if (paragraphStyle.wrap != TextWrap.None || viewportWidth <= 0.0)
      return false;
    var maximum = (layout.measure().width - viewportWidth).max(0.0);
    var next = (scrollOffsetX + delta).clamp(0.0, maximum);
    if (next == scrollOffsetX)
      return false;
    scrollOffsetX = next;
    renderMeasurement.invalidate();
    return true;
  }

  /** Scrolls the viewport by a wheel delta, without disturbing the selection. */
  public function scrollBy(delta:Float):Bool {
    ensureLive();
    if (viewportHeight <= 0.0)
      return false;
    var maximum = (layout.measure().height - viewportHeight).max(0.0);
    var next = (scrollOffsetY + delta).clamp(0.0, maximum);
    if (next == scrollOffsetY)
      return false;
    scrollOffsetY = next;
    renderMeasurement.invalidate();
    return true;
  }

  internal function isScrolledToEnd():Bool {
    ensureLive();
    if (viewportHeight <= 0.0)
      return true;
    return scrollOffsetY >= (layout.measure().height - viewportHeight).max(0.0) - 0.5;
  }

  internal function scrollToEnd():Bool {
    ensureLive();
    if (viewportHeight <= 0.0)
      return false;
    var maximum = (layout.measure().height - viewportHeight).max(0.0);
    if (scrollOffsetY == maximum)
      return false;
    scrollOffsetY = maximum;
    renderMeasurement.invalidate();
    return true;
  }

  /** Selection state and viewport movement are independent; layout only consumes explicit requests. */
  public function requestCaretReveal():Void caretRevealPending = true;

  internal function preserveViewport():Void caretRevealPending = false;

  internal function resolveCaretReveal(height:Float):Bool {
    setViewportHeight(height);
    if (!caretRevealPending || !height.isFinite() || height <= 0.0) return false;
    caretRevealPending = false;
    return ensureCaretVisible(height);
  }

  /** Adjusts internal scrolling so the active caret or selection remains in the viewport. */
  public function ensureCaretVisible(height:Float):Bool {
    ensureLive();
    if (!height.isFinite() || height <= 0.0)
      return false;
    if (viewportHeight != height)
      renderMeasurement.invalidate();
    viewportHeight = height;
    var metrics = layout.measure();
    var contentHeight = height.max(metrics.height);
    var caret = layout.caretAt(selectionFocusLayoutOffset, selectionFocusAffinity);
    var top = caret.y + caret.ascender.min(caret.descender);
    var bottom = caret.y + caret.ascender.max(caret.descender);
    if (selectionStart != selectionEnd) {
      var anchorCaret = layout.caretAt(selectionAnchorLayoutOffset, selectionAnchorAffinity);
      var anchorTop = anchorCaret.y + anchorCaret.ascender.min(anchorCaret.descender);
      var anchorBottom = anchorCaret.y + anchorCaret.ascender.max(anchorCaret.descender);
      var selectionTop = top.min(anchorTop);
      var selectionBottom = bottom.max(anchorBottom);
      if (selectionBottom - selectionTop <= height) {
        for (rect in layout.selectionRects(anchorPosition(), focusPosition(),
          selectionTop - height, selectionBottom + height)) {
          selectionTop = selectionTop.min(rect.y);
          selectionBottom = selectionBottom.max(rect.y + rect.height);
        }
        // A selection can be taller than the viewport. In that case both
        // endpoints cannot be shown simultaneously, so keep the active focus
        // visible instead of jumping away from it.
        if (selectionBottom - selectionTop <= height) {
          top = selectionTop;
          bottom = selectionBottom;
        }
      }
    }
    var vertical = revealVerticalRange(top, bottom, height, contentHeight);
    return revealHorizontal(caret.x) || vertical;
  }

  /** Reveals a document offset without changing selection or focus. */
  internal function ensureOffsetVisible(offset:Int, height:Float):Bool {
    var position = offset.clamp(0, documentLength());
    var caret = layout.caretAt(position, 0);
    var top = caret.y + caret.ascender.min(caret.descender);
    var bottom = caret.y + caret.ascender.max(caret.descender);
    var vertical = revealVerticalRange(top, bottom, height, layout.measure().height);
    return revealHorizontal(caret.x) || vertical;
  }

  function revealHorizontal(x:Float):Bool {
    if (viewportWidth <= 0.0 || paragraphStyle.wrap != TextWrap.None) return false;
    if (x < scrollOffsetX) return scrollByX(x - scrollOffsetX);
    if (x >= scrollOffsetX + viewportWidth) return scrollByX(x - scrollOffsetX - viewportWidth + 1.0);
    return false;
  }

  function revealVerticalRange(top:Float, bottom:Float, height:Float, contentHeight:Float):Bool {
    var next = scrollOffsetY;
    if (top < next)
      next = top;
    else if (bottom > next + height)
      next = bottom - height;
    var maximum = (contentHeight - height).max(0.0);
    next = next.clamp(0.0, maximum);
    if (next == scrollOffsetY)
      return false;
    scrollOffsetY = next;
    renderMeasurement.invalidate();
    return true;
  }

  function moveFocusTo(next:Int, extend:Bool):Bool {
    breakHistoryGroup();
    var previousFocusLayoutOffset = selectionFocusLayoutOffset;
    var wasCollapsed = selectionStart == selectionEnd;
    if (!extend) {
      selectionAnchor = next;
      selectionAnchorLayoutOffset = next;
    } else if (wasCollapsed) {
      selectionAnchor = selectionFocus;
      selectionAnchorLayoutOffset = previousFocusLayoutOffset;
    }
    var first = extend ? (selectionAnchor < next ? selectionAnchor : next) : next;
    var last = extend ? (selectionAnchor > next ? selectionAnchor : next) : next;
    var changed = first != selectionStart || last != selectionEnd || selectionFocusLayoutOffset != next
      || selectionFocusAffinity != 0;
    selectionFocus = next;
    selectionFocusLayoutOffset = next;
    selectionFocusAffinity = 0;
    if (!extend) {
      selectionAnchorAffinity = 0;
    }
    selectionStart = first;
    selectionEnd = last;
    return changed;
  }

  /** Deletes the selection, or the grapheme before the caret. Returns whether anything changed. */
  public function deleteBackward():Bool {
    if (selectionStart != selectionEnd)
      return replace(selectionStart, selectionEnd, "");
    if (selectionStart == 0)
      return false;
    var previous = layout.previousGrapheme(selectionStart);
    return replace(previous, selectionStart, "");
  }

  /** Deletes a selection or one shaped word as a single edit. */
  public function deleteWord(direction:Int, macStyle:Bool = false):Bool {
    ensureLive();
    if (direction != -1 && direction != 1) throw Exception("Word deletion direction must be -1 or 1");
    if (selectionStart != selectionEnd) return replace(selectionStart, selectionEnd, "");
    var other = layout.moveWord(selectionFocus, direction, macStyle);
    return replace(other.min(selectionFocus),
      other.max(selectionFocus), "");
  }

  /** Deletes the selection, or the grapheme after the caret. Returns whether anything changed. */
  public function deleteForward():Bool {
    var length = offsets.codepointCount;
    if (selectionStart != selectionEnd)
      return replace(selectionStart, selectionEnd, "");
    if (selectionEnd >= length)
      return false;
    var next = layout.nextGrapheme(selectionEnd);
    return replace(selectionEnd, next, "");
  }

  /** Dragging beyond the document selects its boundary, independent of horizontal position.
	 * Inside the document, use the viewport-clamped Y so edge scrolling stays incremental. */
  public function hitTestSelectionDrag(x:Float, documentY:Float, viewportY:Float):TextPosition {
    ensureLive();
    if (documentY <= 0.0) return TextPosition(0, 0);
    if (documentY >= layout.measure().height) return TextPosition(offsets.codepointCount, 0);
    return hitTest(x, viewportY);
  }

  internal function hitTest(x:Float, y:Float):TextPosition {
    ensureLive();
    var hit = layout.hitTest(x, y);
    return TextPosition(layout.alignGrapheme(hit.offset), hit.affinity);
  }

  /** Places the caret from a shaping-engine hit while keeping its visual affinity. */
  public function placeCaretAt(position:TextPosition, extend:Bool):Bool {
    ensureLive();
    resetVerticalNavigation();
    if (position == null)
      return false;
    var previousFocusLayoutOffset = selectionFocusLayoutOffset;
    var previousFocusAffinity = selectionFocusAffinity;
    var wasCollapsed = selectionStart == selectionEnd;
    var next = layout.offsetFromPosition(position);
    var changed = placeCaret(next, extend, position.affinity);
    selectionFocusLayoutOffset = position.offset;
    if (!extend)
      selectionAnchorLayoutOffset = position.offset;
    else if (wasCollapsed) {
      selectionAnchorLayoutOffset = previousFocusLayoutOffset;
      selectionAnchorAffinity = previousFocusAffinity;
    }
    return changed || previousFocusLayoutOffset != selectionFocusLayoutOffset;
  }

  internal function focusPosition():TextPosition
    return TextPosition(selectionFocusLayoutOffset, selectionFocusAffinity);

  internal function anchorPosition():TextPosition
    return TextPosition(selectionAnchorLayoutOffset, selectionAnchorAffinity);

  /** Restarts the caret blink after keyboard, pointer, or text-edit activity. */
  public function resetCaretBlink(timeSeconds:Float):Void {
    if (finite(timeSeconds))
      caretBlinkResetTime = timeSeconds.max(0.0);
  }

  /** Returns whether the focused caret should be painted at the given UI time. */
  public function isCaretVisible(timeSeconds:Float):Bool {
    if (!focused || !finite(timeSeconds))
      return false;
    var elapsed = (timeSeconds - caretBlinkResetTime).max(0.0);
    return (elapsed / caretBlinkHalfPeriod).toInt() % 2 == 0;
  }

  /** Wall-clock deadline for the next caret visibility change. */
  public function nextCaretBlinkTime(timeSeconds:Float):Float {
    if (!focused || !finite(timeSeconds)) return -1.0;
    var elapsed = (timeSeconds - caretBlinkResetTime).max(0.0);
    return caretBlinkResetTime + ((elapsed / caretBlinkHalfPeriod).floor().toInt() + 1.0)
      * caretBlinkHalfPeriod;
  }

  /** Returns the shaped rectangles used to paint the active IME preedit underline. */
  public function compositionRects():Array<Rect> {
    if (compositionStart < 0 || compositionEnd <= compositionStart)
      return [];
    return layout.selectionRects(TextPosition(compositionStart, 0),
      TextPosition(compositionEnd, 0));
  }

  /** Returns active composition rectangles paired with absolute document ranges. */
  public function compositionRangeRects(minY:Float = -1.0e30,
      maxY:Float = 1.0e30):Array<TextRangeRect> {
    ensureLive();
    if (compositionStart < 0 || compositionEnd <= compositionStart)
      return [];
    return layout.selectionRangeRects(TextPosition(compositionStart, 0),
      TextPosition(compositionEnd, 0), minY, maxY);
  }

  /** Selects the word under a pointer position using the shaped text engine's boundaries. */
  public function selectWordAt(position:TextPosition):Bool {
    ensureLive();
    if (position == null || offsets.codepointCount == 0)
      return false;
    var range = layout.wordRange(position);
    return setSelection(range[0], range[1]);
  }

  /** Selects the visual line under a pointer position. */
  public function selectLineAt(position:TextPosition):Bool {
    ensureLive();
    if (position == null || offsets.codepointCount == 0)
      return false;
    var range = layout.lineRangeAt(position.offset);
    return setSelection(range.start, range.end);
  }

  /** Retains the original word/line so dragging extends whole semantic units. */
  public function beginPointerSelection(position:TextPosition, clicks:Int, extend:Bool):Bool {
    pointerGesture.granularity = extend ? 1 : clicks;
    var changed = switch pointerGesture.granularity {
      case 2: selectWordAt(position);
      case 3: selectLineAt(position);
      case _: placeCaretAt(position, extend);
    };
    pointerGesture.anchor(selectionStart, selectionEnd);
    return changed;
  }

  internal function extendPointerSelection(position:TextPosition):Bool {
    if (pointerGesture.granularity == 1) return placeCaretAt(position, true);
    var first:Int;
    var last:Int;
    if (pointerGesture.granularity == 2) {
      var word = layout.wordRange(position);
      first = word[0];
      last = word[1];
    } else {
      var line = layout.lineRangeAt(position.offset);
      first = line.start;
      last = line.end;
    }
    var range = pointerGesture.extend(first, last);
    return setAnchoredSelection(TextSelection(range.anchor, range.focus));
  }

  /** Returns 1 for a single click, 2 for a double click, and 3 for a triple click. */
  public function registerPointerClick(position:TextPosition, timestamp:Float,
      x:Float, y:Float):Int {
    ensureLive();
    if (position == null || !finite(timestamp) || !finite(x) || !finite(y)) {
      cancelPointerClick();
      return 1;
    }
    var range = layout.wordRange(position);
    return pointerGesture.register(range[0] + ":" + range[1], timestamp, x, y);
  }

  internal function completePointerClick(x:Float, y:Float):Void pointerGesture.complete(x, y);
  internal function cancelPointerClickIfMoved(x:Float, y:Float):Void pointerGesture.cancelIfMoved(x, y);
  internal function cancelPointerClick():Void pointerGesture.cancel();

  public function dispose():Void {
    history.clear();
    lastHistoryEdit = null;
    if (disposed)
      return;
    renderContent.dispose();
    layout.dispose();
    disposed = true;
  }

  /** Whether the editor has been disposed of. */
  public function isDisposed():Bool
    return disposed;

  function setComposition(start:Int, end:Int):Bool {
    var count = offsets.codepointCount;
    if (start < 0 || end < start || start > count || end > count) {
      return clearComposition();
    }
    if (start == compositionStart && end == compositionEnd)
      return false;
    compositionStart = start;
    compositionEnd = end;
    return true;
  }

  @:allow(haxeon.ui.widgets.text.TextField) function clearComposition():Bool {
    if (compositionStart == -1 && compositionEnd == -1)
      return false;
    compositionStart = -1;
    compositionEnd = -1;
    return true;
  }

  function trimLineBreak(offset:Int, lineStart:Int):Int {
    var result = offset;
    while (result > lineStart) {
      var value = offsets.sliceCodepoints(result - 1, result);
      if (value != "\n" && value != "\r")
        break;
      result--;
    }
    return result;
  }

  function resetVerticalNavigation():Void
    hasDesiredVerticalX = false;

  function clampScrollOffset():Void {
    if (viewportHeight > 0.0) {
      var maximumY = (layout.measure().height - viewportHeight).max(0.0);
      scrollOffsetY = scrollOffsetY.clamp(0.0, maximumY);
      layout.setViewport(scrollOffsetY, viewportHeight);
      var shift = layout.takeScrollShift();
      if (shift != 0.0) {
        var adjustedMax = (layout.measure().height - viewportHeight).max(0.0);
        scrollOffsetY = (scrollOffsetY + shift).clamp(0.0, adjustedMax);
      }
      layout.scrollAnchorY = scrollOffsetY;
    }
    if (paragraphStyle.wrap != TextWrap.None) {
      scrollOffsetX = 0.0;
    } else if (viewportWidth > 0.0) {
      var maximumX = (layout.measure().width - viewportWidth).max(0.0);
      scrollOffsetX = scrollOffsetX.clamp(0.0, maximumX);
    }
  }

  function ensureLive():Void {
    if (disposed)
      throw Exception("Text editor state has been disposed");
  }

  static inline function finite(value:Float):Bool
    return value == value && value - value == 0.0;

  /** Native text services interpret Haxeon's null representation of empty strings as empty UTF-8. */
  public function layoutText():String
    return text == null ? "" : text;


  function semanticsWindowStart():Int {
    if (offsets.codepointCount <= maxFullSemanticsCodepoints) return 0;
    var first = selectionFocus;
    if (compositionStart >= 0 && compositionEnd >= compositionStart)
      first = first.min(compositionStart);
    return (first - semanticsWindowRadius).max(0);
  }

  function semanticsWindowEnd():Int {
    var count = offsets.codepointCount;
    if (count <= maxFullSemanticsCodepoints) return count;
    var last = selectionFocus;
    if (compositionStart >= 0 && compositionEnd >= compositionStart)
      last = last.max(compositionEnd);
    return count.min(last + semanticsWindowRadius);
  }

  /**
	 * Semantics of the editor's text with `role`, `label`, `states` and `actions`: where the window of its document that
	 * it exposes starts, and the selection clamped to that window. The value is read from the editor itself, by revision
	 * (`liveSemantics`), so the text is not assembled here.
	 */
  internal function describeText(role:AccessibilityRole, label:String, states:AccessibilityState,
      actions:AccessibilityAction):Semantics {
    var start = semanticsWindowStart();
    var end = semanticsWindowEnd();
    return Semantics(role, label, states:, actions:, textStart: start,
      selectionStart: start.max(end.min(selectionStart)), selectionEnd: start.max(end.min(selectionEnd)));
  }

  /** What the editor's semantics read while it is shown: its document's exposed text. */
  internal function liveSemantics():LiveSemantics
    return LiveSemantics.ofValue(this, offsets.codepointCount);

  /** The accessible text value: the whole document when small, or a bounded surrounding window when large. */
  public function semanticsValue():String {
    if (offsets.codepointCount <= maxFullSemanticsCodepoints)
      return offsets.text;
    return surroundingText(semanticsWindowRadius, semanticsWindowRadius).text;
  }

  /** Advances when the text or exposed window changes, including when the editor switches to another document. */
  public function semanticsValueRevision():Int {
    var start = semanticsWindowStart();
    var end = semanticsWindowEnd();
    if (offsets != semanticsDocument || offsets.revision != semanticsDocumentRevision
      || start != semanticsWindowStartCached || end != semanticsWindowEndCached) {
      semanticsDocument = offsets;
      semanticsDocumentRevision = offsets.revision;
      semanticsWindowStartCached = start;
      semanticsWindowEndCached = end;
      semanticsRevision++;
    }
    return semanticsRevision;
  }

  static inline function absolute(value:Float):Float
    return value < 0.0 ? -value : value;
}

private class FieldHistoryEdit {
  public final start:Int;
  public final removed:String;
  public var inserted:String;
  public var time:Float;
  public final typing:Bool;
  public final composition:Bool;
  public var composing:Bool;
  public function new(edit:TextEditTransaction, public final before:TextSelection,
      public var after:TextSelection) {
    start = edit.replacementStart;
    removed = edit.replacedText == null ? "" : edit.replacedText;
    inserted = edit.replacementText == null ? "" : edit.replacementText;
    time = PlatformClock.now();
    typing = edit.historyKind == TextEditorHistoryKind.Typing;
    composition = edit.historyKind == TextEditorHistoryKind.Composition;
    composing = edit.hasComposition;
  }
}

/** Anchored selection in absolute document codepoints, retaining direction and caret affinity. */
class TextSelection {
  /** Where the selection started, in document codepoints. */
  public final anchor:Int;
  /** Where it ends, where the caret is; before `anchor` for a backward selection. */
  public final focus:Int;
  /** The caret affinity hit testing gave `anchor`: which side of a line wrap it is on. Opaque; passed back as it is. */
  public final anchorAffinity:Int;
  /** The caret affinity hit testing gave `focus`. Opaque; passed back as it is. */
  public final focusAffinity:Int;

  /** A selection from `anchor` to `focus`. */
  public function new(anchor:Int, focus:Int, anchorAffinity:Int = 0, focusAffinity:Int = 0) {
    if (anchor < 0 || focus < 0) throw Exception("Selection offsets must be non-negative");
    this.anchor = anchor;
    this.focus = focus;
    this.anchorAffinity = anchorAffinity;
    this.focusAffinity = focusAffinity;
  }
}

/** An editing operation that a controlled document owner may consume before widget mutation. */
enum TextEditIntent {
  /** Typing `text` at the selection. */
  Insert(text:String);
  /** Pasting `text` at the selection. */
  Paste(text:String);
  /** Deleting the character before the caret, or the selection. */
  DeleteBackward;
  /** Deleting the character after the caret, or the selection. */
  DeleteForward;
  /** Deleting to the start of the word; `macStyle` follows macOS's word rules. */
  DeleteWordBackward(macStyle:Bool);
  /** Deleting to the end of the word; `macStyle` follows macOS's word rules. */
  DeleteWordForward(macStyle:Bool);
}

/** Source/coalescing policy attached to one edit transaction. */
enum TextEditorHistoryKind {
  /** An edit that undoes on its own. */
  Generic;
  /** Typed text: typing within one word, less than a second apart, undoes as one step. */
  Typing;
  /** Backspacing, which undoes on its own. */
  DeleteBackward;
  /** Forward deletion, which undoes on its own. */
  DeleteForward;
  /** A paste, which undoes on its own. */
  Paste;
  /** A correction the platform made, which undoes on its own. */
  Autocorrect;
  /** An input method's composition: its updates merge, so it undoes as the text it committed. */
  Composition;
}

/** Frame-local text and IME state exposed by an active TextField. */
class TextEditorDiagnostics {
  /** The field's node. */
  public final id:NodeId;
  /** The field's accessible name. */
  public final label:String;
  /** Whether the field has focus. */
  public final focused:Bool;
  /** Where the selection starts, in codepoints. */
  public final selectionStart:Int;
  /** Where the selection ends, in codepoints. */
  public final selectionEnd:Int;
  /** Where the caret is, in codepoints. */
  public final caretOffset:Int;
  /** Where the input method's composition starts, when there is one. */
  public final compositionStart:Int;
  /** Where it ends. */
  public final compositionEnd:Int;
  /** The text being composed. */
  public final compositionText:String;
  /** The caret's rectangle on screen, as the input method is told it; null when hidden. */
  public final caretRect:Null<Rect>;
  /** Whether the platform supports text input on the window. */
  public final platformSupported:Bool;
  /** Whether the platform text editor is active for the field. */
  public final platformActive:Bool;

  /** A snapshot of a field's editing state. */
  public function new(id:NodeId, label:String, focused:Bool, selectionStart:Int,
      selectionEnd:Int, caretOffset:Int, compositionStart:Int, compositionEnd:Int,
      compositionText:String, caretRect:Null<Rect>, platformSupported:Bool,
      platformActive:Bool) {
    this.id = id;
    this.label = label;
    this.focused = focused;
    this.selectionStart = selectionStart;
    this.selectionEnd = selectionEnd;
    this.caretOffset = caretOffset;
    this.compositionStart = compositionStart;
    this.compositionEnd = compositionEnd;
    this.compositionText = compositionText == null ? "" : compositionText;
    this.caretRect = caretRect;
    this.platformSupported = platformSupported;
    this.platformActive = platformActive;
  }
}

/**
 * One atomic editor mutation.
 *
 * All positions are absolute Unicode code-point offsets in the document. A
 * platform adapter must convert its native offset representation before
 * creating this value. A null replacement text is treated as an empty string.
 */
class TextEditTransaction {
  /** Where the replaced range starts, in codepoints. */
  public final replacementStart:CodepointOffset;
  /** Where the replaced range ends, in codepoints. */
  public final replacementEnd:CodepointOffset;
  /** The text put in its place; null deletes the range. */
  public final replacementText:Null<String>;
  /** Where the selection starts afterwards, in codepoints. */
  public final selectionStart:CodepointOffset;
  /** Where the selection ends afterwards, in codepoints. */
  public final selectionEnd:CodepointOffset;
  /** Whether an input method is composing afterwards. */
  public final hasComposition:Bool;
  /** Where the composition starts afterwards, when there is one. */
  public final compositionStart:CodepointOffset;
  /** Where the composition ends afterwards, when there is one. */
  public final compositionEnd:CodepointOffset;
  /** Caret affinity for the resulting selection focus. */
  public final selectionAffinity:Int;
  /** Optional generic clause metadata for the resulting composition. */
  internal final compositionAttributes:Null<Array<TextCompositionSpan>>;
  /** History grouping policy for this transaction. */
  public final historyKind:TextEditorHistoryKind;
  /** Text removed by an applied transaction; null for an unannotated request. */
  public final replacedText:Null<String>;

  internal function new(replacementStart:CodepointOffset, replacementEnd:CodepointOffset,
      replacementText:Null<String>, selectionStart:CodepointOffset,
      selectionEnd:CodepointOffset, ?hasComposition:Bool = false,
      ?compositionStart:CodepointOffset = -1, ?compositionEnd:CodepointOffset = -1,
      ?selectionAffinity:Int = 0,
      ?compositionAttributes:Array<TextCompositionSpan> = null,
      ?historyKind:TextEditorHistoryKind = TextEditorHistoryKind.Generic,
      ?replacedText:Null<String> = null) {
    this.replacementStart = replacementStart;
    this.replacementEnd = replacementEnd;
    this.replacementText = replacementText;
    this.selectionStart = selectionStart;
    this.selectionEnd = selectionEnd;
    this.hasComposition = hasComposition;
    this.compositionStart = compositionStart;
    this.compositionEnd = compositionEnd;
    this.selectionAffinity = selectionAffinity;
    this.compositionAttributes = compositionAttributes;
    this.historyKind = historyKind == null ? TextEditorHistoryKind.Generic : historyKind;
    this.replacedText = replacedText;
  }
}

/**
 * Generic metadata for one IME composition clause.
 *
 * Ranges use absolute Unicode code-point offsets, like TextEditTransaction. The
 * flags describe semantic state only; themes choose how selected and target
 * clauses are painted.
 */
internal class TextCompositionSpan {

  public function new(public final start:CodepointOffset, public final end:CodepointOffset,
      public final selected:Bool = false, public final target:Bool = false) {}
}

/** Shared editor/terminal pointer policy; adapters own text boundaries and storage. */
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
  public function new() {}
  static function finite(value:Float):Bool return value == value && value - value == 0;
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
    anchor: this.last, focus: first
  } : {
    anchor: this.first,
    focus: last
  };
}
