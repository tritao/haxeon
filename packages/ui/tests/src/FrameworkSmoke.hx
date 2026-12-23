// The smoke opens windows and native surfaces, which a Wasm test run has none of.
#if !wasm
import haxeon.ui.Length;
import haxeon.ui.CornerRadii;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.TextField.TextFieldState;
import DockVariantRootTests.DockVariantRootMain;
import haxeon.gpu.SurfaceOptions as GpuSurfaceOptions;
import haxeon.platform.BindingError;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.window.FrameTick;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.Surface;
import haxeon.platform.window.WindowOptions;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.input.TextEdit as PlatformTextEdit;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRangeRect;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.host.UiOverlay;
import nativekit.ffi.NativeKitTypes.WindowOptions as NativeWindowOptions;
import std.builtin.FloatMethods;
import std.test.Expect;
import std.text.StringBuilder;

import haxeon.ui.LayoutSession;
import haxeon.ui.Paint;

import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import haxeon.ui.Color;
import haxeon.ui.Canvas;
import haxeon.ui.DisplayList;
import haxeon.ui.core.RenderNode;
import haxeon.ui.FontCollection;
import haxeon.ui.Image;
import haxeon.ui.Insets;
import haxeon.ui.Path;
import haxeon.ui.Paint.SolidPaint;
import haxeon.ui.icons.IconName;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.Point;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Transform2D;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextDecoration;
import haxeon.ui.core.NativeInputAdapter;
import haxeon.ui.core.RenderNode.CursorShape as UiCursorShape;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Dependencies;
import std.reactive.ReactiveRuntime;
import std.reactive.ObservableSource;
import std.reactive.Signal;
import std.reactive.Derived;
import std.reactive.Effect;
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspaceSnapshot;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.docking.DockWorkspaceInteraction;
import haxeon.ui.editing.EditorDocument;
import haxeon.ui.editing.EditHistory;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyBinding;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.plotting.PlotModel;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.HitTest;
import haxeon.ui.core.InteractionStateStore;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.Shortcut;
import haxeon.ui.semantics.AccessibilityBridge;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.semantics.Semantics.LiveSemantics;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.commands.CommandButton;
import haxeon.ui.widgets.commands.CommandMenu;
import haxeon.ui.widgets.commands.CommandPalette;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Align;
import haxeon.ui.widgets.layout.AppShell;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.Shape;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.ImageView;
import haxeon.ui.widgets.LayeredImageView;
import haxeon.ui.widgets.LayeredImageView.ImageLayer;
import haxeon.ui.widgets.NineSliceView;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.properties.PropertyInspector;
import haxeon.ui.widgets.GpuViewport;
import haxeon.ui.plotting.PlotView;
import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.widgets.text.DefaultTextStyle;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.widgets.text.TextEditorLayout;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.navigation.BottomBar;
import haxeon.ui.widgets.navigation.NavigationController;
import haxeon.ui.widgets.navigation.NavigationStack;
import haxeon.ui.widgets.text.TextField;
import haxeon.editor.TextDocument;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.controls.Spinner;
import haxeon.ui.widgets.controls.Spinner.SpinnerClock;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.collections.TableView;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.controls.Toolbar;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.WindowChrome;
import haxeon.ui.theme.Theme;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.TextRole;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleBuilder;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleResolver;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.EffectChain;
import haxeon.ui.style.VisualEffect;
import haxeon.ui.style.CustomEffect;
import haxeon.ui.style.InkOverflow;
import haxeon.ui.style.Mask;
import haxeon.ui.style.StyleEnvironment;
import haxeon.ui.gestures.GestureRecognizer;
import haxeon.ui.widgets.GestureDetector;
import haxeon.ui.widgets.controls.RadioGroup;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.animation.Animation;
import haxeon.ui.core.UiInspector;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.semantics.AccessibilityAudit;
import AccessibilityContract;
import haxeon.ui.host.UiHostRuntime.UiHostLifecycle;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostError.UiHostStage;
import haxeon.ui.host.UiHostOptions.Capture;
import haxeon.ui.host.UiHostOptions.HostDiagnostics;
import haxeon.ui.host.UiHostRuntime;
import haxeon.ui.host.UiSurfaceBinding;
import haxeon.ui.host.UiApplication;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.core.UiDiagnostics;
import std.time.Instant;

@:access(haxeon.ui.core.TextInputBridge)
@:access(haxeon.platform.event.EventPump)
class FrameworkSmoke {
  @:access(haxeon.ui.core.UiContext) static function decorationNormalizationValid(fonts:FontCollection):Bool {
    var session = LayoutSession.create();
    var context = new UiContext(session, fonts);
    context.diagnose(diagnostics);
    // A wrapper can add decorations to a stock box button. Submission must
    // normalize its native kind before layout reuse compares either frame.
    var undecorated = context.submit(new DecoratedButtonSmoke(false), new LayoutFrame(256, 192));
    if (undecorated.visualKind != LayoutVisualKind.Box)
      throw new Exception("Undecorated button must stay Box");
    if (context.submitted.paintNodes.indexOf(undecorated) >= 0)
      throw new Exception("Plain box entered the painter index");
    context.key(UiEventKind.KeyDown, UiKey.Tab);
    if (context.focus.focusedId == null
      || !context.focus.focusedId.equals(undecorated.id))
      throw new Exception("Tab must enter an unfocused interface");
    var decorated = context.submit(new DecoratedButtonSmoke(true), new LayoutFrame(256, 192));
    if (decorated.visualKind != LayoutVisualKind.Custom)
      throw new Exception("Decorated button must become Custom");
    if (context.submitted.paintNodes.indexOf(decorated) < 0)
      throw new Exception("Decorated box missing from the painter index");
    var outlineCanvas = new Canvas();
    outlineCanvas.fillRect(new Rect(0, 0, 10, 10), Color.fromBytes(255, 0, 0));
    var outlineList = DisplayList.create();
    outlineCanvas.update(outlineList);
    session.setCustomPaint(decorated.id.value, outlineList);
    session.clearCustomPaint(decorated.id.value);
    outlineList.dispose();
    var plainAgain = context.submit(new DecoratedButtonSmoke(false), new LayoutFrame(256, 192));
    if (plainAgain.visualKind != LayoutVisualKind.Box)
      throw new Exception("Removed decoration must restore Box");
    if (context.submitted.paintNodes.indexOf(plainAgain) >= 0)
      throw new Exception("Removed decoration stayed in the painter index");
    if (context.submittingView != null) throw new Exception("A finished submit kept the root it built");
    var released = context.submitted;
    context.releaseRetained();
    // What was kept for the tree holds its nodes, root view and their handlers; a live patch that removes their code is
    // refused while one is reachable, so the release replaces all of it.
    if (context.submitted == released || context.submitted.view != null || context.submitted.paintNodes.length != 0)
      throw new Exception("Released tree kept what was kept for it");
    context.dispose();
    return true;
  }

  /** Unwrapped, a large document shapes only the groups something needs, and the rest are placed exactly where shaping
		them puts them: the layout matches one with every group shaped, wherever its shaped groups are. A group shaped
		above the scroll anchor reports how far it moved the content there. */
  /** A frame whose feedback passes never settle fails naming the code that kept writing what it read. */
  /** The drag over the dock workspace mounted at `root`, which its mount's state holds. */
  static function dockInteraction(ui:UiContext, root:Null<RenderNode>):haxeon.ui.docking.DockWorkspaceInteraction {
    var state = root == null ? null : @:privateAccess ui.buildContext.mountStateOf(root,
      haxeon.ui.docking.DockWorkspace.DockWorkspaceState);
    if (state == null) throw new Exception("No dock workspace is mounted there");
    return @:privateAccess state.interaction;
  }

  static function unsettledFeedbackNamesItsWriter(fonts:FontCollection):Bool {
    var context = new UiContext(null, fonts);
    context.diagnose(diagnostics);
    var message = "";
    try {
      context.submit(new UnsettledRoot(new std.reactive.Signal(0)), new LayoutFrame(200, 100));
    } catch (error:Exception) {
      message = '$error';
    }
    context.dispose();
    return message.indexOf("did not converge") >= 0 && message.indexOf("UnsettledRoot") >= 0;
  }

  static function unwrappedLayoutShapesOnlyWhatIsNeeded(fonts:FontCollection):Bool {
    var value = new StringBuilder();
    for (line in 0...20000) value.append(line % 500
      == 250 ? "é🙂 emoji line " + line + "\n" : "plain unwrapped line " + line + "\n");
    var style = new ParagraphStyle(haxeon.ui.TextStyle.TextWrap.None);
    var editor = new TextEditorState(fonts, value.toString(), null, style);
    editor.updateLayout(600.0);
    var counts = editor.layout.shapedGroups();
    if (counts.total < 100 || counts.shaped
      > 2) throw new Exception("opening an unwrapped document shaped " + counts.shaped + " of " + counts.total
      + " groups");
    var full = new haxeon.ui.widgets.text.TextEditorLayout(fonts, editor.text, 600.0, editor.textStyle, style);
    // A full-document selection across 20,000 virtualized lines stays O(1) by emitting summary rects for unrealized gaps.
    var spanning = full.selectionRects(new TextPosition(0, 0), new TextPosition(editor.text.codePointCount(), 0));
    if (spanning.length == 0 || full.shapedGroups().shaped > 4)
      throw new Exception("a spanning selection over virtualized lines shaped "
        + full.shapedGroups().shaped + " segments");
    function sameAsFull(label:String):Void {
      var actual = editor.layout.visualRows(), expected = full.visualRows();
      if (actual.length
        != expected.length) throw label + ": " + actual.length + " rows, a fully shaped layout has "
        + expected.length;
      for (index in 0...actual.length) {
        var a = actual[index], b = expected[index];
        if (a.start != b.start || a.end != b.end || (a.top - b.top).abs() > 0.001
          || (a.bottom - b.bottom).abs() > 0.001) throw label + ": row " + index + " is "
          + a.start + "-" + a.end + " at " + a.top + ", fully shaped " + b.start + "-" + b.end + " at "
          + b.top;
      }
      if ((editor.layout.measure().height - full.measure().height).abs() > 0.001) throw label
        + ": content height " + editor.layout.measure().height + ", fully shaped " + full.measure().height;
    }
    sameAsFull("as opened");
    // The end of the document: its caret is where the fully shaped layout has it, and only its group was shaped.
    var end = editor.text.codePointCount();
    var a = editor.layout.caret(new TextPosition(end, 0)), b = full.caret(new TextPosition(end, 0));
    if ((a.y - b.y).abs() > 0.001)
      throw new Exception("the caret at the end is at " + a.y + ", fully shaped at " + b.y);
    if (editor.layout.shapedGroups().shaped
      > 3) throw new Exception("reaching the end shaped " + editor.layout.shapedGroups().shaped + " groups");
    // Groups holding emoji, shaped below and above a scroll anchor in the middle.
    var middle = editor.layout.measure().height / 2;
    editor.layout.scrollAnchorY = middle;
    editor.layout.takeScrollShift();
    var before = editor.layout.measure().height;
    for (line in [250, 9750, 19750]) {
      var paragraph = new haxeon.editor.TextDocument(editor.text).paragraphRangeAtIndex(line).start;
      editor.layout.caret(new TextPosition(paragraph, 0));
    }
    var shift = editor.layout.takeScrollShift();
    var moved = editor.layout.measure().height - before;
    if (shift.abs() > moved.abs()
      + 0.001) throw new Exception("shaping moved content above the anchor by " + shift
      + " but the document by only " + moved);
    sameAsFull("after shaping groups across it");
    full.dispose();
    editor.dispose();
    return true;
  }

  /** An editor whose document is edited by its owner, as an edit-intent handler does, relays out only the edit and
		ends where a fresh layout of the same text would; rows stay right across edits, syncs and width changes. */
  static function externalEditsRelayoutCorrectly(fonts:FontCollection):Bool {
    var value = new StringBuilder();
    for (line in 0...300) value.append("é🙂 external " + line + (line % 7
      == 0 ? " with a longer line that wraps at narrow widths" : "") + "\n");
    var document = new haxeon.editor.TextDocument(value.toString());
    var editor = new TextEditorState(fonts, "", null, null, document);
    editor.updateLayout(240.0);
    function sameAsFresh(width:Float, label:String):Void {
      var expected = new TextEditorState(fonts, editor.text);
      expected.updateLayout(width);
      var actual = editor.layout.visualRows(), fresh = expected.layout.visualRows();
      if (actual.length
        != fresh.length) throw label + ": " + actual.length + " rows, a fresh layout has " + fresh.length;
      for (index in 0...actual.length) {
        var a = actual[index], b = fresh[index];
        if (a.start != b.start || a.end != b.end || (a.top - b.top).abs() > 0.001
          || (a.bottom - b.bottom).abs()
          > 0.001) throw label + ": row " + index + " is " + a.start + "-" + a.end + " at "
          + a.top + "-" + a.bottom + ", a fresh layout's is " + b.start + "-" + b.end + " at " + b.top + "-"
          + b.bottom;
      }
      expected.dispose();
    }
    sameAsFresh(240.0, "initial");
    var revision = document.revision;
    // One edit per sync: applied to the paragraphs it touched.
    var edits:Array<{start:Int, end:Int, text:String}> = [
      {start: 0, end: 0, text: "\n"},
      {
        start: document.paragraphRangeAtIndex(40).start,
        end: document.paragraphRangeAtIndex(44).start,
        text: "joined é🙂 "
      },
      {
        start: document.paragraphRangeAtIndex(120).start + 3,
        end: document.paragraphRangeAtIndex(120).start + 3,
        text: "typed"
      },
      {start: document.paragraphRangeAtIndex(200).end, end: document.paragraphRangeAtIndex(201).start, text: ""}
    ];
    for (edit in edits) {
      document.replace(edit.start, edit.end, edit.text);
      if (document.editSince(revision) == null) throw new Exception("a single replacement was not recorded");
      revision = document.revision;
      if (!editor.syncDocument(document)) throw new Exception("an external edit was not synced");
      sameAsFresh(240.0, "after external edit " + edits.indexOf(edit));
    }
    // Two edits before one sync: nothing to apply incrementally, so it lays the document out again.
    document.replace(0, 1, "");
    document.replace(document.codepointCount, document.codepointCount, "tail");
    if (document.editSince(revision) != null) throw new Exception("two replacements were reported as one");
    editor.syncDocument(document);
    sameAsFresh(240.0, "after two edits");
    // A width change reflows every paragraph, so cached rows are measured again.
    editor.updateLayout(520.0);
    sameAsFresh(520.0, "after a width change");
    // The editor's value compares by revision: unchanged without being assembled, changed after an edit.
    var before = LiveSemantics.ofValue(editor, editor.documentLength());
    if (before != LiveSemantics.ofValue(editor, editor.documentLength()))
      throw new Exception("an unchanged editor value compared unequal");
    document.replace(0, 0, "x");
    editor.syncDocument(document);
    var after = LiveSemantics.ofValue(editor, editor.documentLength());
    if (before == after || LiveSemantics.readValue(after, null) != editor.text)
      throw new Exception("an edited editor value compared equal");
    editor.dispose();
    return true;
  }

  /** Internal row measurement must agree with the public decoded native rectangles. */
  static function nativeLineRowsMatch(fonts:FontCollection):Bool {
    var value = "wrapped text with café and several words";
    var style = new TextStyle(), paragraph = new ParagraphStyle(TextWrap.WordCharacter);
    var native = TextLayout.create(fonts, value, 80.0, style, paragraph);
    var editor = new haxeon.ui.widgets.text.TextEditorLayout(fonts, value, 80.0, style, paragraph);
    editor.caret(new TextPosition(0, 0));
    var rectangles = native.lineRects(0, value.codePointCount(), -1.0e30, 1.0e30), rows = editor.visualRows();
    if (rectangles.length < 2
      || rows.length < rectangles.length) throw new Exception("wrapped native lines are missing");
    for (index in 0...rectangles.length) {
      var rect = rectangles[index];
      var hit = native.hitTest(rect.x + rect.width / 2, rect.y + rect.height / 2);
      var range = native.lineRangeAt(hit.offset), row = rows[index];
      if (row.start != range.start || (row.top - rect.y).abs() > 0.001 || (row.bottom
        - (rect.y + rect.height)).abs() > 0.001)
        throw new Exception("editor visual row differs from its native line rectangle");
    }
    editor.dispose();
    native.dispose();
    return true;
  }

  /** Without wrapping, a width change leaves left-aligned groups as they are and moves right-to-left ones. An editor
		resized to each width matches a layout made at that width directly, which never takes the width-change path. */
  static function unwrappedWidthChangesMatchFreshLayout(fonts:FontCollection):Bool {
    var value = new StringBuilder();
    for (line in 0...200) value.append(line == 0 ? "שלום עולם " + line + "\n" : "unwrapped line " + line + "\n");
    var editor = new TextEditorState(fonts, value.toString(), null,
      new ParagraphStyle(haxeon.ui.TextStyle.TextWrap.None));
    // A group that starts with right-to-left text takes that direction, so its start alignment is the right edge.
    var probes = [2, new haxeon.editor.TextDocument(editor.text).paragraphRangeAtIndex(120).start + 3];
    for (width in [600.0, 900.0, 640.0]) {
      editor.updateLayout(width);
      var expected = new haxeon.ui.widgets.text.TextEditorLayout(fonts,
        editor.text,
        width,
        editor.textStyle,
        new ParagraphStyle(haxeon.ui.TextStyle.TextWrap.None));
      var actual = editor.layout.visualRows(), fresh = expected.visualRows();
      if (actual.length != fresh.length)
        throw new Exception("unwrapped rows at width " + width + " differ from a fresh layout");
      for (index in 0...actual.length) if (actual[index].start != fresh[index].start
        || actual[index].end != fresh[index].end || (actual[index].top - fresh[index].top).abs()
        > 0.001)
        throw new Exception("unwrapped row " + index + " at width " + width + " differs from a fresh layout");
      for (offset in probes) {
        var a = editor.layout.caret(new TextPosition(offset, 0)),
          b = expected.caret(new TextPosition(offset, 0));
        if ((a.x - b.x).abs() > 0.001 || (a.y - b.y).abs() > 0.001) throw new Exception("caret at "
          + offset + " for width " + width + " is at " + a.x + ", a fresh layout's at " + b.x);
      }
      // Unwrapped content is as wide as the groups shaped so far; the probes have shaped the same ones in both.
      if ((editor.layout.measure().width - expected.measure().width).abs()
        > 0.001) throw new Exception("unwrapped content width at " + width + " differs from a fresh layout");
      expected.dispose();
    }
    editor.dispose();
    return true;
  }

  static function newlineChunksValid(fonts:FontCollection):Bool {
    var value = new StringBuilder();
    for (line in 0...220) value.append("é🙂 x " + line + "\n");
    var editor = new TextEditorState(fonts, value.toString());
    editor.paragraphStyle = editor.paragraphStyle.withLineHeight(24.0);
    editor.updateLayout(400.0);
    var paintedRanges:Array<Int> = [];
    editor.layout.paintRunProvider = (start, end) -> {
      paintedRanges.push(start);
      paintedRanges.push(end);
      return [];
    };
    var canvas = new Canvas();
    editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, editor.layout.measure().height);
    if (editor.layout.realizedCount != editor.layout.paragraphCount)
      throw new Exception("a small document must keep every line realized");
    canvas.reset();
    for (step in 0...7) {
      var offsets = new haxeon.editor.TextDocument(editor.text);
      var start = step == 0 ? 0 : offsets.paragraphRangeAtIndex(step >= 3 ? 190 : 63).start;
      var end = step == 2 ? offsets.paragraphRangeAtIndex(67).start : start;
      if (step == 5) {
        var many = new StringBuilder();
        for (_ in 0...140) many.append("overflow α🙂\n");
        if (!editor.replace(start, start, many.toString()))
          throw new Exception("multi-line insertion was ignored");
        offsets = new haxeon.editor.TextDocument(editor.text);
        start = offsets.paragraphRangeAtIndex(190).start;
        end = start;
      }
      var inserted = step == 0 ? "\n" : (step == 2 ? "α🙂 joined\n" : (step == 4 ? "ordinary é🙂" : "α\nβ\n"));
      if (step == 6) {
        start = 0;
        end = offsets.codepointCount;
        inserted = "";
      }
      if (!editor.replace(start, end, inserted)) throw new Exception("newline segment replacement was ignored");
      var expected = new TextEditorState(fonts, editor.text);
      expected.paragraphStyle = expected.paragraphStyle.withLineHeight(24.0);
      expected.updateLayout(400.0);
      var actualSize = editor.layout.measure();
      var expectedSize = expected.layout.measure();
      if ((actualSize.height - expectedSize.height).abs() > 0.001
        || (actualSize.width - expectedSize.width).abs()
        > 0.001) throw new Exception("newline segment metrics differ from fresh layout");
      var current = new haxeon.editor.TextDocument(editor.text);
      paintedRanges = [];
      editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, actualSize.height);
      canvas.reset();
      var rangeIndex = 0;
      while (rangeIndex < paintedRanges.length) {
        if (current.paragraphIndexAtOffset(paintedRanges[rangeIndex
          + 1]) - current.paragraphIndexAtOffset(paintedRanges[rangeIndex]) + 1
          > 64) throw new Exception("provider range exceeded the 64-line group bound");
        rangeIndex += 2;
      }
      for (offset in 0...current.codepointCount + 1) {
        var actual = editor.layout.caret(new TextPosition(offset, 0));
        var fresh = expected.layout.caret(new TextPosition(offset, 0));
        if ((actual.x - fresh.x).abs() > 0.001 || (actual.y - fresh.y).abs()
          > 0.001) throw new Exception("newline chunk caret differs at step " + step + " offset " + offset);
      }
      for (paragraph in 0...current.paragraphCount()) {
        var start = current.paragraphRangeAtIndex(paragraph).start;
        var actual = editor.layout.paragraphCaret(paragraph);
        var fresh = expected.layout.caret(new TextPosition(start, 0));
        if ((actual.y - fresh.y).abs() > 0.001
          || (actual.x - fresh.x).abs() > 0.001 || editor.layout.paragraphIndexAtY(actual.y)
          != paragraph) throw new Exception("logical paragraph geometry differs after newline edit");
      }
      expected.dispose();
    }
    editor.dispose();
    return true;
  }

  static function foregroundRangesValid(fonts:FontCollection):Bool {
    var value = new StringBuilder();
    for (_ in 0...150) value.append("é🙂x\n");
    var editor = new TextEditorState(fonts, value.toString());
    editor.updateLayout(200.0);
    var measured = editor.layout.measure();
    var calls = 0;
    var requestedEnd = 0;
    var tint = Color.rgba(1.0, 0.0, 0.0);
    editor.layout.paintRunProvider = (start, end) -> {
      calls++;
      requestedEnd = end;
      return [TextPaintRun(0, 600, TextPaint.colored(tint))];
    };
    var canvas = new Canvas();
    editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, 20.0);
    if (calls != 1 || requestedEnd <= 0 || requestedEnd >= 600) return false;
    tint = Color.rgba(0.0, 1.0, 0.0);
    editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, 20.0);
    var afterColors = editor.layout.measure();
    if (calls != 2 || measured.width != afterColors.width || measured.height != afterColors.height) return false;
    editor.layout.paintRunProvider = (start, end) -> {
      return [TextPaintRun(0, 3, TextPaint.colored(tint)), TextPaintRun(2, 4, TextPaint.colored(tint))];
    };
    var rejected = false;
    try {
      editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, 20.0);
    } catch (_:Exception) {
      rejected = true;
    }
    editor.layout.paintRunProvider = null;
    editor.layout.paint(canvas, Color.rgba(1.0, 1.0, 1.0), 0.0, 20.0);
    editor.dispose();
    return rejected;
  }

  static function decorationRangesValid(fonts:FontCollection):Bool {
    var decorationFonts = FontCollection.create();
    decorationFonts.add(TestFiles.TEXT_FONT);
    decorationFonts.add(TestFiles.EMOJI_FONT, FontFamily.Emoji);
    var editor = new TextEditorState(decorationFonts, "abc🙂def\nxyz");
    editor.updateLayout(200.0);
    var before = editor.layout.measure();
    var color = Color.rgba(0.85, 0.2, 0.2);
    var background = new TextDecoration(1, 5, color, Background);
    var rects = background.rectangles(editor.layout, 0.0, 100.0);
    if (rects.length == 0 || rects[0].x <= 0.0
      || rects[0].width <= 0.0) throw new Exception("decoration range geometry: count="
      + rects.length + (rects.length == 0 ? "" : " x=" + rects[0].x + " width=" + rects[0].width));
    var line = new TextDecoration(0, 0, color, WholeLineBackground);
    var lineRects = line.rectangles(editor.layout, 0.0, 100.0);
    if (lineRects.length != 1 || lineRects[0].x != 0.0
      || lineRects[0].width != 200.0) throw new Exception("whole-line geometry");
    var rangedLine = new TextDecoration(0, 8, color, WholeLineBackground);
    var rangedRects = rangedLine.rectangles(editor.layout, 0.0, 100.0);
    if (rangedRects.length != 1 || rangedRects[0].width != 200.0 || rangedLine.rectangles(editor.layout,
      rangedRects[0].y + rangedRects[0].height,
      100.0).length != 0) throw new Exception("visible whole-line range geometry");
    var underline = new TextDecoration(1, 5, color, Underline);
    var wavy = new TextDecoration(1, 5, color, WavyUnderline);
    var canvas = new Canvas();
    background.paint(canvas, rects, 0.0, 20.0);
    line.paint(canvas, lineRects, 0.0, 20.0);
    underline.paint(canvas, rects, 0.0, 20.0);
    wavy.paint(canvas, rects, 0.0, 20.0);
    var list = DisplayList.create();
    canvas.update(list);
    if (list.info().commandCount <= 0
      || editor.layout.measure().height != before.height)
      throw new Exception("decoration transaction measurement");
    list.dispose();
    canvas.reset();
    var paintCalls = 0;
    var provider = function(start:Int, end:Int):Array<TextDecoration> {
      paintCalls++;
      return [wavy];
    };
    var measurementVersion = editor.renderContent.getVersion();
    editor.configurePresentation(null, provider, 1);
    var geometry = new ResolvedLayoutItem(1,
      1,
      0.0,
      0.0,
      200.0,
      100.0,
      new Rect(0.0, 0.0, 200.0, 100.0),
      new Rect(0.0, 0.0, 200.0, 100.0),
      Transform2D.identity(),
      0.0);
    var painted = editor.renderContent.paint(geometry);
    var decoratedCommands = painted.info().commandCount;
    editor.renderContent.paint(geometry);
    if (paintCalls != 1) throw new Exception("unchanged presentation did not retain its display list");
    editor.configurePresentation(null, provider, 2);
    editor.renderContent.paint(geometry);
    if (paintCalls != 2 || editor.renderContent.getVersion()
      != measurementVersion)
      throw new Exception("presentation revision did not repaint independently of measurement");
    editor.configurePresentation(null, provider, 2);
    editor.renderContent.paint(geometry);
    if (paintCalls != 2) throw new Exception("unchanged presentation revision repainted");
    editor.configurePresentation(null, null, 3);
    if (editor.renderContent.paint(geometry).info().commandCount >= decoratedCommands
      || editor.renderContent.getVersion() != measurementVersion || editor.layout.measure().height
      != before.height)
      throw new Exception("cleared presentation retained decoration commands or changed measurement");
    if (!editor.replace(0, 0, "zz")) throw new Exception("decoration edit application");
    var moved = new TextDecoration(3, 7, color, Underline).rectangles(editor.layout, 0.0, 100.0);
    if (moved.length == 0 || moved[0].x <= rects[0].x) throw new Exception("decoration geometry after edit");
    editor.dispose();
    var value = new StringBuilder();
    for (_ in 0...150) value.append("abc\n");
    var layered = new TextEditorState(decorationFonts, value.toString());
    layered.updateLayout(200.0);
    var calls = 0;
    layered.layout.decorationProvider = (start, end) -> {
      calls++;
      layered.layout.decorationProvider = null;
      return [new TextDecoration(start, start, color, WholeLineBackground)];
    };
    layered.layout.paintDecorations(canvas, true, 0.0, layered.layout.measure().height, 0.0, 200.0);
    canvas.reset();
    layered.dispose();
    decorationFonts.dispose();
    if (calls != 3) throw new Exception("provider snapshot calls: " + calls);
    return true;
  }

  static function clickEvent(time:Float,
      x:Float = 10.0, button:Int = 0):haxeon.ui.core.UiEvent return new haxeon.ui.core.UiEvent(UiEventKind.Click,
    new NodeId(90502),
    x,
    10.0,
    0.0,
    0.0,
    button,
    haxeon.ui.core.UiKey.Unknown,
    haxeon.ui.core.UiEvent.UiModifier.empty(),
    null,
    null,
    0,
    0,
    time);

  static function viewportSelectionGeometryValid(fonts:FontCollection):Bool {
    var lines = [for (index in 0...200) "line " + index + " abc אבג 🙂 é long wrapped content"];
    var document = new TextDocument(lines.join("\n"));
    var layout = new haxeon.ui.widgets.text.TextEditorLayout(fonts,
      document.text,
      96.0,
      new TextStyle(16.0),
      new ParagraphStyle(TextWrap.WordCharacter));
    var valid = true;
    for (reverse in 0...2) {
      var start = new TextPosition(reverse == 0 ? 1 : document.codepointCount - 1, 0);
      var end = new TextPosition(reverse == 0 ? document.codepointCount - 1 : 1, 0);
      var full = layout.selectionRects(start, end);
      for (bounds in [[0.0, 0.0], [0.0, 80.0], [2500.5, 2670.25], [9000.0, 9100.0], [1.0e20, 1.0e21]]) {
        var expected = full.filter(rect -> rect.y < bounds[1]
          && rect.y + rect.height > bounds[0]);
        var actual = layout.selectionRects(start, end, bounds[0], bounds[1]);
        if (actual.length != expected.length) valid = false;
        else for (index in 0...actual.length) {
          var a = actual[index], b = expected[index];
          if ((a.x - b.x).abs() > 0.01 || (a.y - b.y).abs() > 0.01
            || (a.width - b.width).abs() > 0.01 || (a.height - b.height).abs() > 0.01) valid = false;
        }
      }
    }
    layout.dispose();
    if (valid) println("PASS: viewport selection paint geometry matches full bidi/wrapped selection");
    return valid;
  }

  static function cachedSelectionGeometryValid(fonts:FontCollection):Bool {
    var text = "abc אבג 🙂 é xyz\nsecond line";
    var layout = TextLayout.create(fonts, text, 96.0);
    var verify = function():Bool {
      var length = new TextDocument(layout.text).codepointCount;
      layout.selectionRangeRects(new TextPosition(0, 0), new TextPosition(length, 0));
      var fresh = TextLayout.create(fonts, layout.text, layout.width, layout.textStyle, layout.paragraphStyle);
      var valid = true;
      for (reverse in 0...2) {
        var start = new TextPosition(reverse == 0 ? 1 : length - 1, 0);
        var end = new TextPosition(reverse == 0 ? length - 1 : 1, 0);
        var actual = layout.selectionRangeRects(start, end);
        var expected = fresh.selectionRangeRects(start, end);
        if (actual.length != expected.length) valid = false;
        else for (index in 0...actual.length) {
          var a = actual[index], b = expected[index];
          if (a.start != b.start || a.end != b.end
            || a.visualLeftIsStart != b.visualLeftIsStart || (a.x - b.x).abs() > 0.01
            || (a.y - b.y).abs() > 0.01
            || (a.width - b.width).abs() > 0.01 || (a.height - b.height).abs() > 0.01) valid = false;
        }
      }
      fresh.dispose();
      return valid;
    };
    var valid = verify();
    layout.update(text, 48.0, new TextStyle(20.0), new ParagraphStyle(TextWrap.WordCharacter));
    valid = verify() && valid;
    layout.setText("new 🙂 content with wrapping");
    valid = verify() && valid;
    layout.edit(0, 3, "changed", "changed 🙂 content with wrapping");
    valid = verify() && valid;
    layout.dispose();
    return valid;
  }

  /** Every retained layout solve also laid out from scratch and compared. */
  static final diagnostics = {var verified = new UiDiagnostics();
  verified.verifyLayout = true;
  verified;
  };

  public static function checkModifiersAndHoverSelectors():Void {
    var uiModifierMask = (UiModifier.Shift
      | UiModifier.Control | UiModifier.Alt | UiModifier.Super | UiModifier.CapsLock
      | UiModifier.NumLock).rawValue;
    if (uiModifierMask != NativeKit.__hxi_flags_from_native_nk_modifiers(
      -1).rawValue) throw new Exception("UI modifiers must cover the native header's declared bits");

    var hoverSelector = StyleSelector.widget(Button.Kind).state(StyleState.Hovered | StyleState.Disabled);
    var plainButton = new StyleTarget(Button.Kind);
    if (!hoverSelector.matchesWithoutStates(plainButton) || hoverSelector.matches(plainButton)
      || hoverSelector.matchesWithoutStates(new StyleTarget(Text.Kind)))
      throw new Exception("Potential hover rules must match structure without fabricating unknown state bits");
  }

  static function checkKeyboardRouting(context:UiContext):Void {
    var keyboardPump = new EventPump();
    var keyboardSource = new Handle(17);
    var keyboardInput = new NativeInputAdapter(context, keyboardSource);
    var appKeys = 0;
    var observedKeys = 0;
    keyboardInput.attach(keyboardPump);
    var shortcutListener = keyboardPump.listenSource(keyboardSource, _ -> {
      appKeys++;
      return true;
    });
    var keyObserver = keyboardPump.listen(_ -> observedKeys++);
    var letter = PlatformEvent.Key(keyboardSource, nativekit.ffi.NativeKitTypes.Key.R, 0,
      InputAction.Press, nativekit.ffi.NativeKitTypes.Modifiers.empty());
    keyboardPump.dispatch(letter);
    if (appKeys != 0
      || observedKeys != 1) throw new Exception("Focused text did not stop the application shortcut");
    keyboardInput.detach();
    keyboardPump.dispatch(letter);
    if (appKeys != 1
      || observedKeys != 2) throw new Exception("Unhandled key did not reach the application shortcut");
    shortcutListener.dispose();
    keyObserver.dispose();
  }

  public static function checkTextAndGeometry():Int {
    var originalText = new TextStyle(16.0), originalParagraph = new ParagraphStyle(TextWrap.WordCharacter);
    var typographyOverride = new TextStyleOverride(null, Length.px(20.0), null, null, null, TextWrap.None, null,
      Length.px(0.0));
    var mergedText = typographyOverride.applyText(originalText, 16.0);
    var mergedParagraph = typographyOverride.applyParagraph(originalParagraph, mergedText.fontSize, 16.0);
    var replacementText = originalText.withFontSize(30.0);
    var replacementParagraph = originalParagraph.withWrap(TextWrap.Word);
    if (replacementText.fontSize != 30.0
      || replacementParagraph.wrap != TextWrap.Word)
      throw new Exception("Immutable typography replacements were not constructed");
    // A line height of 0 asks for the font's own, which a paragraph style says with null.
    if (mergedText.fontSize != 20.0 || mergedParagraph.wrap != TextWrap.None || mergedParagraph.lineHeight != null)
      throw new Exception("Merged typography must preserve overrides and own its style values");
    if (originalText.fontSize != 16.0 || originalParagraph.wrap != TextWrap.WordCharacter)
      throw new Exception("Typography overrides must leave what they apply to as it was");
    var clickSequence = new haxeon.ui.widgets.collections.TreeView.PointerClickSequence();
    if (clickSequence.register("a",
      clickEvent(1.0)) != 1 || clickSequence.register("a", clickEvent(1.1)) != 2 || clickSequence.register("a",
      clickEvent(1.2)) != 1 || clickSequence.register("b",
      clickEvent(1.3)) != 1 || clickSequence.register("b",
      clickEvent(2.0)) != 1 || clickSequence.register("b",
      clickEvent(2.1, 30.0)) != 1 || clickSequence.register("b",
      clickEvent(2.2, 30.0, 1)) != 1 || clickSequence.register("b",
      clickEvent(2.3, 30.0)) != 1) throw new Exception("pointer double-click boundaries failed");

    if (!hostFrameLifecycleValid()) return 270;
    if (!retainedRectanglesFollowThePaint()) return 278;
    if (!retainedPaintFollowsReads())
      throw new Exception("A retained painter repainted with nothing it read changed, or kept a stale list");
    if (!gpuViewportFitsToView())
      throw new Exception("GPU viewport fitting missed a resize or lost the fitted view on navigation");
    if (!coordinateMathValid()) return 240;
    var anchorIndex = new VirtualExtentIndex(100, 20.0, 40.0, 200.0, 0, 0, 2400.0);
    if (anchorIndex.totalExtent != 2400.0 || anchorIndex.indexAtOffset(200.0) != 10) return 260;
    for (index in 0...10) anchorIndex.setExtent(index, 30.0);
    if (anchorIndex.startOffset(10) != 300.0 || anchorIndex.startOffset(10) + (200.0 - 200.0) != 300.0) return 261;
    var fonts = FontCollection.create();
    fonts.add(TestFiles.TEXT_FONT);
    if (!cachedSelectionGeometryValid(fonts)) return 1040;
    if (!viewportSelectionGeometryValid(fonts)) return 1041;
    // Visual affinity positions name a glyph; range tags name logical insertion offsets.
    var affinityLayout = TextLayout.create(fonts, "abc", 100.0);
    var affinityStart = new TextPosition(0, 2), affinityEnd = new TextPosition(2, 2);
    if (affinityLayout.offsetFromPosition(affinityStart) != 1
      || affinityLayout.offsetFromPosition(affinityEnd) != 3) return 1021;
    // Warm canonical entries before querying distinct visual-affinity endpoints.
    affinityLayout.selectionRangeRects(new TextPosition(0, 0), new TextPosition(3, 0));
    var affinityRects = affinityLayout.selectionRangeRects(affinityStart, affinityEnd);
    var reversedAffinityRects = affinityLayout.selectionRangeRects(affinityEnd, affinityStart);
    if (affinityRects.length != 2 || reversedAffinityRects.length != 2) return 1022;
    var affinityCaret = affinityLayout.caret(affinityStart);
    if ((affinityRects[0].x - affinityCaret.x).abs() > 0.1) return 1023;
    for (index in 0...affinityRects.length) {
      var rect = affinityRects[index], reverse = reversedAffinityRects[index];
      if (rect.start != index + 1 || rect.end != index + 2 || reverse.start != rect.start
        || reverse.end != rect.end
        || (reverse.x - rect.x).abs() > 0.1 || (reverse.width - rect.width).abs() > 0.1) return 1024;
    }
    affinityLayout.dispose();
    var affinityEditor = new TextEditorState(fonts, "abc\nabc");
    affinityEditor.updateLayout(100.0);
    affinityEditor.placeCaretAt(new TextPosition(0, 2), false);
    affinityEditor.placeCaretAt(new TextPosition(6, 2), true);
    for (_ in 0...2) {
      var rects = affinityEditor.layout.selectionRangeRects(affinityEditor.anchorPosition(),
        affinityEditor.focusPosition());
      if (rects.length == 0) return 1025;
      for (rect in rects) if (rect.start < affinityEditor.selectionStart
        || rect.end > affinityEditor.selectionEnd) return 1026;
    }
    affinityEditor.dispose();
    var boundaryText = "";
    for (_ in 0...128) boundaryText += "abc\n";
    var boundaryEditor = new TextEditorState(fonts, boundaryText + "abc");
    boundaryEditor.updateLayout(100.0);
    boundaryEditor.placeCaretAt(new TextPosition(255, 2), false);
    boundaryEditor.placeCaretAt(new TextPosition(258, 2), true);
    var boundaryRects = boundaryEditor.layout.selectionRangeRects(boundaryEditor.anchorPosition(),
      boundaryEditor.focusPosition());
    // The model retains the preceding newline; only the three visible letters have rectangles.
    if (boundaryRects.length != 3
      || boundaryEditor.selectionStart != 255 || boundaryEditor.selectionEnd != 259) return 1027;
    for (rect in boundaryRects) if (rect.start < 256 || rect.end > 259) return 1028;
    boundaryEditor.dispose();

    if (!newlineChunksValid(fonts)) return 310;
    if (!unwrappedLayoutShapesOnlyWhatIsNeeded(fonts))
      throw new Exception("unwrapped layout shaped more than it needed or placed unshaped groups wrongly");
    if (!unsettledFeedbackNamesItsWriter(fonts))
      throw new Exception("A frame whose feedback did not settle did not name what kept writing");
    if (!externalEditsRelayoutCorrectly(fonts)) return 311;
    if (!unwrappedWidthChangesMatchFreshLayout(fonts)) return 312;
    var wide = new TextEditorState(fonts, "a long line of unwrapped source code", null,
      new ParagraphStyle(TextWrap.None));
    wide.updateLayout(60.0);
    wide.setViewportWidth(60.0);
    wide.placeCaret(wide.text.codePointCount(), false);
    if (!wide.ensureCaretVisible(60.0) || wide.scrollOffsetX <= 0.0)
      throw new Exception("End should reveal the caret on an unwrapped line");
    wide.placeCaret(0, false);
    if (!wide.ensureCaretVisible(60.0) || wide.scrollOffsetX != 0.0)
      throw new Exception("Home should reveal the beginning of the line");
    wide.dispose();
    if (!nativeLineRowsMatch(fonts)) return 313;
    if (!foregroundRangesValid(fonts)) return 308;
    if (!decorationRangesValid(fonts)) return 309;
    if (!hostRuntimeLifecycleValid(fonts)) return 272;
    if (!hostFlagsRefineDiagnostics())
      throw new Exception("the host's flags did not refine the application's diagnostics as they should");
    if (!detachedHostContextValid(fonts)) return 503;
    if (!revealAfterExpansionValid(fonts)) return 504;
    var rtlLayout = TextLayout.create(fonts,
      "א",
      80.0,
      null,
      new ParagraphStyle(TextWrap.Word, TextAlignment.Start, null, TextDirection.Rtl));
    var rtlGeometry = rtlLayout.selectionRangeRects(new TextPosition(0, 0), new TextPosition(1, 0));
    if (rtlGeometry.length != 1 || rtlGeometry[0].visualLeftIsStart) {
      rtlLayout.dispose();
      return 276;
    }
    rtlLayout.dispose();
    var longText = new StringBuilder();
    for (_ in 0...1000) longText.append("x");
    var clippingEditor = new TextEditorState(fonts, longText.toString());
    clippingEditor.updateLayout(100.0);
    var visibleGeometry = clippingEditor.layout.selectionRangeRects(new TextPosition(0, 0),
      new TextPosition(1000, 0),
      0.0,
      24.0);
    if (visibleGeometry.length == 0 || visibleGeometry.length >= 1000) {
      clippingEditor.dispose();
      return 277;
    }
    clippingEditor.dispose();
    if (!decorationNormalizationValid(fonts)) return 1030;
    fonts.dispose();
    return 0;
  }

  public static function checkFramework():Int {
    var fonts = FontCollection.create();
    fonts.add(TestFiles.TEXT_FONT);
    var session = LayoutSession.create();
    var context = new UiContext(session, fonts);
    var rc = checkFrameworkCoreAndTextFields(fonts, context);
    if (rc != 0) return rc;
    rc = checkFrameworkEditingAndControls(fonts, context);
    if (rc != 0) return rc;
    rc = checkFrameworkCanvasAndEvents(context);
    if (rc != 0) return rc;
    rc = checkFrameworkScrollingAndLists(context);
    if (rc != 0) return rc;
    rc = checkFrameworkTreesMenusAndTabs(context);
    if (rc != 0) return rc;
    var theme = new Theme();
    rc = checkFrameworkThemesAndStylesheets(context, theme);
    if (rc != 0) return rc;
    rc = checkFrameworkRolesSplitsAndCache(context, theme);
    if (rc != 0) return rc;
    rc = checkFrameworkWidgetsAndReactive(fonts, context);
    if (rc != 0) return rc;
    fonts.dispose();
    return 0;
  }

  private static function checkFrameworkCoreAndTextFields(fonts:FontCollection, context:UiContext):Int {
    context.diagnose(diagnostics);
    MenuInteractionChecks.run(context);
    if (!retainedStateUsageValid()) return 305;
    checkNavigationThemeSwap(fonts);
    if (!themeSwapChangesStyleRevision()) return 306;
    if (!signalsTrackOnlyReaders()) return 307;
    if (!observableFieldsTrackIndependently()) return 310;
    if (!reactiveValuesRecomputeWithoutGlitches()) return 308;
    if (!interactionChangesReuseStorage()) return 309;
    if (!propertyInputContrastValid(fonts)) return 301;
    if (!defaultTextFieldContrastValid(fonts)) return 303;
    if (!textFieldDefaultStyleRefines(fonts))
      throw new Exception("a field styled from TextField.defaultStyle lost the defaults it kept");
    if (!localDefaultValueOverridesTheme(fonts))
      throw new Exception("a widget style's default-equal value did not override the theme's rule");
    if (!tabHierarchyValid(fonts)) return 302;
    if (context.buildContext.fonts != fonts) return 30;
    if (!commandHistoryValid(context)) return 230;
    if (!transientWidgetLifetimeValid(context)) throw new Exception("transient widget lifetime regression");
    if (!externalScrollbarValid(context)) throw new Exception("external scrollbar placement or input regression");
    if (!scrollbarVisibilityValid(context)) throw new Exception("scrollbar visibility regression");
    if (!smoothScrollValid(context)) throw new Exception("smooth scrolling motion or lifetime regression");
    if (!sidebarValid(context)) throw new Exception("sidebar registry, persistence or lazy provider regression");
    sidebarOrder();
    DockPresentationChecks.run(context);
    if (!dockWorkspaceValid(context)) return 231;
    if (!dockPaneVariantsValid(context))
      throw new Exception("retained dock pane variants lost a tab, callback or moved panel");
    if (!dockPanelStateFollowsPanel(context))
      throw new Exception("a dock panel's state was rebuilt when the layout around it changed, or kept after it closed");
    var emptyEditor = new TextEditorState(fonts, "");
    if (emptyEditor.text.codePointCount() != 0) return 38;
    emptyEditor.dispose();
    var editor = new TextEditorState(fonts, "á🙂");
    var surrounding = editor.surroundingText(2048, 2048);
    if (surrounding.text != "á🙂" || surrounding != editor.surroundingText(2048,
      2048)) throw new Exception("unchanged surrounding text did not retain its window");
    // A large selection does not grow the window: it stays around the caret and reports the selection clamped into it.
    var long = new TextEditorState(fonts, ("").padEnd(10000, "x"));
    long.setSelection(0, 10000);
    var bounded = long.surroundingText(2048, 2048);
    if (bounded.start != 10000 - 2048
      || bounded.end != 10000 || bounded.text.codePointCount() != 2048 || bounded.selectionStart != bounded.start
      || bounded.selectionEnd != 10000)
      throw new Exception("a large selection's text-input window was not bounded around the caret");
    long.setSelection(4000, 4100);
    var whole = long.surroundingText(2048, 2048);
    if (whole.start != 4100 - 2048 || whole.end != 4100 + 2048 || whole.selectionStart != 4000
      || whole.selectionEnd != 4100)
      throw new Exception("a selection within the text-input bounds was not reported whole");
    long.dispose();
    if (editor.text.codePointCount() != 3) return 32;
    if (!editor.text.startsWith("á")) return 34;
    if (!editor.moveCaret(-1, false) || editor.selectionFocus != 2) return 35;
    if (!editor.deleteForward() || editor.text != "á") return 36;
    if (editor.surroundingText(2048, 2048).text != "á")
      throw new Exception("surrounding text cache retained deleted Unicode text");
    if (!editor.deleteBackward() || editor.text != "") return 37;
    editor.insert("hi");
    var composition = new PlatformTextEdit(TextEditAction.Compose,
      "á",
      2,
      2,
      4,
      4,
      2,
      4,
      1,
      nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Composition);
    if (!editor.applyTextEdit(composition)
      || editor.text != "hiá" || editor.selectionEnd != 4 || editor.selectionFocusAffinity != 1
      || editor.compositionStart != 2 || editor.compositionEnd != 4 || editor.lastEditTransaction == null
      || editor.lastEditTransaction.historyKind != TextEditorHistoryKind.Composition) return 33;
    var compositionGeometry = editor.compositionRangeRects();
    if (compositionGeometry.length != 1
      || compositionGeometry[0].start != 2 || compositionGeometry[0].end != 4) return 275;
    var publishedRects:Array<Float> = [];
    var inputRects = [new TextRangeRect(0, 1, 2.0, 3.0, 4.0, 5.0)];
    haxeon.ui.core.TextInputBridge.rememberRects(inputRects, publishedRects);
    if (!haxeon.ui.core.TextInputBridge.matchesRects(inputRects,
      publishedRects)) throw new Exception("Unchanged input geometry should reuse its published snapshot");
    inputRects[0] = new TextRangeRect(0, 1, 3.0, 3.0, 4.0, 5.0);
    if (haxeon.ui.core.TextInputBridge.matchesRects(inputRects,
      publishedRects)) throw new Exception("Moving input geometry must invalidate the published snapshot");
    inputRects[0] = new TextRangeRect(0, 1, 2.0, 3.0, 4.0, 5.0, false);
    if (haxeon.ui.core.TextInputBridge.matchesRects(inputRects,
      publishedRects) || haxeon.ui.core.TextInputBridge.matchesRects([],
      publishedRects)) throw new Exception("Direction changes and cleared selections must be published");
    haxeon.ui.core.TextInputBridge.rememberRects(null, publishedRects);
    if (!haxeon.ui.core.TextInputBridge.matchesRects([],
      publishedRects)) throw new Exception("Empty input geometry should reuse its published snapshot");
    var nativeDeleteEditor = new TextEditorState(fonts, "ab");
    var nativeDelete = new PlatformTextEdit(TextEditAction.Delete,
      null,
      1,
      2,
      1,
      1,
      -1,
      -1,
      1,
      nativekit.ffi.NativeKitTypes.TextEditHistoryKind.DeleteBackward);
    if (!nativeDeleteEditor.applyTextEdit(nativeDelete) || nativeDeleteEditor.text != "a"
      || nativeDeleteEditor.selectionFocusAffinity != 1 || nativeDeleteEditor.lastEditTransaction == null
      || nativeDeleteEditor.lastEditTransaction.historyKind != TextEditorHistoryKind.DeleteBackward) return 274;
    nativeDeleteEditor.dispose();
    editor.dispose();
    var provisionalEditor = new TextEditorState(fonts, "abcdefghijklmnopqrstuv");
    var unconstrained = provisionalEditor.layout.measure();
    if (unconstrained.width < 100.0 || unconstrained.height > 50.0) return 501;
    provisionalEditor.updateLayout(25.0);
    if (provisionalEditor.layout.measure().height < unconstrained.height * 3.0
      || provisionalEditor.selectionFocus != 22) return 502;
    provisionalEditor.dispose();
    // Layout measures content at widths it may not keep; a wide probe fits the text in fewer lines, but only the
    // resolved width decides where a scrolled viewport can be.
    var tailEditor = new TextEditorState(fonts, "a log line that wraps into several rows when the field is narrow");
    tailEditor.updateLayout(60.0);
    tailEditor.setViewportHeight(30.0);
    tailEditor.scrollToEnd();
    var tailOffset = tailEditor.scrollOffsetY;
    if (tailOffset <= 0.0) return 506;
    var wideProbe = @:privateAccess new haxeon.ui.LayoutContent.LayoutMeasureConstraints(0.0, 4000.0, 0.0, 1.0e30);
    tailEditor.renderMeasurement.measure(wideProbe);
    tailEditor.updateLayout(60.0);
    if (tailEditor.scrollOffsetY != tailOffset) return 507;
    tailEditor.dispose();
    var blinkEditor = new TextEditorState(fonts, "caret");
    blinkEditor.focused = true;
    blinkEditor.resetCaretBlink(10.0);
    if (!blinkEditor.isCaretVisible(10.49)
      || blinkEditor.isCaretVisible(10.5) || !blinkEditor.isCaretVisible(11.0)) return 225;
    if ((blinkEditor.nextCaretBlinkTime(10.49) - 10.5).abs() > 0.0001
      || (blinkEditor.nextCaretBlinkTime(10.5) - 11.0).abs() > 0.0001) return 304;
    blinkEditor.focused = false;
    if (blinkEditor.isCaretVisible(11.1) || blinkEditor.nextCaretBlinkTime(11.1) >= 0.0) return 226;
    blinkEditor.dispose();
    var editedValue = "";
    var submittedValue = "";
    var emptyField = new TextField("", _ -> {}, null, "Empty message",
      placeholder: "Type a message…");
    var emptyRoot = context.submit(new Keyed("empty-entry", emptyField), new LayoutFrame(256.0, 192.0));
    if (emptyRoot.semantics == null || emptyRoot.accessibleValue() != ""
      || emptyRoot.children[0].children[0].text != "Type a message…") return 39;
    var searchChange = "unchanged";
    var search = new SearchField("query", next -> searchChange = next, null, "Search components…");
    var searchRoot = context.submit(new Keyed("search", search), new LayoutFrame(256.0, 38.0));
    // One text field: the search icon is its leading accessory and the clear button its trailing one.
    var searchIcon = searchRoot.children[0];
    var searchClearSemantics:Semantics = cast searchRoot.children[2].semantics;
    if (searchRoot.children.length != 3 || searchIcon.visualKind != LayoutVisualKind.Custom
      || searchIcon.hitTestSelf || searchRoot.semantics == null
      || searchRoot.semantics.role != AccessibilityRole.TextField
      || searchRoot.semantics.label != "Search components…"
      || searchClearSemantics.label != "Clear search") return 227;
    var searchInput:ResolvedLayoutItem = cast searchRoot.resolved;
    var searchIconBounds:ResolvedLayoutItem = cast searchIcon.resolved;
    var clearButton = searchRoot.children[2];
    var clearBounds:ResolvedLayoutItem = cast clearButton.resolved;
    var clearIconBounds:ResolvedLayoutItem = cast clearButton.children[0].resolved;
    if (clearButton.children.length != 1 || !nearPixel(searchIconBounds.y + searchIconBounds.height / 2.0,
      searchInput.y + searchInput.height / 2.0) || !nearPixel(searchInput.y + searchInput.height / 2.0,
      clearBounds.y + clearBounds.height / 2.0) || !nearPixel(clearIconBounds.y + clearIconBounds.height / 2.0,
      clearBounds.y + clearBounds.height / 2.0) || !nearPixel(clearIconBounds.x + clearIconBounds.width / 2.0,
      clearBounds.x + clearBounds.width / 2.0)
      || clearBounds.x + clearBounds.width > searchInput.x + searchInput.width) return 227;
    if (!context.accessibilityAction(searchRoot.children[2].id.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate,
      null,
      -1,
      -1,
      1) || searchChange != "") return 228;
    // The caller controls the query: it describes the field again with what the clear reported.
    searchRoot = context.submit(new Keyed("search",
      new SearchField(searchChange, next -> searchChange = next, null,
      "Search components…")), new LayoutFrame(256.0, 38.0));
    if (searchRoot.children.length != 2
      || searchRoot.children[1].children[0].text != "Search components…") return 229;
    var fieldDiagnostics:Null<TextEditorDiagnostics> = null;
    var field = new TextField("hello", next -> {
      editedValue = next;
    }, null, "Message", onSubmit: next -> submittedValue = next, onDiagnostics: next -> fieldDiagnostics = next);
    var fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    if (fieldRoot.children.length != 1 || fieldRoot.children[0].visualKind != LayoutVisualKind.Box
      || fieldRoot.children[0].children.length != 1 || fieldRoot.children[0].children[0].visualKind
      != LayoutVisualKind.Text || fieldRoot.children[0].children[0].text != "hello"
      || fieldRoot.children[0].children[0].style.zIndex != 1) return 201;
    if (fieldRoot.semantics == null || fieldRoot.semantics.role != AccessibilityRole.TextField
      || fieldRoot.semantics.label != "Message" || !fieldRoot.focusable) return 40;
    var fieldState:TextFieldState = context.mountState(fieldRoot.id, TextFieldState);
    var fieldEditor:TextEditorState = cast fieldState.editor;
    if (!context.focusWidget(fieldRoot.id)) return 41;
    checkKeyboardRouting(context);
    if (fieldDiagnostics == null
      || !fieldDiagnostics.focused || fieldDiagnostics.selectionStart != 5 || fieldDiagnostics.selectionEnd != 5
      || fieldDiagnostics.caretOffset != 5 || fieldDiagnostics.caretRect == null) return 209;
    var applicationArrows = 0;
    for (key in [UiKey.Left, UiKey.Right, UiKey.Up, UiKey.Down]) {
      for (extend in [false, true]) {
        var modifiers = UiModifier.Control | UiModifier.Alt | (extend ? UiModifier.Shift : UiModifier.empty());
        var id = "test.application-arrow-" + key + "-" + modifiers;
        context.commands.register(new Command(id,
          "Application navigation",
          () -> applicationArrows++,
          new Shortcut(key, modifiers)));
        context.key(UiEventKind.KeyDown, key, modifiers);
        context.commands.unregister(id);
        if (fieldEditor.selectionStart != 5
          || fieldEditor.selectionEnd != 5)
          throw new Exception("application arrow chord changed text selection");
      }
    }
    if (applicationArrows != 8) throw new Exception("text field swallowed application arrow shortcuts");
    var historyDocument = new TextDocument("");
    var historyField = new TextField(document: historyDocument);
    var historyRoot = context.submit(new Keyed("field-history", historyField), new LayoutFrame(256.0, 192.0));
    var historyState:TextFieldState = context.mountState(historyRoot.id, TextFieldState);
    var historyEditor:TextEditorState = cast historyState.editor;
    if (!context.focusWidget(historyRoot.id)) throw new Exception("history field did not focus");
    var historyModifier =
    #if (mac || ios)
    UiModifier.Super
    #else
    UiModifier.Control
    #end
    ;
    var leakedUndo = 0;
    context.commands.register(new Command("field-history-global-undo",
      "Global undo",
      () -> leakedUndo++,
      new Shortcut(UiKey.Z, historyModifier)));
    for (letter in ["a", "b", "c"]) context.text(UiEventKind.TextInput, letter);
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != ""
      || leakedUndo != 0) throw new Exception("typing did not undo as a field-local group");
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier | UiModifier.Shift);
    if (historyDocument.text != "abc") throw new Exception("shift-Z redo failed");
    historyEditor.insert(" pasted", TextEditorHistoryKind.Paste);
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != "abc") throw new Exception("paste merged with typing history");
    context.key(UiEventKind.KeyDown, UiKey.Y, historyModifier);
    if (historyDocument.text != "abc pasted") throw new Exception("Y redo failed");
    context.key(UiEventKind.KeyDown, UiKey.Backspace,
    #if (mac || ios)
    UiModifier.Alt
    #else
    UiModifier.Control
    #end
    );
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != "abc pasted") throw new Exception("word deletion did not undo separately");
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    context.text(UiEventKind.TextInput, "!");
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier | UiModifier.Shift);
    if (historyDocument.text != "abc!") throw new Exception("new typing did not clear redo");
    historyEditor.placeCaret(1, false);
    context.text(UiEventKind.TextInput, "X");
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != "abc!"
      || historyEditor.selectionFocus != 1) throw new Exception("navigation did not split typing history");
    context.submit(new Keyed("field-history", new TextField(document: historyDocument, readOnly: true)),
      new LayoutFrame(256.0, 192.0));
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != "abc!"
      || leakedUndo != 0) throw new Exception("read-only undo changed text or escaped to application");
    historyDocument.replace(0, historyDocument.codepointCount, "fresh");
    context.submit(new Keyed("field-history", historyField), new LayoutFrame(256.0, 192.0));
    context.key(UiEventKind.KeyDown, UiKey.Z, historyModifier);
    if (historyDocument.text != "fresh") throw new Exception("external replacement retained stale field history");
    var selectionHistory = new TextEditorState(fonts, "a🙂bc");
    selectionHistory.setAnchoredSelection(new TextSelection(3, 1));
    selectionHistory.replace(1, 3, "X");
    if (!selectionHistory.undo() || selectionHistory.text != "a🙂bc" || selectionHistory.selectionAnchor != 3
      || selectionHistory.selectionFocus != 1)
      throw new Exception("undo did not restore a reversed Unicode selection");
    selectionHistory.dispose();
    var compositionHistory = new TextEditorState(fonts, "");
    compositionHistory.applyTransaction(new TextEditTransaction(0,
      0,
      "a",
      1,
      1,
      true,
      0,
      1,
      0,
      null,
      TextEditorHistoryKind.Composition));
    compositionHistory.applyTransaction(new TextEditTransaction(0,
      1,
      "あ",
      1,
      1,
      true,
      0,
      1,
      0,
      null,
      TextEditorHistoryKind.Composition));
    compositionHistory.applyTransaction(new TextEditTransaction(0,
      1,
      "あい",
      2,
      2,
      false,
      -1,
      -1,
      0,
      null,
      TextEditorHistoryKind.Composition));
    if (!compositionHistory.undo() || compositionHistory.text != "" || !compositionHistory.redo()
      || compositionHistory.text != "あい") throw new Exception("IME composition did not undo as one edit");
    compositionHistory.dispose();
    context.commands.unregister("field-history-global-undo");
    var wordDocument = new TextDocument("café hello");
    var wordField = new TextField(document: wordDocument);
    var wordRoot = context.submit(new Keyed("word-delete-field", wordField), new LayoutFrame(256.0, 192.0));
    var wordState:TextFieldState = context.mountState(wordRoot.id, TextFieldState);
    var wordDeleteEditor:TextEditorState = cast wordState.editor;
    if (!context.focusWidget(wordRoot.id)) throw new Exception("word deletion field did not focus");
    var wordModifier =
    #if (mac || ios)
    UiModifier.Alt
    #else
    UiModifier.Control
    #end
    ;
    context.key(UiEventKind.KeyDown, UiKey.Backspace, wordModifier);
    if (wordDocument.text != "café ") throw new Exception("word backspace did not delete the preceding word");
    context.key(UiEventKind.KeyDown, UiKey.Backspace);
    if (wordDocument.text != "café") throw new Exception("plain backspace stopped deleting one grapheme");
    wordDeleteEditor.placeCaret(0, false);
    context.key(UiEventKind.KeyDown, UiKey.Delete, wordModifier);
    if (wordDocument.text != "") throw new Exception("word delete did not delete Unicode text ahead");
    context.key(UiEventKind.KeyDown, UiKey.Backspace, wordModifier);
    if (wordDocument.text != "") throw new Exception("word deletion at document boundary changed text");
    wordDocument.replace(0, 0, "first last");
    context.submit(new Keyed("word-delete-field", wordField), new LayoutFrame(256.0, 192.0));
    wordDeleteEditor.setSelection(0, 5);
    context.key(UiEventKind.KeyDown, UiKey.Backspace, wordModifier);
    if (wordDocument.text != " last") throw new Exception("word deletion expanded an existing selection");
    context.submit(new Keyed("word-delete-field", new TextField(document: wordDocument, readOnly: true)),
      new LayoutFrame(256.0, 192.0));
    context.key(UiEventKind.KeyDown, UiKey.Delete, wordModifier);
    if (wordDocument.text != " last") throw new Exception("word deletion changed a read-only field");
    var sharedDocument = new TextDocument("start");
    var sharedEdit:Null<TextEditTransaction> = null;
    var sharedField = new TextField(document: sharedDocument,
      onEdit: edit -> sharedEdit = edit);
    var sharedRoot = context.submit(new Keyed("shared-document-field", sharedField),
      new LayoutFrame(256.0, 192.0));
    var sharedEditorState:TextFieldState = context.mountState(sharedRoot.id, TextFieldState);
    var sharedEditor:TextEditorState = cast sharedEditorState.editor;
    if (sharedEditor.text != "start" || sharedEditor.layout.text != "start") return 298;
    if (!context.focusWidget(sharedRoot.id)) return 292;
    context.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
    context.text(UiEventKind.TextInput, "á🙂");
    if (sharedDocument.text != "á🙂" || sharedField.value != "" || sharedEdit == null
      || sharedEdit.replacementStart != 0 || sharedEdit.replacementEnd != 5
      || sharedEdit.replacementText != "á🙂"
      || sharedEdit.replacedText != "start" || sharedEdit.selectionEnd != 3) return 293;
    sharedRoot = context.submit(new Keyed("shared-document-field", sharedField), new LayoutFrame(256.0, 192.0));
    var sharedSemantics = sharedRoot.semantics,
      sharedValue = LiveSemantics.readValue(sharedRoot.liveSemantics, null);
    if (sharedSemantics == null || sharedValue != "á🙂"
      || LiveSemantics.readDocumentLength(sharedRoot.liveSemantics, sharedValue) != 3) return 294;
    context.text(UiEventKind.TextEdit, null,
      UiEventData.Composition(new PlatformTextEdit(TextEditAction.Compose, "x", 2, 2, 3, 3, 2, 3)));
    if (sharedDocument.text != "áx🙂" || sharedEdit == null || sharedEdit.replacementStart != 2
      || sharedEdit.replacementEnd != 2 || sharedEdit.replacementText != "x" || sharedEdit.replacedText != ""
      || !sharedEdit.hasComposition || sharedEdit.compositionStart != 2
      || sharedEdit.compositionEnd != 3) return 214;
    sharedRoot = context.submit(new Keyed("shared-document-field", sharedField), new LayoutFrame(256.0, 192.0));
    if (sharedEditor.layout.text != sharedDocument.text
      || sharedEditor.compositionStart != 2 || sharedEditor.compositionEnd != 3) return 215;
    context.text(UiEventKind.TextEdit, null,
      UiEventData.Composition(new PlatformTextEdit(TextEditAction.Commit, "x", 2, 3, 3, 3, -1, -1)));
    if (sharedDocument.text != "áx🙂" || sharedEditor.compositionStart != -1) return 216;
    sharedDocument.replace(0, sharedDocument.codepointCount, "external update");
    context.submit(new Keyed("shared-document-field", sharedField), new LayoutFrame(256.0, 192.0));
    if (sharedEditor.text != "external update"
      || sharedEditor.selectionEnd > sharedDocument.codepointCount) return 295;
    var controlledDocument = new TextDocument("a🙂bc");
    var controlledSelection = new std.reactive.Signal(new TextSelection(4, 1));
    var editDelivered = false;
    var callbackOrdered = true;
    function controlled(?onEditIntent:(TextEditIntent, TextEditorLayout) -> Bool):TextField
      return new TextField(document: controlledDocument,
        onEdit: _ -> editDelivered = true,
        onSelectionChange: next -> {
          if (controlledDocument.text == "ax" && !editDelivered) callbackOrdered = false;
          controlledSelection.value = next;
        }, onEditIntent:, selectionProvider: () -> controlledSelection.value);
    var controlledField = controlled();
    var controlledRoot = context.submit(controlledField, new LayoutFrame(256.0, 192.0));
    var controlledState:TextFieldState = context.mountState(controlledRoot.id, TextFieldState);
    var controlledEditor:TextEditorState = cast controlledState.editor;
    if (controlledEditor.selectionAnchor != 4 || controlledEditor.selectionFocus != 1) return 340;
    context.focusWidget(controlledRoot.id);
    context.text(UiEventKind.TextInput, "x");
    if (controlledDocument.text != "ax" || !callbackOrdered
      || !editDelivered || controlledSelection.value.anchor != 2
      || controlledSelection.value.focus != 2) return 341;
    context.submit(controlledField, new LayoutFrame(256.0, 192.0));
    if (controlledEditor.selectionFocus != 2) return 342;
    controlledSelection.value = new TextSelection(0, 0);
    context.submit(controlledField, new LayoutFrame(256.0, 192.0));
    context.key(UiEventKind.KeyDown, UiKey.Right, UiModifier.Shift);
    if (controlledSelection.value.anchor != 0 || controlledSelection.value.focus != 1) return 343;
    editDelivered = false;
    controlledField = controlled((intent, layout) -> {
      switch intent {
        case Insert(text):
          controlledDocument.replace(0, controlledDocument.codepointCount, text + "!");
          controlledSelection.value = new TextSelection(controlledDocument.codepointCount,
            controlledDocument.codepointCount);
          return true;
        case _:
          return false;
      }
    });
    context.submit(controlledField, new LayoutFrame(256.0, 192.0));
    context.text(UiEventKind.TextInput, "🙂");
    if (controlledDocument.text != "🙂!" || editDelivered || controlledEditor.selectionFocus != 2) return 344;
    context.key(UiEventKind.KeyDown, UiKey.Backspace);
    if (controlledDocument.text != "🙂" || !editDelivered || controlledSelection.value.focus != 1) return 345;
    var sharedArea = new TextField(multiline: true,
      document: new TextDocument("multiline"));
    if (!sharedArea.multiline) return 296;
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    if (!context.focusWidget(fieldRoot.id)) return 297;
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    fieldState = context.mountState(fieldRoot.id, TextFieldState);
    fieldEditor = cast fieldState.editor;
    if (fieldRoot.children[0].children.length != 2 || fieldRoot.children[0].children[1].visualKind
      != LayoutVisualKind.Custom || fieldRoot.children[0].children[1].style.zIndex != 2) return 230;
    context.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    if (fieldRoot.children[0].children.length != 3 || fieldRoot.children[0].children[0].visualKind
      != LayoutVisualKind.Custom || fieldRoot.children[0].children[0].style.zIndex != 0) return 231;
    context.text(UiEventKind.TextInput, "á🙂");
    if (fieldEditor.text != "á🙂" || editedValue != "á🙂" || fieldEditor.selectionEnd != 3) return 42;
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    context.key(UiEventKind.KeyDown, UiKey.Left);
    context.key(UiEventKind.KeyDown, UiKey.Backspace);
    if (fieldEditor.text != "🙂" || fieldEditor.selectionEnd != 0) return 43;
    var compositionEdit = new PlatformTextEdit(TextEditAction.Compose, "x", 1, 1, 2, 2, 1, 2);
    context.text(UiEventKind.TextEdit, null, UiEventData.Composition(compositionEdit));
    if (fieldEditor.text != "🙂x" || fieldEditor.compositionStart != 1
      || fieldEditor.compositionEnd != 2) return 44;
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    if (fieldDiagnostics == null
      || !fieldDiagnostics.focused || fieldDiagnostics.compositionStart != 1
      || fieldDiagnostics.compositionEnd != 2
      || fieldDiagnostics.compositionText != "x" || fieldDiagnostics.caretRect == null) return 213;
    var commitEdit = new PlatformTextEdit(TextEditAction.Commit, "x", 1, 2, 2, 2, -1, -1);
    context.text(UiEventKind.TextEdit, null, UiEventData.Composition(commitEdit));
    if (fieldEditor.compositionStart != -1 || fieldEditor.text != "🙂x") return 45;
    var cancelEdit = new PlatformTextEdit(TextEditAction.SetComposition, null, 0, 0, 2, 2, 1, 2);
    if (!fieldEditor.applyTextEdit(cancelEdit) || fieldEditor.compositionStart != 1
      || fieldEditor.compositionRects().length == 0
      || !fieldEditor.applyTextEdit(new PlatformTextEdit(TextEditAction.FinishComposition,
      null,
      0,
      0,
      2,
      2,
      -1,
      -1)) || fieldEditor.compositionStart != -1) return 210;
    if (!context.accessibilityAction(fieldRoot.id.value, AccessibilityRequestAction.SetSelection,
      null, 0, 1, 2) || fieldEditor.selectionStart != 0 || fieldEditor.selectionEnd != 1) return 46;
    if (!context.accessibilityAction(fieldRoot.id.value,
      AccessibilityRequestAction.SetValue, "done", -1, -1, 1) || fieldEditor.text != "done") return 47;
    fieldRoot = context.submit(field, new LayoutFrame(256.0, 192.0));
    fieldEditor = cast fieldState.editor;
    if (fieldEditor.layout.selectionRects(new TextPosition(0, 0), new TextPosition(4, 0)).length == 0) return 48;
    var fieldTextGeometry:ResolvedLayoutItem = cast fieldRoot.children[0].children[1].resolved;
    var fieldY = fieldTextGeometry.y + fieldTextGeometry.height * 0.5;
    var fieldLeft = fieldTextGeometry.x + 0.5;
    var fieldRight = fieldTextGeometry.x + fieldTextGeometry.width - 0.5;
    context.pointerDown(fieldLeft, fieldY, 0);
    context.pointerMove(fieldRight, fieldY);
    context.pointerUp(fieldRight, fieldY, 0);
    if (fieldEditor.selectionStart != 0 || fieldEditor.selectionEnd <= 0 || fieldEditor.selectionEnd > 4) return 49;
    var endCaret = fieldEditor.layout.caret(new TextPosition(4, 0));
    var endX = fieldTextGeometry.x + endCaret.x + 3.0;
    context.pointerDown(endX, fieldY, 0);
    context.pointerUp(endX, fieldY, 0);
    if (fieldEditor.selectionStart != 4 || fieldEditor.selectionEnd != 4
      || fieldEditor.selectionFocus != 4) return 98;
    var placedCaret = fieldEditor.layout.caret(fieldEditor.focusPosition());
    var caretDelta = placedCaret.x - endCaret.x;
    if (caretDelta < -0.1 || caretDelta > 0.1) return 104;
    var clickFrame = new LayoutFrame(256.0, 192.0);
    clickFrame.deltaSeconds = 0.1;
    fieldRoot = context.submit(field, clickFrame);
    fieldTextGeometry = cast fieldRoot.children[0].children[1].resolved;
    var wordX = fieldTextGeometry.x + fieldEditor.layout.measure().width * 0.5;
    context.pointerDown(wordX, fieldY, 0);
    context.pointerUp(wordX, fieldY, 0);
    clickFrame = new LayoutFrame(256.0, 192.0);
    clickFrame.deltaSeconds = 0.1;
    fieldRoot = context.submit(field, clickFrame);
    context.pointerDown(wordX, fieldY, 0);
    context.pointerUp(wordX, fieldY, 0);
    if (fieldEditor.selectionStart != 0 || fieldEditor.selectionEnd != 4) return 99;
    context.key(UiEventKind.KeyDown, UiKey.Enter);
    if (submittedValue != "done") return 50;

    var arabicField = new TextField("مرحبا بالعالم", null, null, "Arabic");
    var hebrewField = new TextField("שלום עולם", null, null, "Hebrew");
    var multiFields = new Column([
      new Keyed("arabic", arabicField),
      new Keyed("hebrew", hebrewField)
    ]);
    var multiRoot = context.submit(new Keyed("multi-fields", multiFields), new LayoutFrame(320.0, 240.0));
    var arabicRoot = multiRoot.children[0];
    var hebrewRoot = multiRoot.children[1];
    var arabicState:TextFieldState = context.mountState(arabicRoot.id, TextFieldState);
    var hebrewState:TextFieldState = context.mountState(hebrewRoot.id, TextFieldState);
    var arabicEditor:TextEditorState = cast arabicState.editor;
    var hebrewEditor:TextEditorState = cast hebrewState.editor;
    var arabicLength = arabicEditor.text.codePointCount();
    var hebrewLength = hebrewEditor.text.codePointCount();
    arabicEditor.setSelection(0, arabicLength);
    hebrewEditor.setSelection(0, hebrewLength);
    if (arabicEditor.layout.selectionRects(new TextPosition(0,
      0), new TextPosition(arabicLength, 0)).length == 0
      || hebrewEditor.layout.selectionRects(new TextPosition(0, 0),
      new TextPosition(hebrewLength, 0)).length == 0) return 220;
    if (!context.focusWidget(arabicRoot.id)
      || !context.textInput.isOwner(arabicRoot.id) || !arabicEditor.focused || hebrewEditor.focused) return 221;
    if (!context.focusWidget(hebrewRoot.id) || !context.textInput.isOwner(hebrewRoot.id) || arabicEditor.focused
      || !hebrewEditor.focused || arabicEditor.selectionStart != 0 || arabicEditor.selectionEnd != arabicLength
      || hebrewEditor.selectionStart != 0 || hebrewEditor.selectionEnd != hebrewLength) return 222;
    context.textInput.deactivate(arabicRoot.id);
    if (!context.textInput.isOwner(hebrewRoot.id)) return 223;
    context.text(UiEventKind.TextInput, "x");
    if (arabicEditor.text != "مرحبا بالعالم" || hebrewEditor.text != "x") return 224;
    return 0;
  }

  private static function checkFrameworkEditingAndControls(fonts:FontCollection, context:UiContext):Int {
    SelectionDragChecks.run(fonts, context);
    var wordArea = new TextField("one two\nthree four", multiline: true);
    var wordAreaRoot = context.submit(new Keyed("word-navigation", wordArea), new LayoutFrame(256.0, 192.0));
    var wordAreaState:TextFieldState = context.mountState(wordAreaRoot.id, TextFieldState);
    var wordEditor:TextEditorState = cast wordAreaState.editor;
    if (!context.focusWidget(wordAreaRoot.id)) return 190;
    var wordRange = wordEditor.layout.wordRangeAt(5);
    if (wordRange.start != 4 || wordRange.end != 7) return 191;
    var wordTextGeometry:ResolvedLayoutItem = cast wordAreaRoot.children[0].children[0].resolved;
    var wordStartCaret = wordEditor.layout.caret(new TextPosition(4, 0));
    var wordStartX = wordStartCaret.x;
    var wordNextX = wordEditor.layout.caret(new TextPosition(5, 0)).x;
    var wordClickX = wordTextGeometry.x + (wordStartX + wordNextX) * 0.5;
    var wordClickY = wordTextGeometry.y + wordStartCaret.y + (wordStartCaret.ascender + wordStartCaret.descender)
      * 0.5;
    context.pointerDown(wordClickX, wordClickY, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 0, null, 1.0);
    if (wordEditor.selectionStart != wordEditor.selectionEnd
      || wordEditor.selectionFocus < 4 || wordEditor.selectionFocus > 5) return 202;
    context.pointerUp(wordClickX, wordClickY, 0);
    context.pointerDown(wordClickX, wordClickY, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 0, null, 1.1);
    if (wordEditor.selectionStart != 4 || wordEditor.selectionEnd != 7) return 192;
    if (wordEditor.layout.selectionRects(new TextPosition(4, 0), new TextPosition(7, 0)).length == 0) return 200;
    context.pointerUp(wordClickX, wordClickY, 0);
    context.pointerDown(wordClickX, wordClickY, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 0, null, 1.2);
    if (wordEditor.selectionStart != 0 || wordEditor.selectionEnd != 8) return 193;
    context.pointerUp(wordClickX, wordClickY, 0);
    #if (mac || ios)
    wordEditor.placeCaret(4, false);
    context.key(UiEventKind.KeyDown, UiKey.Right, UiModifier.Alt);
    if (wordEditor.selectionFocus != 7) return 196;
    wordEditor.placeCaret(4, false);
    context.key(UiEventKind.KeyDown, UiKey.Right, UiModifier.Alt | UiModifier.Shift);
    if (wordEditor.selectionFocus != 7 || wordEditor.selectionStart != 4
      || wordEditor.selectionEnd != 7) return 195;
    wordEditor.placeCaret(7, false);
    context.key(UiEventKind.KeyDown, UiKey.Left, UiModifier.Alt | UiModifier.Shift);
    if (wordEditor.selectionFocus != 4 || wordEditor.selectionStart != 4
      || wordEditor.selectionEnd != 7) return 199;
    wordEditor.placeCaret(10, false);
    context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Alt);
    if (wordEditor.selectionFocus != 8) return 197;
    wordEditor.placeCaret(1, false);
    context.key(UiEventKind.KeyDown, UiKey.Down, UiModifier.Alt);
    if (wordEditor.selectionFocus != 7) return 198;
    #else
    wordEditor.placeCaret(0, false);
    context.key(UiEventKind.KeyDown, UiKey.Right, UiModifier.Control);
    if (wordEditor.selectionFocus != 4 || wordEditor.selectionStart != 4
      || wordEditor.selectionEnd != 4) return 194;
    context.key(UiEventKind.KeyDown, UiKey.Right, UiModifier.Control | UiModifier.Shift);
    if (wordEditor.selectionFocus != 7 || wordEditor.selectionStart != 4
      || wordEditor.selectionEnd != 7) return 195;
    wordEditor.placeCaret(7, false);
    context.key(UiEventKind.KeyDown, UiKey.Left, UiModifier.Control | UiModifier.Shift);
    if (wordEditor.selectionFocus != 4 || wordEditor.selectionStart != 4
      || wordEditor.selectionEnd != 7) return 199;
    wordEditor.placeCaret(8, false);
    context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Control);
    if (wordEditor.selectionFocus != 0) return 197;
    wordEditor.placeCaret(0, false);
    context.key(UiEventKind.KeyDown, UiKey.Down, UiModifier.Control);
    if (wordEditor.selectionFocus != 8) return 198;
    #end
    for (readOnly in [false, true]) {
      var pageText = [for (_ in 0...100) "abcdefghij"].join("\n");
      var pageArea = new TextField(pageText, multiline: true, readOnly:,
        pageHeightProvider: () -> 80.0);
      var pageRoot = context.submit(pageArea, new LayoutFrame(256.0, 192.0));
      var pageState:TextFieldState = context.mountState(pageRoot.id, TextFieldState);
      var pageEditor:TextEditorState = cast pageState.editor;
      if (!context.focusWidget(pageRoot.id)) throw new Exception("page navigation field did not focus");
      pageEditor.placeCaret(3, false);
      context.key(UiEventKind.KeyDown, UiKey.PageDown, haxeon.ui.core.UiEvent.UiModifier.empty());
      var pageEnd = pageEditor.selectionFocus;
      if (pageEnd <= 14 || pageEnd >= pageText.length
        || pageEnd % 11 != 3) throw new Exception("PageDown did not move a page while preserving the column");
      context.key(UiEventKind.KeyDown, UiKey.PageUp, haxeon.ui.core.UiEvent.UiModifier.empty());
      if (pageEditor.selectionFocus != 3) throw new Exception("PageUp did not return to the original line");
      context.key(UiEventKind.KeyDown, UiKey.PageDown, UiModifier.Shift);
      if (pageEditor.selectionAnchor != 3
        || pageEditor.selectionFocus != pageEnd)
        throw new Exception("Shift PageDown did not extend the selection");
      context.key(UiEventKind.KeyDown, UiKey.PageUp, UiModifier.Shift);
      if (pageEditor.selectionAnchor != 3
        || pageEditor.selectionFocus != 3) throw new Exception("Shift PageUp did not contract the selection");
      if (pageEditor.text != pageText) throw new Exception("page navigation changed document text");
    }
    var sourceLine = [for (_ in 0...100) "x"].join("");
    var sourceText = [for (_ in 0...100) sourceLine].join("\n");
    var sourceArea = new Keyed("editable-source", new TextField(sourceText, multiline: true, wrap: TextWrap.None));
    var sourceFrame = new LayoutFrame(256.0, 192.0);
    var sourceRoot = context.submit(sourceArea, sourceFrame);
    var sourceState:TextFieldState = context.mountState(sourceRoot.id, TextFieldState);
    var sourceEditor:TextEditorState = cast sourceState.editor;
    if (!context.focusWidget(sourceRoot.id)) throw new Exception("source field did not focus");
    sourceEditor.placeCaret(0, false);
    sourceEditor.requestCaretReveal();
    sourceRoot = context.submit(sourceArea, sourceFrame);
    var initialX = sourceEditor.scrollOffsetX;
    var initialY = sourceEditor.scrollOffsetY;
    var sourceBounds = sourceRoot.resolved;
    if (sourceBounds == null) throw new Exception("source field did not resolve");
    sourceEditor.requestCaretReveal();
    context.scroll(sourceBounds.x + sourceBounds.width * 0.5, sourceBounds.y + sourceBounds.height * 0.5, 40, 60);
    context.submit(sourceArea, sourceFrame);
    if (sourceEditor.scrollOffsetX != initialX + 40 || sourceEditor.scrollOffsetY != initialY + 60)
      throw new Exception('editable multiline wheel offsets: ${sourceEditor.scrollOffsetX}, ${sourceEditor.scrollOffsetY}');
    if (sourceEditor.selectionAnchor != 0 || sourceEditor.selectionFocus != 0 || sourceEditor.text != sourceText)
      throw new Exception("editable multiline wheel scrolling changed the selection or text");
    var lineArea = new TextField("first line\nsecond\nthird line", multiline: true);
    var lineRoot = context.submit(new Keyed("visual-line-navigation", lineArea), new LayoutFrame(256.0, 192.0));
    var lineState:TextFieldState = context.mountState(lineRoot.id, TextFieldState);
    var lineEditor:TextEditorState = cast lineState.editor;
    var lineTextGeometry:ResolvedLayoutItem = cast lineRoot.children[0].children[0].resolved;
    lineEditor.updateLayout(lineTextGeometry.width);
    lineEditor.placeCaret(15, false);
    if (!lineEditor.moveCaretToLineBoundary(false, false) || lineEditor.selectionFocus != 11) return 203;
    lineEditor.placeCaret(15, false);
    if (!lineEditor.moveCaretToLineBoundary(true, false) || lineEditor.selectionFocus != 17) return 204;
    lineEditor.placeCaret(15, false);
    if (!lineEditor.moveCaretVertically(-1,
      false) || lineEditor.layout.lineRangeAt(lineEditor.selectionFocus).start != 0) return 205;
    if (!lineEditor.moveCaretVertically(1,
      false) || lineEditor.layout.lineRangeAt(lineEditor.selectionFocus).start != 11) return 206;
    lineEditor.replace(0, lineEditor.text.codePointCount(), "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    lineEditor.updateLayout(lineTextGeometry.width);
    lineEditor.placeCaret(lineEditor.text.codePointCount(), false);
    if (!lineEditor.ensureCaretVisible(30.0) || lineEditor.scrollOffsetY <= 0.0) return 207;
    lineEditor.placeCaret(0, false);
    if (!lineEditor.ensureCaretVisible(30.0) || lineEditor.scrollOffsetY != 0.0) return 208;
    lineEditor.setSelection(0, lineEditor.text.codePointCount());
    if (!lineEditor.ensureCaretVisible(30.0) || lineEditor.scrollOffsetY <= 0.0) return 211;
    lineEditor.placeCaret(0, false);
    if (!lineEditor.ensureCaretVisible(30.0) || lineEditor.scrollOffsetY != 0.0) return 212;
    var keyboardArea = new TextField("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve",
      multiline: true);
    var keyboardRoot = context.submit(new Keyed("keyboard-line-navigation", keyboardArea),
      new LayoutFrame(256.0, 192.0));
    var keyboardState:TextFieldState = context.mountState(keyboardRoot.id, TextFieldState);
    var keyboardEditor:TextEditorState = cast keyboardState.editor;
    if (!context.focusWidget(keyboardRoot.id)) return 214;
    keyboardEditor.placeCaret(0, false);
    context.key(UiEventKind.KeyDown, UiKey.End);
    if (keyboardEditor.selectionFocus != 3) return 215;
    context.key(UiEventKind.KeyDown, UiKey.Down);
    context.key(UiEventKind.KeyDown, UiKey.Home);
    if (keyboardEditor.selectionFocus != 4) return 216;
    keyboardEditor.placeCaret(0, false);
    for (_ in 0...12) context.key(UiEventKind.KeyDown, UiKey.Down);
    // Keyboard navigation requests reveal; the next layout resolves it with current geometry.
    keyboardRoot = context.submit(new Keyed("keyboard-line-navigation", keyboardArea),
      new LayoutFrame(256.0, 192.0));
    var keyboardGeometry:ResolvedLayoutItem = cast keyboardRoot.children[0].resolved;
    var keyboardViewport = keyboardGeometry.height;
    var keyboardCaret = keyboardEditor.layout.caret(keyboardEditor.focusPosition());
    var caretBottom = keyboardCaret.y + keyboardCaret.ascender.max(keyboardCaret.descender);
    if (keyboardEditor.scrollOffsetY <= 0.0
      || caretBottom > keyboardEditor.scrollOffsetY + keyboardViewport + 0.01) return 217;
    context.key(UiEventKind.KeyDown, UiKey.Home, UiModifier.Control);
    context.submit(new Keyed("keyboard-line-navigation", keyboardArea), new LayoutFrame(256.0, 192.0));
    if (keyboardEditor.selectionFocus != 0 || keyboardEditor.scrollOffsetY != 0.0) return 218;
    var clickField = new TextField("first last", null, null, "Click selection");
    var clickFieldRoot = context.submit(new Keyed("click-field", clickField), new LayoutFrame(256.0, 192.0));
    var clickFieldState:TextFieldState = context.mountState(clickFieldRoot.id, TextFieldState);
    var clickEditor:TextEditorState = cast clickFieldState.editor;
    var clickTextGeometry:ResolvedLayoutItem = cast clickFieldRoot.children[0].resolved;
    var clickY = clickTextGeometry.y + clickTextGeometry.height * 0.5;
    var clickX = clickTextGeometry.x + clickTextGeometry.width - 2.0;
    var clickPosition = clickEditor.hitTest(clickX - clickTextGeometry.x, clickY - clickTextGeometry.y);
    var clickOffset = clickEditor.layout.offsetFromPosition(clickPosition);
    if (clickOffset != 10) return 105;
    context.pointerDown(clickX, clickY, 0);
    context.pointerUp(clickX, clickY, 0);
    if (clickEditor.selectionStart != 10 || clickEditor.selectionEnd != 10) return 106;
    var doubleClickFrame = new LayoutFrame(256.0, 192.0);
    doubleClickFrame.deltaSeconds = 0.1;
    clickFieldRoot = context.submit(new Keyed("click-field", clickField), doubleClickFrame);
    context.pointerDown(clickX, clickY, 0);
    context.pointerUp(clickX, clickY, 0);
    if (clickEditor.selectionStart != 6 || clickEditor.selectionEnd != 10) return 107;
    var areaChanged = "";
    var area = new TextField("line", next -> {
      areaChanged = next;
    }, multiline: true);
    var areaRoot = context.submit(new Keyed("area-smoke", area), new LayoutFrame(256.0, 192.0));
    var areaSemantics:Semantics = cast areaRoot.semantics;
    var areaGeometry:ResolvedLayoutItem = cast areaRoot.resolved;
    if (!areaSemantics.states.contains(AccessibilityState.Multiline)
      || areaGeometry.height < 100.0 || !context.focusWidget(areaRoot.id)) return 62;
    context.key(UiEventKind.KeyDown, UiKey.Enter);
    if (areaChanged != "line\n") return 63;
    var alignStyle = new LayoutStyle {width = LayoutAxis.fixed(160.0), height = LayoutAxis.fixed(80.0)};
    var alignRoot = context.submit(new Keyed("align-smoke",
      new Align(new Text("Centered"), LayoutAlignmentX.Center,
      LayoutAlignmentY.Center, alignStyle)),
      new LayoutFrame(256.0, 192.0));
    var alignParentGeometry:ResolvedLayoutItem = cast alignRoot.resolved;
    var alignChildGeometry:ResolvedLayoutItem = cast alignRoot.children[0].resolved;
    if (alignChildGeometry.x < alignParentGeometry.x + (alignParentGeometry.width - alignChildGeometry.width)
      * 0.5 - 0.1 || alignChildGeometry.x > alignParentGeometry.x + (alignParentGeometry.width
      - alignChildGeometry.width) * 0.5 + 0.1 || alignChildGeometry.y < alignParentGeometry.y
      + (alignParentGeometry.height - alignChildGeometry.height) * 0.5 - 0.1 || alignChildGeometry.y
      > alignParentGeometry.y + (alignParentGeometry.height - alignChildGeometry.height) * 0.5 + 0.1) return 51;
    var paddingStyle = new LayoutStyle {width = LayoutAxis.fixed(100.0), height = LayoutAxis.fixed(60.0)};
    var paddingRoot = context.submit(new Keyed("padding-smoke", new Padding(new Text("Inset"),
      new Insets(7.0, 9.0, 11.0, 13.0), paddingStyle)),
      new LayoutFrame(256.0, 192.0));
    var paddingParentGeometry:ResolvedLayoutItem = cast paddingRoot.resolved;
    var paddingChildGeometry:ResolvedLayoutItem = cast paddingRoot.children[0].resolved;
    if (paddingChildGeometry.x != paddingParentGeometry.x + 7.0
      || paddingChildGeometry.y != paddingParentGeometry.y + 9.0) return 52;
    var spacerRowStyle = new LayoutStyle {width = LayoutAxis.fixed(200.0), height = LayoutAxis.fixed(36.0)};
    var spacerRow = new Row([
      new Keyed("left", new Text("L")),
      new Keyed("gap", new Spacer(LayoutAxis.grow(), LayoutAxis.fit())),
      new Keyed("right", new Text("R"))
    ],
      spacerRowStyle);
    var spacerRoot = context.submit(new Keyed("spacer-row", spacerRow), new LayoutFrame(256.0, 192.0));
    var spacerGeometry:ResolvedLayoutItem = cast spacerRoot.children[1].resolved;
    var leftTextGeometry:ResolvedLayoutItem = cast spacerRoot.children[0].resolved;
    var rightTextGeometry:ResolvedLayoutItem = cast spacerRoot.children[2].resolved;
    if (spacerGeometry.width <= 0.0 || rightTextGeometry.x <= leftTextGeometry.x) return 53;
    var lowerLayerClicks = 0;
    var upperLayerClicks = 0;
    var stack = new Stack([new StackChild("lower", new Button("Lower", null, () -> {
      lowerLayerClicks++;
    }), 20.0, 20.0, 1), new StackChild("upper", new Button("Upper", null, () -> {
      upperLayerClicks++;
    }), 20.0, 20.0, 5)]);
    var stackRoot = context.submit(stack, new LayoutFrame(256.0, 192.0));
    var lowerGeometry:ResolvedLayoutItem = cast stackRoot.children[0].resolved;
    var upperGeometry:ResolvedLayoutItem = cast stackRoot.children[1].resolved;
    if (lowerGeometry.x != upperGeometry.x || lowerGeometry.y != upperGeometry.y) return 64;
    var stackX = upperGeometry.x + 1.0;
    var stackY = upperGeometry.y + 1.0;
    context.pointerDown(stackX, stackY, 0);
    context.pointerUp(stackX, stackY, 0);
    if (lowerLayerClicks != 0 || upperLayerClicks != 1) return 65;
    var checkboxChanged = false;
    var checkbox = new Checkbox("Remember", false, next -> {
      checkboxChanged = next;
    });
    var checkboxRoot = context.submit(new Keyed("check-smoke", checkbox), new LayoutFrame(256.0, 192.0));
    var checkboxSemantics:Semantics = cast checkboxRoot.semantics;
    if (checkboxSemantics == null || checkboxSemantics.role != AccessibilityRole.Checkbox
      || checkboxSemantics.states.contains(AccessibilityState.Checked)
      || !context.focusWidget(checkboxRoot.id)) return 54;
    context.key(UiEventKind.KeyDown, UiKey.Space);
    // The caller owns the value: activation reports it, and the caller's next description shows it.
    if (!checkboxChanged) return 55;
    checkboxRoot = context.submit(new Keyed("check-smoke", new Checkbox("Remember", checkboxChanged)),
      new LayoutFrame(256.0, 192.0));
    checkboxSemantics = cast checkboxRoot.semantics;
    if (!checkboxSemantics.states.contains(AccessibilityState.Checked)) return 55;
    var narrowButtonStyle = new LayoutStyle {width = LayoutAxis.fixed(88.0), height = LayoutAxis.fixed(38.0)};
    var defaultButton = new Button("Selected", narrowButtonStyle);
    if (defaultButton.variant != ButtonVariant.Secondary
      || new CommandButton("missing-command").variant != ButtonVariant.Secondary) return 303;
    var narrowButtonRoot = context.submit(new Keyed("Selected", defaultButton), new LayoutFrame(256.0, 192.0));
    if (narrowButtonRoot.children[0].paragraphStyle.wrap != TextWrap.None) return 102;
    var labeledIconButton = new Button("Search",
      leadingIcon: IconName.Search);
    var labeledIconRoot = context.submit(new Keyed("Search", labeledIconButton), new LayoutFrame(256.0, 192.0));
    var labeledIconSemantics:Semantics = cast labeledIconRoot.semantics;
    if (labeledIconRoot.children.length != 2
      || labeledIconSemantics == null || labeledIconSemantics.label != "Search") return 236;
    var toggleChanged = false;
    var toggle = new Toggle("Enabled", false, next -> {
      toggleChanged = next;
    });
    var toggleRoot = context.submit(new Keyed("toggle-smoke", toggle), new LayoutFrame(256.0, 192.0));
    var toggleSemantics:Semantics = cast toggleRoot.semantics;
    var toggleGeometry:ResolvedLayoutItem = cast toggleRoot.resolved;
    context.pointerDown(toggleGeometry.x + toggleGeometry.width * 0.5,
      toggleGeometry.y + toggleGeometry.height * 0.5,
      0);
    context.pointerUp(toggleGeometry.x + toggleGeometry.width * 0.5, toggleGeometry.y + toggleGeometry.height * 0.5,
      0);
    if (!toggleChanged || toggleSemantics.role != AccessibilityRole.Switch
      || !toggleSemantics.actions.contains(AccessibilityAction.Toggle)) return 56;
    // The caller controls the value: it records what the slider reports and describes the slider with it.
    var sliderChanged = 0.5;
    function sliderView():Slider
      return new Slider("Level", sliderChanged, 0.0, 1.0, 0.1, next -> sliderChanged = next);
    var sliderRoot = context.submit(sliderView(), new LayoutFrame(256.0, 192.0));
    var sliderSemantics:Semantics = cast sliderRoot.semantics;
    if (sliderSemantics == null
      || sliderSemantics.role != AccessibilityRole.Slider || !context.focusWidget(sliderRoot.id)) return 57;
    context.key(UiEventKind.KeyDown, UiKey.Right);
    if (sliderChanged < 0.59 || sliderChanged > 0.61) return 58;
    if (!context.accessibilityAction(sliderRoot.id.value,
      AccessibilityRequestAction.SetValue, "0.8", -1, -1, 1) || sliderChanged < 0.79
      || sliderChanged > 0.81) return 59;
    sliderRoot = context.submit(sliderView(), new LayoutFrame(256.0, 192.0));
    var sliderGeometry:ResolvedLayoutItem = cast sliderRoot.resolved;
    var sliderY = sliderGeometry.y + sliderGeometry.height * 0.5;
    var pointerValue = 0.25;
    var sliderX = sliderGeometry.x + 10.0 + (sliderGeometry.width - 20.0) * pointerValue;
    context.pointerDown(sliderX, sliderY, 0);
    context.pointerUp(sliderX, sliderY, 0);
    if (sliderChanged < 0.29 || sliderChanged > 0.31) return 60;
    sliderX = sliderGeometry.x + 10.0 + (sliderGeometry.width - 20.0) * 0.25;
    context.pointerDown(sliderX, sliderY, 0);
    sliderRoot = context.submit(sliderView(), new LayoutFrame(256.0, 192.0));
    sliderGeometry = cast sliderRoot.resolved;
    var dragX = sliderGeometry.x + 10.0 + (sliderGeometry.width - 20.0) * 0.85;
    context.pointerMove(dragX, sliderY);
    if (sliderChanged < 0.89 || sliderChanged > 0.91) return 100;
    context.pointerUp(dragX, sliderY, 0);
    var progressRoot = context.submit(new Keyed("progress-smoke", new ProgressBar(0.75, 0.0, 1.0, "Transfer")),
      new LayoutFrame(256.0, 192.0));
    var progressSemantics:Semantics = cast progressRoot.semantics;
    if (progressSemantics == null || progressSemantics.role != AccessibilityRole.ProgressBar
      || !progressSemantics.states.contains(AccessibilityState.ReadOnly)
      || progressSemantics.numericValue != 0.75) return 61;
    var indeterminateProgress = new ProgressBar(0.0, 0.0, 1.0, "Loading",
      mode: haxeon.ui.widgets.controls.ProgressBar.ProgressMode.Indeterminate);
    var indeterminateRoot = context.submit(new Keyed("indeterminate-progress-smoke", indeterminateProgress),
      new LayoutFrame(256.0, 192.0));
    var indeterminateSemantics:Semantics = cast indeterminateRoot.semantics;
    if (indeterminateSemantics == null || !indeterminateSemantics.states.contains(AccessibilityState.Busy)
      || indeterminateSemantics.states.contains(AccessibilityState.ReadOnly)
      || context.animations.activeCount == 0) return 232;
    var imageBytes = std.bytes.Bytes.alloc(16);
    for (index in 0...16) imageBytes.set(index, 255);
    var image = Image.create(2, 2, ImageFormat.Rgba8, imageBytes);
    var loadedImage = Image.loadFile(TestFiles.IMAGE, ImageFilter.Nearest);
    if (loadedImage.width != 22 || loadedImage.height != 22
      || loadedImage.filter != ImageFilter.Nearest) return 239;
    loadedImage.dispose();
    var imageRoot = context.submit(new Keyed("image-smoke", new ImageView(image, "Picture")),
      new LayoutFrame(256.0, 192.0));
    var imageSemantics:Semantics = cast imageRoot.semantics;
    var imageGeometry:ResolvedLayoutItem = cast imageRoot.resolved;
    if (imageSemantics.role != AccessibilityRole.Image
      || imageSemantics.label != "Picture" || imageGeometry.width != 2.0
      || imageGeometry.height != 2.0) return 64;
    var layeredRoot = context.submit(new Keyed("layers-smoke", new LayeredImageView([
      new ImageLayer(image, 0.0, 0.0, 1.0, 1.0),
      new ImageLayer(image, 0.25, 0.25, 0.5, 0.5, 0.5)
    ],
      "Layered picture")),
      new LayoutFrame(256.0, 192.0));
    var layeredSemantics:Semantics = cast layeredRoot.semantics;
    if (layeredSemantics == null || layeredSemantics.role != AccessibilityRole.Image
      || layeredSemantics.label != "Layered picture") throw new Exception("Layered image semantics (check 237)");
    var nineSliceRoot = context.submit(new Keyed("nine-slice-smoke",
      new NineSliceView(image, 1.0, 1.0, 1.0, 1.0,
      "Scalable frame")),
      new LayoutFrame(256.0, 192.0));
    var nineSliceSemantics:Semantics = cast nineSliceRoot.semantics;
    var nineSliceDecorations:Null<DecorationChain> = nineSliceRoot.computedStyle
      == null ? null : nineSliceRoot.computedStyle.getDecorations();
    var nineSliceDecorationSource:Null<StyleSource> = nineSliceRoot.computedStyle == null
      ? null : nineSliceRoot.computedStyle.source(StyleProperty.Decorations);
    if (nineSliceSemantics == null || nineSliceSemantics.role != AccessibilityRole.Image || nineSliceSemantics.label
      != "Scalable frame" || nineSliceDecorations == null || nineSliceDecorations.decorations.length != 1
      || nineSliceDecorationSource == null || nineSliceDecorationSource.layer != "default") return 238;
    var imageCanvas = new Canvas();
    var imageList = DisplayList.create();
    imageCanvas.drawImage(image, new Rect(1.0, 2.0, 20.0, 12.0));
    imageCanvas.update(imageList);
    if (imageList.info().commandCount != 1) return 65;
    imageList.clear();
    imageList.dispose();
    image.dispose();
    var shadowStyleBuilder = new StyleBuilder();
    shadowStyleBuilder.setColor(StyleProperty.ShadowColor, Color.rgba(0.05, 0.08, 0.12, 0.7), null);
    shadowStyleBuilder.setNumber(StyleProperty.ShadowOffsetX, 2.0, null);
    shadowStyleBuilder.setNumber(StyleProperty.ShadowOffsetY, 3.0, null);
    shadowStyleBuilder.setNumber(StyleProperty.ShadowBlur, 9.0, null);
    shadowStyleBuilder.setNumber(StyleProperty.ShadowSpread, 2.0, null);
    shadowStyleBuilder.setRadii(StyleProperty.Radius, CornerRadii(3.0, 5.0, 7.0, 9.0), null);
    var shadowStyle = shadowStyleBuilder.build();
    var shadowGeometry = new ResolvedLayoutItem(501,
      1,
      0.0,
      0.0,
      80.0,
      40.0,
      new Rect(0.0, 0.0, 80.0, 40.0),
      new Rect(0.0, 0.0, 80.0, 40.0),
      Transform2D.identity(),
      0.0);
    var shadowCanvas = new Canvas();
    var shadowList = DisplayList.create();
    new ShadowDecoration().paint(shadowCanvas, shadowGeometry, shadowStyle);
    shadowCanvas.update(shadowList);
    var shadowInfo = shadowList.info();
    if (shadowInfo.commandCount != 1 || shadowInfo.commandBytes != 72) return 240;
    shadowList.dispose();
    return 0;
  }

  private static function checkFrameworkCanvasAndEvents(context:UiContext):Int {
    var canvasEvents = 0;
    var canvasView = new CanvasView((canvas, geometry) -> {
      canvas.fillRect(new Rect(0.0, 0.0, geometry.width, geometry.height), Color.rgba(0.3, 0.4, 0.5, 1.0));
    }, null, "Drawing region", true, CachePolicy.Raster);
    canvasView.on(UiEventKind.PointerDown, _ -> {
      canvasEvents++;
    });
    var canvasRoot = context.submit(new Keyed("canvas-smoke", canvasView), new LayoutFrame(256.0, 192.0));
    var canvasGeometry:ResolvedLayoutItem = cast canvasRoot.resolved;
    var canvasSemantics:Semantics = cast canvasRoot.semantics;
    context.pointerDown(canvasGeometry.x + 10.0, canvasGeometry.y + 10.0, 0);
    if (canvasEvents != 1
      || canvasSemantics.role != AccessibilityRole.Group
      || canvasRoot.cachePolicy != CachePolicy.Raster) return 66;
    var simpleCanvas = CanvasView.simple("simple-canvas", canvas -> {
      canvas.fillRect(new Rect(0.0, 0.0, 12.0, 12.0), Color.rgba(0.8, 0.2, 0.2, 1.0));
    }, null, "Simple drawing", true, CachePolicy.Raster);
    var simpleCanvasRoot = context.submit(simpleCanvas, new LayoutFrame(64.0, 64.0));
    if (simpleCanvasRoot.cachePolicy != CachePolicy.Raster) return 241;
    var shapePath = new PathBuilder().roundRect(0.0, 0.0, 32.0, 20.0, 4.0).build();
    var shapePaint = SolidPaint.create(Color.rgba(0.2, 0.7, 0.4, 1.0));
    var shape = Shape.fill("shape-smoke",
      shapePath,
      shapePaint,
      null,
      "Filled shape",
      true,
      CachePolicy.Raster);
    var shapeRoot = context.submit(shape, new LayoutFrame(64.0, 64.0));
    var shapeSemantics:Semantics = cast shapeRoot.semantics;
    if (shapeSemantics == null || shapeSemantics.role != AccessibilityRole.Group
      || shapeSemantics.label != "Filled shape" || shapeRoot.cachePolicy != CachePolicy.Raster) return 242;
    shapePath.dispose();
    shapePaint.dispose();
    var responsiveCanvasStyle = new LayoutStyle {width = LayoutAxis.stretch(), height = LayoutAxis.fixed(48.0)};
    var responsiveCanvas = new CanvasView((canvas, geometry) -> {
      canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, geometry.height),
        Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, responsiveCanvasStyle, "Responsive drawing");
    var responsiveCanvasRoot = context.submit(new Keyed("responsive-canvas", responsiveCanvas),
      new LayoutFrame(256.0, 80.0));
    var responsiveCanvasGeometry:ResolvedLayoutItem = cast responsiveCanvasRoot.resolved;
    if (responsiveCanvasGeometry.width != 256.0 || responsiveCanvasGeometry.height != 48.0) return 231;
    var frame = new LayoutFrame(256.0, 192.0);
    var cycleRoot = new RenderNode(new NodeId(0x7fffff00));
    var cycleChild = new RenderNode(new NodeId(0x7fffff01));
    // Leaves share one empty children array, so give each node its own before writing to it directly.
    cycleRoot.add(new RenderNode(new NodeId(0x7fffff03)));
    cycleChild.add(new RenderNode(new NodeId(0x7fffff04)));
    cycleRoot.children.push(cycleChild);
    cycleChild.children.push(cycleRoot);
    if (cycleRoot.find(new NodeId(0x7fffff02)) != null) return 105;
    var rejectedBoxPaint = false;
    try {
      new RenderNode(new NodeId(0x7fffff03), LayoutVisualKind.Box).onPaint((_, _) -> {});
    } catch (_:Exception) {
      rejectedBoxPaint = true;
    }
    if (!rejectedBoxPaint) return 228;
    var clicks = 0;
    var suppressNextClick = false;
    var bubbled = 0;
    var captured = 0;
    var scrollEvents = 0;
    var scrollSource = NativeKitTypes.ScrollSource.Unknown;
    var keyEvents = 0;
    var repeatEvents = 0;
    var hoverEnters = 0;
    var hoverLeaves = 0;
    var cancelEvents = 0;
    var focusLostEvents = 0;
    var blurEvents = 0;
    var touchPressure = 0.0;
    var committedText:Null<String> = "";
    var editSeen = false;

    // The coordinate probe is the caller's listener on the button, so it is passed as a modifier.
    var buttonLocalX = -1.0, probing = false;
    var buttonProbe = new RootModifier();
    buttonProbe.on(UiEventKind.PointerDown, event -> {
      if (probing) {
        buttonLocalX = event.localX;
        event.preventDefault();
      }
    });
    function makeView(buttonEnabled:Bool = true):Column {
      var style = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(192.0)};
      var button = new Button("Increment", onClick: () -> {
        clicks++;
      }, enabled: buttonEnabled);
      return new Column([
        new Keyed("increment", new ModifiedView(button, buttonProbe)),
        new Keyed("next", new Button("Next")),
        new Keyed("status", new Text("Ready", null, Color.rgba(1.0, 1.0, 1.0, 1.0)))
      ],
        style);
    }

    var root = context.submit(makeView(true), frame);
    if (context.isDirty()) root = context.submit(makeView(true), frame);
    root.on(UiEventKind.Click, _ -> {
      bubbled++;
    });
    root.on(UiEventKind.Click, _ -> {
      captured++;
    }, UiEventPhase.Capture);
    root.on(UiEventKind.PointerDown, event -> {
      if (suppressNextClick) {
        event.preventDefault();
        event.stopPropagation();
      }
    }, UiEventPhase.Capture);
    var buttonNode = root.children[0];
    var initialId = buttonNode.id, buttonGeometry = buttonNode.resolved;
    if (root.children.length != 3
      || buttonGeometry == null || !buttonNode.focusable || !buttonGeometry.hitTest(4.0,
      4.0) || context.isDirty()) return 3;
    if (context.dirtyFlags != UiDirtyFlag.None) return 221;
    var rootLocalX = -1.0;
    root.on(UiEventKind.PointerDown, event -> {
      if (probing) rootLocalX = event.localX;
    }, UiEventPhase.Capture);
    var coordinatePoint = new Point(6.0, 7.0);
    var coordinateGlobal = buttonNode.localToGlobal(coordinatePoint);
    probing = true;
    context.pointerDown(coordinateGlobal.x, coordinateGlobal.y, 0);
    context.pointerUp(coordinateGlobal.x, coordinateGlobal.y, 0);
    probing = false;
    var expectedRootPoint = root.globalToLocal(coordinateGlobal);
    if (!near(rootLocalX, expectedRootPoint.x) || !near(buttonLocalX, coordinatePoint.x)
      || !near(coordinateGlobal.x,
      buttonNode.localToGlobal(coordinatePoint).x)) return 244;
    var semanticTree = AccessibilityBridge.project(root, buttonNode.id);
    if (semanticTree.length != 3 || semanticTree[0].id != buttonNode.id.value || semanticTree[0].parentId != 0
      || semanticTree[0].role != AccessibilityRole.Button
      || (semanticTree[0].states & (AccessibilityState.Focusable
      | AccessibilityState.Focused)) != (AccessibilityState.Focusable | AccessibilityState.Focused)
      || !semanticTree[0].actions.contains(AccessibilityAction.Activate)
      || semanticTree[0].semantics.label != "Increment") return 25;

    context.pointerDown(4.0, 4.0, 0);
    context.pointerUp(4.0, 4.0, 0);
    if (clicks != 1 || bubbled != 1
      || captured != 1 || context.focus.focusedId == null || !context.focus.focusedId.equals(initialId)) return 4;
    suppressNextClick = true;
    context.pointerDown(4.0, 4.0, 0);
    context.pointerUp(4.0, 4.0, 0);
    if (clicks != 1 || bubbled != 1 || captured != 1) return 254;
    // A value written outside a tracked build has no readers and must not invalidate unrelated readers.
    var unobserved = new Signal<Int>(0);
    var reactiveVersion = ReactiveRuntime.version;
    unobserved.update(7);
    if (ReactiveRuntime.version != reactiveVersion) return 5;

    root = context.submit(makeView(true), frame);
    buttonNode = root.children[0];
    if (!buttonNode.id.equals(initialId) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(initialId)) return 6;

    buttonNode.on(UiEventKind.Scroll, event -> {
      scrollEvents++;
      scrollSource = event.scrollSource();
    });
    buttonNode.on(UiEventKind.KeyDown, event -> {
      if (event.key == UiKey.Enter && event.scancode == 28) keyEvents++;
    });
    buttonNode.on(UiEventKind.KeyRepeat, _ -> {
      repeatEvents++;
    });
    buttonNode.on(UiEventKind.HoverEnter, _ -> {
      hoverEnters++;
    });
    buttonNode.on(UiEventKind.HoverLeave, _ -> {
      hoverLeaves++;
    });
    buttonNode.on(UiEventKind.PointerDown, event -> {
      switch event.data {
        case Touch(touch) if (event.pointerId != 0): touchPressure = touch.pressure;
        default:
      }
    });
    buttonNode.on(UiEventKind.PointerCancel, _ -> {
      cancelEvents++;
    });
    buttonNode.on(UiEventKind.FocusLost, _ -> {
      focusLostEvents++;
    });
    buttonNode.on(UiEventKind.Blur, _ -> {
      blurEvents++;
    });
    buttonNode.on(UiEventKind.TextInput, event -> {
      committedText = event.text;
    });
    buttonNode.on(UiEventKind.TextEdit, event -> {
      editSeen = event.data != null && event.text == "compose";
    });
    var source = new Handle(17);
    var surface = new Handle(19);
    var input = new NativeInputAdapter(context, source, surface);
    var eventRuntime = Runtime.start();
    var eventPump = eventRuntime.events;
    var pumpEvents = 0;
    var pumpSubscription = eventPump.listen(_ -> {
      pumpEvents++;
    });
    input.attach(eventPump);
    input.attach(eventPump);
    eventPump.dispatch(PointerMove(source, 4.0, 4.0));
    var hovered = context.events.hoveredId();
    if (pumpEvents != 1 || hoverEnters != 0 || hovered == null || !hovered.equals(initialId)) return 101;
    input.detach();
    eventPump.dispatch(PointerEnter(source, false));
    if (pumpEvents != 2 || hoverLeaves != 0) return 102;
    pumpSubscription.dispose();
    eventPump.dispatch(PointerMove(source, 5.0, 5.0));
    if (pumpEvents != 2 || !pumpSubscription.isDisposed()) return 103;
    eventRuntime.dispose();
    if (!eventPump.isDisposed()) return 104;
    // Without a host's requests attached, a clipboard read answers Unsupported at once.
    var unsupported = false;
    context.clipboard.readText(answer -> unsupported = answer.match(Err(Unsupported(_))));
    if (!unsupported) return 39;
    if (input.consume(PointerMove(new Handle(18), 4.0, 4.0))) return 12;
    if (!input.consume(PointerMove(source, 4.0, 4.0)) || hoverEnters != 0 || !input.consume(PointerScroll(source,
      1.5,
      -24.0,
      NativeKitTypes.ScrollSource.Continuous)) || scrollEvents != 1
      || scrollSource != NativeKitTypes.ScrollSource.Continuous) return 13;
    input.coordinateScale = 2;
    var scaledBounds = buttonNode.globalBounds();
    var scaledX = (scaledBounds.x + scaledBounds.width * 0.75) * 2;
    var scaledY = (scaledBounds.y + scaledBounds.height * 0.75) * 2;
    if (!input.consume(PointerButton(source,
      nativekit.ffi.NativeKitTypes.PointerButton.Left,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      scaledX,
      scaledY)) || !input.consume(PointerButton(source,
      nativekit.ffi.NativeKitTypes.PointerButton.Left,
      InputAction.Release,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      scaledX,
      scaledY)) || clicks != 2) return 14;
    input.coordinateScale = 1;
    if (!input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Enter,
      28,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty())) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Enter,
      28,
      InputAction.Repeat,
      nativekit.ffi.NativeKitTypes.Modifiers.empty())) || keyEvents != 1 || repeatEvents != 1
      || clicks != 3) return 15;
    var nextId = root.children[1].id;
    if (!input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty())) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(nextId) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Repeat,
      nativekit.ffi.NativeKitTypes.Modifiers.empty())) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(initialId) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Repeat,
      nativekit.ffi.NativeKitTypes.Modifiers.empty())) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(nextId) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift)) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(initialId) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Repeat,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift)) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(nextId) || !input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.Tab,
      15,
      InputAction.Repeat,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift)) || context.focus.focusedId == null
      || !context.focus.focusedId.equals(initialId)) return 24;
    if (!input.consume(TextInput(source, 0x1f642)) || committedText != "🙂") return 16;
    var edit = new PlatformTextEdit(TextEditAction.Compose, "compose", 0, 0, 0, 0, 0, 7);
    if (input.consume(TextEdit(new Handle(20),
      edit)) || editSeen || !input.consume(TextEdit(source, edit)) || !editSeen) return 17;
    editSeen = false;
    if (!input.consume(TextEdit(surface, edit)) || !editSeen) return 17;
    if (!input.consume(PointerEnter(source, false)) || hoverLeaves == 0) return 18;
    if (!input.consume(Touch(source,
      3,
      TouchAction.Begin,
      TouchTool.Finger,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      4.0,
      4.0,
      0.75,
      0.0,
      0.0)) || !input.consume(Touch(source,
      3,
      TouchAction.End,
      TouchTool.Finger,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      4.0,
      4.0,
      0.0,
      0.0,
      0.0)) || clicks != 4 || touchPressure != 0.75) return 19;
    input.consume(Touch(source,
      4,
      TouchAction.Begin,
      TouchTool.Finger,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      4.0,
      4.0,
      0.5,
      0.0,
      0.0));
    input.consume(Touch(source,
      4,
      TouchAction.Cancel,
      TouchTool.Finger,
      nativekit.ffi.NativeKitTypes.Modifiers.empty(),
      4.0,
      4.0,
      0.0,
      0.0,
      0.0));
    if (cancelEvents != 1 || clicks != 4) return 20;
    input.consume(WindowStateChanged(source, nativekit.ffi.NativeKitTypes.WindowStateFlags.empty()));
    if (focusLostEvents != 1 || blurEvents != 4 || context.focus.focusedId != null) return 21;

    context.clearFocus();
    context.focusNext();
    if (context.focus.focusedId == null || !context.focus.focusedId.equals(initialId)) return 7;
    context.focusNext();
    if (context.focus.focusedId == null || !context.focus.focusedId.equals(nextId)) return 22;
    context.focusPrevious();
    if (context.focus.focusedId == null || !context.focus.focusedId.equals(initialId)) return 23;
    context.pointerDown(4.0, 4.0, 0);
    context.pointerUp(500.0, 500.0, 0);
    if (clicks != 4) return 8;
    if (!context.accessibilityAction(initialId.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1, 1)
      || clicks != 5) return 28;
    if (!context.accessibilityAction(initialId.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Focus, null, -1, -1, 1)
      || context.focus.focusedId == null || !context.focus.focusedId.equals(initialId)
      || !context.accessibilityAction(initialId.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.ClearFocus,
      null,
      -1,
      -1,
      1) || context.focus.focusedId != null) return 29;
    var moveModifiers = UiModifier.empty();
    var wheelModifiers = UiModifier.empty();
    buttonNode.on(UiEventKind.PointerMove, event -> moveModifiers = event.modifiers);
    buttonNode.on(UiEventKind.Scroll, event -> wheelModifiers = event.modifiers);
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.LeftShift,
      0,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty()));
    input.consume(PointerMove(source, 4.0, 4.0));
    input.consume(PointerScroll(source, 0, -40, NativeKitTypes.ScrollSource.Wheel));
    if (moveModifiers != UiModifier.Shift
      || wheelModifiers != UiModifier.Shift)
      throw new Exception("modifier press must affect subsequent move and wheel events");
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.RightShift,
      0,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift));
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.LeftShift,
      0,
      InputAction.Release,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift));
    input.consume(PointerScroll(source, 0, -40, NativeKitTypes.ScrollSource.Wheel));
    if (wheelModifiers != UiModifier.Shift)
      throw new Exception("releasing one Shift must preserve the other Shift");
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.RightShift,
      0,
      InputAction.Release,
      nativekit.ffi.NativeKitTypes.Modifiers.Shift));
    input.consume(PointerScroll(source, 0, -40, NativeKitTypes.ScrollSource.Wheel));
    if (!wheelModifiers.isEmpty()) throw new Exception("modifier release snapshot must not leave Shift stuck");
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.A,
      0,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.Control | nativekit.ffi.NativeKitTypes.Modifiers.Alt));
    input.consume(Key(new Handle(18),
      nativekit.ffi.NativeKitTypes.Key.A,
      0,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty()));
    input.consume(PointerMove(source, 4.0, 4.0));
    if (moveModifiers
      != (UiModifier.Control | UiModifier.Alt))
      throw new Exception("foreign window must not change pointer modifiers");
    input.consume(WindowStateChanged(source, nativekit.ffi.NativeKitTypes.WindowStateFlags.empty()));
    input.consume(PointerScroll(source, 0, -40, NativeKitTypes.ScrollSource.Wheel));
    if (!wheelModifiers.isEmpty()) throw new Exception("focus loss must clear pointer modifiers");
    input.consume(Key(source,
      nativekit.ffi.NativeKitTypes.Key.LeftControl,
      0,
      InputAction.Press,
      nativekit.ffi.NativeKitTypes.Modifiers.empty()));
    input.detach();
    input.consume(PointerScroll(source, 0, -40, NativeKitTypes.ScrollSource.Wheel));
    if (!wheelModifiers.isEmpty()) throw new Exception("detach must clear pointer modifiers");
    var sameTargetHandlers = 0;
    var immediateTargetHandlers = 0;
    var parentHandlers = 0;
    var eventStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(192.0)};
    var eventRootView = new Column([
      new Keyed("stop", new Button("Stop propagation")),
      new Keyed("immediate", new Button("Stop immediate"))
    ],
      eventStyle);
    var eventRoot = context.submit(new Keyed("event-semantics", eventRootView), frame);
    var stopNode = eventRoot.children[0];
    var immediateNode = eventRoot.children[1];
    stopNode.on(UiEventKind.Click, event -> {
      event.stopPropagation();
    }, UiEventPhase.Target);
    stopNode.on(UiEventKind.Click, _ -> {
      sameTargetHandlers++;
    }, UiEventPhase.Target);
    immediateNode.on(UiEventKind.Click, event -> {
      event.stopImmediatePropagation();
    }, UiEventPhase.Target);
    immediateNode.on(UiEventKind.Click, _ -> {
      immediateTargetHandlers++;
    }, UiEventPhase.Target);
    eventRoot.on(UiEventKind.Click, _ -> {
      parentHandlers++;
    });
    var stopGeometry:ResolvedLayoutItem = cast stopNode.resolved;
    context.pointerDown(stopGeometry.x + 2.0, stopGeometry.y + 2.0, 0);
    context.pointerUp(stopGeometry.x + 2.0, stopGeometry.y + 2.0, 0);
    var immediateGeometry:ResolvedLayoutItem = cast immediateNode.resolved;
    context.pointerDown(immediateGeometry.x + 2.0, immediateGeometry.y + 2.0, 0);
    context.pointerUp(immediateGeometry.x + 2.0, immediateGeometry.y + 2.0, 0);
    if (sameTargetHandlers != 1 || immediateTargetHandlers != 0 || parentHandlers != 0) return 223;

    var sharedStyle = new LayoutStyle();
    new Row([], sharedStyle);
    if (sharedStyle.direction != LayoutDirection.TopToBottom) return 9;

    root = context.submit(makeView(false), frame);
    buttonNode = root.children[0];
    semanticTree = AccessibilityBridge.project(root, null);
    if (!semanticTree[0].states.contains(AccessibilityState.Disabled)) return 26;
    if (context.focus.focusedId != null || context.focusWidget(buttonNode.id)) return 10;
    context.pointerDown(4.0, 4.0, 0);
    context.pointerUp(4.0, 4.0, 0);
    if (clicks != 5 || context.accessibilityAction(buttonNode.id.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1, 1)) return 11;
    return 0;
  }

  private static function checkFrameworkScrollingAndLists(context:UiContext):Int {
    var longContentStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(400.0)};
    // One scroll position across the descriptions below, each the scroll view with its viewport's height: changing the
    // height is building it again, as a rebuild does.
    var scrollController = new ScrollController();
    function scrollViewWithHeight(height:LayoutAxis):ScrollView {
      var viewportStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = height};
      return new ScrollView(
        new Column([new Keyed("message", new Button("Scrollable content"))],
          longContentStyle),
        viewportStyle,
        ScrollAxis.Vertical,
        scrollController,
        // Interaction checks require a visible thumb without advancing the fade animation.
        scrollbarVisibility: haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Always
      );
    }
    var scrollView = scrollViewWithHeight(LayoutAxis.fixed(80.0));
    var viewportStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(80.0)};
    var scrollFrame = new LayoutFrame(256.0, 80.0);
    var scrollRoot = context.submit(scrollView, scrollFrame);
    var contentGeometry:ResolvedLayoutItem = cast scrollRoot.children[0].resolved;
    if (scrollController.maxScrollY != 320.0
      || contentGeometry == null || contentGeometry.clipBounds.height != 80.0) return 25;
    // Scrollbar geometry must match the new viewport on the first resize frame.
    scrollRoot = context.submit(scrollView, scrollFrame);
    scrollView = scrollViewWithHeight(LayoutAxis.fixed(160.0));
    scrollRoot = context.submit(scrollView, new LayoutFrame(256.0, 160.0));
    var resizedTrack:ResolvedLayoutItem = cast scrollRoot.children[1].resolved;
    if (scrollController.viewportHeight != 160.0 || resizedTrack.height != 156.0) return 249;
    // A changed window frame must also invalidate native layout without a style edit.
    scrollView = scrollViewWithHeight(LayoutAxis.grow());
    scrollRoot = context.submit(scrollView, scrollFrame);
    scrollRoot = context.submit(scrollView, new LayoutFrame(256.0, 160.0));
    resizedTrack = cast scrollRoot.children[1].resolved;
    if (scrollController.viewportHeight != 160.0 || resizedTrack.height != 156.0) return 250;
    scrollView = scrollViewWithHeight(LayoutAxis.fixed(80.0));
    scrollRoot = context.submit(scrollView, scrollFrame);
    context.scroll(4.0, 4.0, 0.0, 50.0);
    if (scrollController.offsetY != 50.0 || !context.isDirty()) return 26;
    scrollRoot = context.submit(scrollView, scrollFrame);
    contentGeometry = cast scrollRoot.children[0].resolved;
    if (contentGeometry.transform.ty != -50.0) return 27;
    var nestedScrollControl = scrollRoot.children[0].children[0].children[0];
    nestedScrollControl.on(UiEventKind.KeyDown, event -> {
      if (event.key == UiKey.Down) event.preventDefault();
    });
    if (!context.focusWidget(nestedScrollControl.id)) return 229;
    context.key(UiEventKind.KeyDown, UiKey.Down);
    if (scrollController.offsetY != 50.0) return 230;
    scrollController.jumpTo(0.0, 500.0);
    if (scrollController.offsetY != 320.0 || !context.isDirty()) return 28;
    scrollRoot = context.submit(scrollView, scrollFrame);
    if (scrollRoot.children.length != 2 || scrollRoot.children[1].children.length != 2) return 242;
    var scrollbarThumb = scrollRoot.children[1].children[0];
    var scrollbarSemantics:Semantics = cast scrollbarThumb.semantics;
    var scrollbarLive = scrollbarThumb.liveSemantics;
    if (scrollbarSemantics.role != AccessibilityRole.Slider
      || LiveSemantics.readRangeValue(scrollbarLive, scrollbarSemantics.numericValue) != 320.0
      || LiveSemantics.readRangeMaximum(scrollbarLive, scrollbarSemantics.numericMaximum) != 320.0
      || !context.accessibilityAction(scrollbarThumb.id.value,
      AccessibilityRequestAction.Decrement,
      null,
      -1,
      -1,
      1) || scrollController.offsetY >= 320.0) return 243;
    var scrollbarTrack:ResolvedLayoutItem = cast scrollRoot.children[1].resolved;
    context.pointerDown(scrollbarTrack.x + scrollbarTrack.width * 0.5, scrollbarTrack.y + 4.0, 0);
    context.pointerUp(scrollbarTrack.x + scrollbarTrack.width * 0.5, scrollbarTrack.y + 4.0, 0);
    if (scrollController.offsetY != 0.0) return 246;
    // A browser may deliver the entire swipe in a single move before lift.
    var finger = UiEventData.Touch(new UiTouchData(TouchTool.Finger, 1.0, 0.0, 0.0));
    context.pointerDown(100, 65, 0, UiModifier.empty(), 7, finger);
    context.pointerMove(100, 62, UiModifier.empty(), 7, finger);
    scrollbarCheck(scrollController.offsetY == 0, "a small touch stays a tap");
    context.pointerMove(100, 25, UiModifier.empty(), 7, finger);
    scrollbarCheck(scrollController.offsetY == 40, "the first drag includes the full touch delta");
    context.pointerUp(100, 20, 0, UiModifier.empty(), 7, finger);
    scrollbarCheck(scrollController.offsetY == 45, "lift applies the final touch delta");
    var velocity = new haxeon.ui.gestures.GestureRecognizer.VelocityTracker();
    velocity.add(0, 0, 300);
    velocity.add(0.02, 10, 100);
    velocity.add(0.04, 20, 140);
    velocity.add(0.05, 30, 138);
    velocity.compute(0.05, 8);
    scrollbarCheck(velocity.velocityY > 0 && velocity.velocityX == 600,
      "a reversal follows the final stroke despite lift jitter, independently on each axis");
    velocity.compute(0.16, 8);
    scrollbarCheck(velocity.velocityY == 0, "holding after a reversal stops momentum");

    scrollController.jumpTo(0, 0);
    scrollRoot = context.submit(scrollView, scrollFrame);
    var bar:ResolvedLayoutItem = cast scrollRoot.children[1].resolved;
    var edgeX = bar.x + bar.width - 5, edgeY = bar.y + 35;
    context.pointerDown(edgeX, edgeY, 0, UiModifier.empty(), 7, finger);
    scrollbarCheck(scrollController.isDraggingScrollbar && scrollController.offsetY == 0,
      "touching the track beyond the thumb starts a drag without jumping");
    context.pointerMove(edgeX, edgeY + 10, UiModifier.empty(), 7, finger);
    scrollbarCheck(scrollController.offsetY > 50, "track drag moves in scrollbar coordinates");
    context.pointerCancel(7, edgeX, edgeY + 10, UiModifier.empty(), finger);
    scrollbarCheck(!scrollController.isDraggingScrollbar, "cancel releases the scrollbar range");
    // Keep a captured thumb responsive when a resize clamps the old offset.
    scrollController.jumpTo(0.0, 320.0);
    scrollRoot = context.submit(scrollView, scrollFrame);
    var heldThumb:ResolvedLayoutItem = cast scrollRoot.children[1].children[0].resolved;
    var heldX = heldThumb.x + heldThumb.width * 0.5;
    var heldY = heldThumb.y + heldThumb.height * 0.5;
    scrollController.fling(0, -1200);
    context.pointerDown(heldX, heldY, 0);
    scrollbarCheck(!scrollController.isFlinging, "grabbing the thumb immediately stops momentum");
    if (!context.events.hasPointerCapture(scrollRoot.children[1].children[0].id))
      throw new Exception("Scrollbar resize fixture must capture its visible thumb before resizing");
    scrollView = scrollViewWithHeight(LayoutAxis.fixed(160.0));
    scrollRoot = context.submit(scrollView, new LayoutFrame(256.0, 160.0));
    context.pointerMove(heldX, heldY - 2.0);
    if (scrollController.offsetY >= 240.0 || scrollController.offsetY < 230.0) return 270;
    context.pointerUp(heldX, heldY - 2.0, 0);
    scrollbarCheck(!scrollController.isDraggingScrollbar, "lifting releases the scrollbar range");
    scrollView = scrollViewWithHeight(LayoutAxis.fixed(80.0));
    scrollRoot = context.submit(scrollView, scrollFrame);
    scrollController.jumpTo(0.0, 160.0);
    if (!context.focusWidget(scrollRoot.id)) return 244;
    context.key(UiEventKind.KeyDown, UiKey.Home);
    if (scrollController.offsetY != 0.0) return 245;
    // Stopping an active touch fling must consume the tap so releasing does not click a child button.
    var flingTapClicks = 0;
    var flingTapController = new ScrollController();
    var flingTapBtnStyle = new LayoutStyle {width = LayoutAxis.fixed(200.0), height = LayoutAxis.fixed(60.0)};
    var flingTapContentStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(600.0)};
    var flingTapView = new ScrollView(new Column([new Keyed("btn",
      new Button("Tap", flingTapBtnStyle, () -> flingTapClicks++))],
      flingTapContentStyle),
      new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(200.0)},
      ScrollAxis.Vertical, flingTapController);
    context.submit(new Keyed("fling-tap-scroll", flingTapView), new LayoutFrame(256.0, 200.0));
    flingTapController.fling(0.0, 1200.0);
    scrollbarCheck(flingTapController.isFlinging, "fling should be active before catching tap");
    context.pointerDown(40.0, 30.0, 0, UiModifier.empty(), 9, finger);
    context.pointerUp(40.0, 30.0, 0, UiModifier.empty(), 9, finger);
    scrollbarCheck(!flingTapController.isFlinging, "touch down stops an active fling");
    scrollbarCheck(flingTapClicks == 0, "releasing a fling-stopping tap must not click a child button");
    context.pointerDown(40.0, 30.0, 0, UiModifier.empty(), 9, finger);
    context.pointerUp(40.0, 30.0, 0, UiModifier.empty(), 9, finger);
    scrollbarCheck(flingTapClicks == 1, "subsequent tap after fling stops still clicks the child button");
    var shortViewportStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(300.0)};
    var shortContentStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(100.0)};
    var shortController = new ScrollController();
    function shortScrollWithHeight(height:LayoutAxis):ScrollView {
      var style = shortViewportStyle;
      style.height = height;
      return new ScrollView(new Column([new Keyed("message", new Text("Short content"))], shortContentStyle),
        style, ScrollAxis.Vertical, shortController);
    }
    var shortScroll = shortScrollWithHeight(shortViewportStyle.height);
    context.submit(shortScroll, new LayoutFrame(256.0, 300.0));
    shortScroll = shortScrollWithHeight(LayoutAxis.fixed(200.0));
    var shortRoot = context.submit(shortScroll, new LayoutFrame(256.0, 200.0));
    var shortTrack:ResolvedLayoutItem = cast shortRoot.children[1].resolved;
    if (shortController.maxScrollY != 0.0 || shortTrack.visible) return 269;
    var ownedFirst = new ScrollController(0.0, 40.0);
    var ownedFirstView = new ScrollView(new Column([], longContentStyle),
      viewportStyle,
      ScrollAxis.Vertical,
      ownedFirst);
    context.submit(new Keyed("owned-scroll", ownedFirstView), scrollFrame);
    var ownedReplacement = new ScrollController(0.0, 90.0);
    var ownedReplacementView = new ScrollView(new Column([], longContentStyle),
      viewportStyle,
      ScrollAxis.Vertical,
      ownedReplacement);
    context.submit(new Keyed("owned-scroll", ownedReplacementView), scrollFrame);
    if (ownedFirstView.controller?.value != ownedFirst || ownedReplacementView.controller?.value != ownedReplacement
      || ownedFirst.offsetY != 40.0 || ownedReplacement.offsetY != 90.0) return 1101;
    var emptyViewport = new VirtualViewport(0, 32.0, 350.0, 0.0);
    var topViewport = new VirtualViewport(100000, 32.0, 350.0, 0.0);
    var middleViewport = new VirtualViewport(100000, 32.0, 350.0, 414.0 * 32.0);
    var bottomViewport = new VirtualViewport(100000, 32.0, 350.0, 100000.0 * 32.0);
    if (emptyViewport.count != 0
      || topViewport.first != 0 || topViewport.last != 12 || !topViewport.contains(0) || topViewport.contains(12)
      || middleViewport.first != 413 || middleViewport.last != 426 || bottomViewport.first != 99988
      || bottomViewport.last != 100000 || !bottomViewport.contains(99999)
      || bottomViewport.contains(99987)) return 247;
    var extentViewport = new VirtualExtentViewport([40.0, 80.0, 120.0, 60.0], 120.0, 120.0);
    var extentAtEnd = new VirtualExtentViewport([40.0, 80.0, 120.0, 60.0], 120.0, 1000.0);
    var policy = new VirtualizationPolicy(2, 3);
    var policyFixed = policy.fixed(100000, 32.0, 350.0, 414.0 * 32.0);
    var policyVariable = policy.variable([40.0, 80.0, 120.0, 60.0], 120.0, 120.0);
    if (extentViewport.totalExtent != 300.0 || extentViewport.first != 1
      || extentViewport.last != 4 || extentViewport.startOffset(2) != 120.0 || extentViewport.count != 3
      || extentAtEnd.offset != 180.0 || !extentAtEnd.contains(3) || policyFixed.first != 412
      || policyFixed.last != 428
      || policyVariable.first != 0 || policyVariable.last != 4) return 253;
    var gridController = new ScrollController();
    var gridStyle = new LayoutStyle {width = LayoutAxis.fixed(240.0), height = LayoutAxis.fixed(160.0)};
    var builtCells:Array<String> = [];
    var virtualGrid = new VirtualGrid(1000, 100, 24.0, 80.0, (row, column) -> {
      builtCells.push('$row:$column');
      return new Text('Cell $row,$column');
    }, gridStyle, null, gridController, 240.0, 160.0);
    var gridRoot = context.submit(new Keyed("grid-smoke", virtualGrid), new LayoutFrame(240.0, 160.0));
    var gridSemantics:Semantics = cast gridRoot.semantics;
    if (gridSemantics.role != AccessibilityRole.Grid || gridSemantics.rowCount != 1000
      || gridSemantics.columnCount != 100 || builtCells.length == 0 || builtCells.length > 64) return 248;
    gridController.jumpTo(40.0 * 80.0, 500.0 * 24.0);
    builtCells.truncate(0);
    gridRoot = context.submit(new Keyed("grid-smoke", virtualGrid), new LayoutFrame(240.0, 160.0));
    if (builtCells.length == 0 || builtCells.length > 64) return 249;
    if (builtCells[0] != "499:39") return 250;
    var tableColumns:Array<TableColumn> = [
      new TableColumn("id", "ID", 60.0),
      new TableColumn("name", "Name", 100.0),
      new TableColumn("state", "State", 80.0)
    ];
    var tableStyle = new LayoutStyle {width = LayoutAxis.fixed(240.0), height = LayoutAxis.fixed(184.0)};
    var tableBuiltCells:Array<String> = [];
    var tableSelection = -1;
    var tableCellSelection = -1;
    var tableSortColumn = -1;
    var tableSortAscending = false;
    var tableResizeColumn = -1;
    var tableResizeWidth = 0.0;
    var tableController = new ScrollController();
    var table = new TableView(100000, tableColumns, 24.0, (row, column) -> {
      tableBuiltCells.push('$row:${column.key}');
      return new Text('$row ${column.label}');
    }, tableStyle, null, tableController, 240.0, 184.0, 24.0, 2, (row:Int) -> {
      tableSelection = row;
    }, 0, (row:Int, column:Int) -> {
      tableCellSelection = row * 10 + column;
    }, -1, true, (column:Int, ascending:Bool) -> {
      tableSortColumn = column;
      tableSortAscending = ascending;
    }, (column:Int, width:Float) -> {
      tableResizeColumn = column;
      tableResizeWidth = width;
    });
    var tableRoot = context.submit(new Keyed("table-smoke", table), new LayoutFrame(240.0, 184.0));
    var tableSemantics:Semantics = cast tableRoot.semantics;
    var headerViewport = tableRoot.children[0];
    var headerContent = headerViewport.children[0];
    var firstHeaderSemantics:Null<Semantics> = headerContent.children[0].semantics;
    var initiallySelected = -1;
    tableRoot.walk(node -> {
      var semantics:Null<Semantics> = node.semantics;
      if (semantics != null && semantics.role == AccessibilityRole.Cell
        && semantics.states.contains(AccessibilityState.Selected))
        initiallySelected = semantics.rowIndex * 10 + semantics.columnIndex;
    });
    if (tableSemantics.role != AccessibilityRole.Grid || tableSemantics.rowCount != 100000
      || tableSemantics.columnCount
      != 3 || initiallySelected != 20 || tableBuiltCells.length == 0 || tableBuiltCells.length > 64
      || firstHeaderSemantics == null || firstHeaderSemantics.role != AccessibilityRole.ColumnHeader) return 251;
    context.pointerDown(12.0, 24.0 + 3.0 * 24.0 + 12.0, 0);
    context.pointerUp(12.0, 24.0 + 3.0 * 24.0 + 12.0, 0);
    if (tableSelection != 3) return 252;
    var selectedCell:Null<RenderNode> = null;
    tableRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Cell
        && node.semantics.rowIndex == 3 && node.semantics.columnIndex == 0) selectedCell = node;
    });
    if (selectedCell == null || !context.focusWidget(selectedCell.id)) return 254;
    context.key(UiEventKind.KeyDown, UiKey.Down);
    if (tableSelection != 4 || tableCellSelection != 40) return 255;
    context.key(UiEventKind.KeyDown, UiKey.Right);
    if (tableSelection != 4 || tableCellSelection != 41) return 256;
    context.pointerDown(12.0, 12.0, 0);
    context.pointerUp(12.0, 12.0, 0);
    if (tableSortColumn != 0 || !tableSortAscending) return 257;
    context.pointerDown(58.0, 12.0, 0);
    context.pointerMove(78.0, 12.0);
    context.pointerUp(78.0, 12.0, 0);
    // The table keeps the width the user gave; the caller's column still gives its own.
    if (tableColumns[0].width != 60.0 || tableResizeColumn != 0 || tableResizeWidth != 80.0) return 258;
    tableRoot = context.submit(new Keyed("table-smoke", table), new LayoutFrame(240.0, 184.0));
    var resizedHeader = tableRoot.children[0].children[0].children[0].resolved;
    if (resizedHeader == null || resizedHeader.width != 80.0 || tableController.maxScrollX != 20.0) return 259;
    // Columns described anew with the widths the caller gave keep the user's; a different width replaces it.
    function describedTable(firstWidth:Float):TableView
      return new TableView(100000, [
        new TableColumn("id", "ID", firstWidth),
        new TableColumn("name", "Name", 100.0),
        new TableColumn("state", "State", 80.0)
      ], 24.0, (row, column) -> new Text('$row ${column.label}'), tableStyle, null, tableController, 240.0,
        184.0);
    tableRoot = context.submit(new Keyed("table-smoke", describedTable(60.0)), new LayoutFrame(240.0, 184.0));
    var keptHeader = tableRoot.children[0].children[0].children[0].resolved;
    if (keptHeader == null || keptHeader.width != 80.0) return 1102;
    tableRoot = context.submit(new Keyed("table-smoke", describedTable(70.0)), new LayoutFrame(240.0, 184.0));
    var givenHeader = tableRoot.children[0].children[0].children[0].resolved;
    if (givenHeader == null || givenHeader.width != 70.0) return 1103;
    var builtRows:Array<Int> = [];
    var listController = new ScrollController();
    var virtualStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(80.0)};
    var virtualList = new VirtualList(100, 20.0, index -> {
      builtRows.push(index);
      return new Text('Row $index');
    }, virtualStyle, null, listController, 80.0);
    var virtualRoot = context.submit(new Keyed("virtual-smoke", virtualList), new LayoutFrame(256.0, 80.0));
    var virtualSemantics:Semantics = cast virtualRoot.semantics;
    var firstVirtualRowId = 0;
    // The window: from the first row the list built to after the last.
    var windowFirst = -1, windowLast = -1;
    function window(node:RenderNode):Void {
      var semantics:Null<Semantics> = node.semantics;
      if (semantics == null || semantics.role != AccessibilityRole.CollectionItem) return;
      if (windowFirst < 0 || semantics.positionInSet - 1 < windowFirst) windowFirst = semantics.positionInSet - 1;
      if (semantics.positionInSet > windowLast) windowLast = semantics.positionInSet;
    }
    virtualRoot.walk(node -> {
      window(node);
      var semantics:Null<Semantics> = node.semantics;
      if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
        && semantics.positionInSet == 1) firstVirtualRowId = node.id.value;
    });
    if (virtualSemantics.role != AccessibilityRole.Collection
      || virtualSemantics.setSize != 100 || builtRows.length >= 12 || listController.maxScrollY != 1920.0
      || windowFirst != 0 || windowLast != 6
      || firstVirtualRowId == 0) return 67;
    listController.jumpTo(0.0, 500.0);
    builtRows.truncate(0);
    virtualRoot = context.submit(new Keyed("virtual-smoke", virtualList), new LayoutFrame(256.0, 80.0));
    var scrolledVirtualRowId = 0;
    windowFirst = -1;
    windowLast = -1;
    virtualRoot.walk(node -> {
      window(node);
      var semantics:Null<Semantics> = node.semantics;
      if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
        && semantics.positionInSet == 25) scrolledVirtualRowId = node.id.value;
    });
    if (builtRows.length >= 12 || builtRows.length == 0 || builtRows[0] < 24
      || builtRows[0] > 25 || listController.offsetY != 500.0 || windowFirst != 24
      || windowLast != 31 || scrolledVirtualRowId == 0
      || scrolledVirtualRowId == firstVirtualRowId) return 68;
    var largeListController = new ScrollController();
    var largeVirtualStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(350.0)};
    var largeBuiltRows:Array<Int> = [];
    var largeVirtualList = new VirtualList(100000, 32.0, index -> {
      largeBuiltRows.push(index);
      return new Text('Row ${index + 1}');
    }, largeVirtualStyle, null, largeListController, 350.0);
    context.submit(new Keyed("large-virtual-list", largeVirtualList), new LayoutFrame(256.0, 350.0));
    if (largeBuiltRows.length == 0 || largeBuiltRows.length > 16) return 104;
    largeListController.jumpTo(0.0, 414.0 * 32.0);
    largeBuiltRows.truncate(0);
    var _ = context.submit(new Keyed("large-virtual-list", largeVirtualList), new LayoutFrame(256.0, 350.0));
    if (largeBuiltRows.length == 0
      || largeBuiltRows.length > 16 || largeBuiltRows[0] != 413
      || largeListController.offsetY != 13248.0) return 103;
    var modelBuiltRows:Array<Int> = [];
    var modelSelection = -1;
    var model = new SmokeListModel(100000, modelBuiltRows);
    var modelController = new ScrollController();
    var modelStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(120.0)};
    var modelListController = new ListController();
    var modelList = new ListView(model, modelStyle, modelController, 120.0, -1,
      index -> {
        modelSelection = index;
      }, listController: modelListController);
    var modelRoot = context.submit(new Keyed("model-list-smoke", modelList), new LayoutFrame(256.0, 120.0));
    var modelSemantics:Semantics = cast modelRoot.semantics;
    var firstModelRowId = 0;
    modelRoot.walk(node -> {
      var semantics:Null<Semantics> = node.semantics;
      if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
        && semantics.positionInSet == 1) firstModelRowId = node.id.value;
    });
    var firstModelExtentCalls = model.extentCalls;
    if (modelSemantics.role != AccessibilityRole.Collection || modelSemantics.setSize != 100000
      || modelBuiltRows.length == 0 || modelBuiltRows.length > 16 || firstModelExtentCalls <= 0
      || firstModelExtentCalls >= 100000 || modelBuiltRows[0] != 0
      || modelController.maxScrollY <= 0.0) return 160;
    modelController.jumpTo(0.0, model.offsetBefore(50000));
    modelBuiltRows.truncate(0);
    modelRoot = context.submit(new Keyed("model-list-smoke", modelList), new LayoutFrame(256.0, 120.0));
    var scrolledModelRowId = 0;
    modelRoot.walk(node -> {
      var semantics:Null<Semantics> = node.semantics;
      if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
        && semantics.positionInSet == 50000) scrolledModelRowId = node.id.value;
    });
    if (modelBuiltRows.length == 0 || modelBuiltRows.length > 16
      || modelBuiltRows[0] != 49999 || model.extentCalls <= firstModelExtentCalls || model.extentCalls >= 100000
      || scrolledModelRowId == 0 || scrolledModelRowId == firstModelRowId) return 161;
    var incrementalExtentCalls = model.extentCalls;
    model.bumpExtent(50000);
    modelBuiltRows.truncate(0);
    modelRoot = context.submit(new Keyed("model-list-smoke", modelList), new LayoutFrame(256.0, 120.0));
    if (model.extentCalls <= incrementalExtentCalls
      || modelListController.extentMeasurements != model.extentCalls || modelListController.extentReuses <= 0)
      return 174;
    if (!modelListController.select(50000) || modelListController.selectedIndex != 50000 || modelSelection != 50000)
      return 162;
    modelRoot = context.submit(new Keyed("model-list-smoke", modelList), new LayoutFrame(256.0, 120.0));
    var selectedModelItem:Null<RenderNode> = null;
    modelRoot.walk(node -> {
      var nodeSemantics:Null<Semantics> = node.semantics;
      if (nodeSemantics != null && nodeSemantics.role == AccessibilityRole.CollectionItem
        && nodeSemantics.positionInSet == 50001) selectedModelItem = node;
    });
    if (selectedModelItem == null) return 163;
    var selectedModelSemantics:Null<Semantics> = selectedModelItem.semantics;
    if (selectedModelSemantics == null
      || !selectedModelSemantics.states.contains(AccessibilityState.Selected)) return 164;
    if (!context.focusWidget(selectedModelItem.id)) return 166;
    context.key(UiEventKind.KeyDown, UiKey.Down);
    if (modelListController.selectedIndex != 50001 || modelSelection != 50001) return 167;
    if (!modelListController.scrollTo(0) || modelController.offsetY != 0.0) return 165;
    return 0;
  }

  private static function checkFrameworkTreesMenusAndTabs(context:UiContext):Int {
    var treeBuiltKeys:Array<String> = [];
    var treeSelection:String = "";
    var treeExpansionKey:String = "";
    var treeExpansionValue = false;
    var treeModel = new SmokeTreeModel(treeBuiltKeys);
    var treeController = new ScrollController();
    var treeStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(120.0)};
    // The tree is described afresh with or without a state-ready callback; its state lives in its controller.
    var smokeItems = new TreeController();
    function smokeTree(?onStateReady:TreeController->Void):TreeView
      return new TreeView(treeModel, treeStyle, treeController, 120.0, null, null,
        nodeKey -> {
          treeSelection = nodeKey;
        }, null, (nodeKey, expanded) -> {
        treeExpansionKey = nodeKey;
        treeExpansionValue = expanded;
      }, onStateReady:, treeController: smokeItems);
    var tree = smokeTree();
    var treeRoot = context.submit(tree, new LayoutFrame(256.0, 120.0));
    var treeSemantics:Semantics = cast treeRoot.semantics;
    if (treeSemantics.role != AccessibilityRole.Tree || treeSemantics.setSize <= 100000
      || treeBuiltKeys.length == 0 || treeBuiltKeys.length > 16 || treeBuiltKeys[0] != "root:0"
      || !smokeItems.isExpanded("root:0") || treeModel.extentCalls > 16
      || treeModel.childCalls >= 100000) return 168;
    if (!smokeItems.select("root:0:child:2") || treeSelection != "root:0:child:2") return 169;
    if (!smokeItems.scrollTo("root:0:child:2") || treeController.offsetY <= 0.0) return 170;
    // External controllers synchronize after retained state loads, without a feedback callback.
    var treeStateReady = false;
    tree = smokeTree(current -> {
      treeStateReady = true;
      current.select("root:0:child:1", false);
      current.scrollIntoView("root:0:child:1");
    });
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    if (!treeStateReady || smokeItems.selectedKey != "root:0:child:1" || treeSelection
      != "root:0:child:2")
      throw new Exception("TreeView state-ready synchronization must retain silent external selection");
    // Rows measured in this frame move the window's anchor once more; a row already in view then stays put.
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    var offsetBeforeReveal = treeController.offsetY;
    smokeItems.scrollIntoView("root:0:child:1");
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    if (treeController.offsetY != offsetBeforeReveal)
      throw new Exception("TreeView must not scroll a row that is already fully visible");
    tree = smokeTree();
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    if (!smokeItems.setExpanded("root:0", false) || treeExpansionKey != "root:0" || treeExpansionValue) return 171;
    // Toggling immediately after a tree revision must find the visible row
    // even before a new viewport build materializes its entry.
    if (!smokeItems.toggleExpanded("root:0")
      || !smokeItems.isExpanded("root:0") || !smokeItems.toggleExpanded("root:0")
      || smokeItems.isExpanded("root:0")) return 175;
    smokeItems.scrollTo("root:0");
    treeBuiltKeys.truncate(0);
    treeRoot = context.submit(tree, new LayoutFrame(256.0, 120.0));
    if (treeBuiltKeys.length == 0 || treeBuiltKeys[0] != "root:0" || smokeItems.isExpanded("root:0")) return 172;
    if (!smokeItems.toggleExpanded("root:0") || !smokeItems.isExpanded("root:0")) return 173;
    if (smokeItems.toggleExpanded("no-longer-visible")
      || smokeItems.setExpanded("no-longer-visible", true)) return 174;
    // A directory hint keeps an empty folder expandable with no child rows.
    var emptyFolderItems = new TreeController();
    var emptyFolderTree = new TreeView(treeModel, treeStyle, new ScrollController(),
      120.0, hasChildrenHint: key -> key == "root:0" || key == "root:0:child:2",
      treeController: emptyFolderItems);
    context.submit(new Keyed("empty-folder-tree-smoke", emptyFolderTree), new LayoutFrame(256.0, 120.0));
    if (!emptyFolderItems.toggleExpanded("root:0:child:2")
      || !emptyFolderItems.isExpanded("root:0:child:2")) return 176;
    context.submit(new Keyed("empty-folder-tree-smoke", emptyFolderTree), new LayoutFrame(256.0, 120.0));
    if (!emptyFolderItems.isExpanded("root:0:child:2")
      || !emptyFolderItems.toggleExpanded("root:0:child:2")
      || emptyFolderItems.isExpanded("root:0:child:2")) return 177;
    // Exercise the session capacity and the framework as one realistic,
    // nested settings tree. The custom painter sits between ordinary text
    // siblings inside the clipped, scrollable content.
    var pressureCanvasStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(24.0)};
    var pressureChildren:Array<Keyed> = [new Keyed("before-custom",
      new Text("Before custom canvas")),
      new Keyed("custom-canvas", new CanvasView((canvas,
      geometry) -> {
        canvas.fillRect(new Rect(0.0, 0.0, geometry.width, geometry.height),
          Color.rgba(0.2, 0.4, 0.7, 1.0));
      }, pressureCanvasStyle, "Custom settings illustration")), new Keyed("after-custom",
        new Text("After custom canvas"))];
    for (index in 0...2000) {
      var row = new SizedBox(new Text('Setting $index'), LayoutAxis.grow(), LayoutAxis.fixed(24.0));
      pressureChildren.push(new Keyed('setting:$index', row));
    }
    var pressureContentStyle = new LayoutStyle();
    pressureContentStyle.width = LayoutAxis.grow();
    var pressureContent = new Column(pressureChildren, pressureContentStyle);
    var innerViewportStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(128.0)};
    var innerController = new ScrollController();
    var innerScroll = new ScrollView(pressureContent,
      innerViewportStyle,
      ScrollAxis.Vertical,
      innerController);
    var outerContentStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fit()};
    var outerContent = new Column([
      new Keyed("pressure-heading", new Text("Settings")),
      new Keyed("pressure-inner", innerScroll),
      new Keyed("pressure-tail",
        new SizedBox(new Text("End of section"), LayoutAxis.grow(), LayoutAxis.fixed(500.0)))
    ],
      outerContentStyle);
    var outerViewportStyle = new LayoutStyle {width = LayoutAxis.fixed(256.0), height = LayoutAxis.fixed(192.0)};
    var outerController = new ScrollController();
    var pressureView = new ScrollView(outerContent,
      outerViewportStyle,
      ScrollAxis.Vertical,
      outerController);
    var pressureRoot = context.submit(new Keyed("pressure-outer-scroll", pressureView),
      new LayoutFrame(256.0, 192.0));
    var pressureNodeCount = 0;
    pressureRoot.walk(_ -> {
      pressureNodeCount++;
    });
    var innerNode = pressureRoot.children[0].children[0].children[1];
    var innerGeometry:ResolvedLayoutItem = cast innerNode.resolved;
    var customNode = innerNode.children[0].children[0].children[1];
    var customParent:RenderNode = cast customNode.parent;
    if (pressureNodeCount < 4000 || innerGeometry.height != 128.0
      || innerController.maxScrollY < 47000.0 || outerController.maxScrollY < 300.0 || customParent == null
      || customNode.visualKind != LayoutVisualKind.Custom || customParent.children[0].visualKind
      != LayoutVisualKind.Text || customParent.children[2].visualKind != LayoutVisualKind.Text) return 101;
    context.scroll(innerGeometry.x + 4.0, innerGeometry.y + 4.0, 0.0, 60.0);
    if (innerController.offsetY != 60.0 || outerController.offsetY != 0.0) return 102;
    context.scroll(4.0, 180.0, 0.0, 50.0);
    if (outerController.offsetY != 50.0) return 103;

    var returnFocusView = new Button("Return focus");
    var returnFocusRoot = context.submit(new Keyed("Return focus", returnFocusView),
      new LayoutFrame(256.0, 192.0));
    context.windowFocusGained();
    if (!context.focusWidget(returnFocusRoot.id)) return 69;
    var dialogDismissals = 0;
    var dialog = new Dialog("Settings", new Button("Apply"), () -> {
      dialogDismissals++;
    }, 240.0);
    var dialogFrame = new LayoutFrame(256.0, 192.0);
    var modalStack = new Stack([
      new StackChild("background", new Text("Background"), 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow()),
      new StackChild("dialog-layer", dialog, 0.0, 0.0, 10, LayoutAxis.grow(), LayoutAxis.grow())
    ]);
    var focusFrameRequests = 0;
    context.onAnimationFrameRequested = () -> focusFrameRequests++;
    var dialogRoot = context.submit(new Keyed("modal-stack", modalStack), dialogFrame);
    var lastFocusable:Null<NodeId> = null;
    dialogRoot.walk(node -> {
      if (node.focusable) lastFocusable = node.id;
    });
    var dialogFocus = lastFocusable;
    var dialogLayer = dialogRoot.children[1];
    var dialogPanelGeometry:ResolvedLayoutItem = cast dialogLayer.children[1].children[0].resolved;
    var centeredDialogX = 128.0 - dialogPanelGeometry.width * 0.5;
    var centeredDialogY = 96.0 - dialogPanelGeometry.height * 0.5;
    if (dialogFocus == null || context.focus.focusedId == null || !context.focus.focusedId.equals(dialogFocus)
      || dialogPanelGeometry.x < centeredDialogX - 0.1 || dialogPanelGeometry.x > centeredDialogX + 0.1
      || dialogPanelGeometry.y < centeredDialogY - 0.1
      || dialogPanelGeometry.y > centeredDialogY + 0.1) return 70;
    if (focusFrameRequests == 0) throw new Exception("Initial dialog focus must request a frame");
    var requestsBeforeBlur = focusFrameRequests;
    context.windowFocusLost();
    var suspendedFocus = context.keyboardFocusTarget();
    if (context.focus.focusedId != null || suspendedFocus == null || !suspendedFocus.equals(dialogFocus))
      throw new Exception("Window deactivation must retain the dialog keyboard target for inspection");
    if (focusFrameRequests <= requestsBeforeBlur) throw new Exception("Window deactivation must request a frame");
    var requestsBeforeActivation = focusFrameRequests;
    context.windowFocusGained();
    if (focusFrameRequests <= requestsBeforeActivation || context.focus.focusedId == null
      || !context.focus.focusedId.equals(dialogFocus))
      throw new Exception("Window deactivation and activation must request frames for their focus changes");
    context.onAnimationFrameRequested = null;
    var modalSemantics = AccessibilityBridge.project(dialogRoot, dialogFocus);
    for (semanticNode in modalSemantics) if (semanticNode.semantics.label == "Background") return 79;
    context.key(UiEventKind.KeyDown, UiKey.Escape);
    if (dialogDismissals != 1) return 71;
    returnFocusRoot = context.submit(new Keyed("Return focus", returnFocusView), dialogFrame);
    if (context.focus.focusedId == null || !context.focus.focusedId.equals(returnFocusRoot.id)) return 72;

    var popupDismissals = 0;
    var popup = new Popup(new Button("Popup action"), 100.0, 60.0, null, () -> {
      popupDismissals++;
    });
    var popupRoot = context.submit(new Keyed("popup-smoke", popup), dialogFrame);
    context.pointerDown(5.0, 5.0, 0);
    context.pointerUp(5.0, 5.0, 0);
    if (popupDismissals != 1 || popupRoot.children[0].resolved == null) return 73;

    var selectedMenuItem = "";
    var menuDismissals = 0;
    var menu = new Menu([new MenuItem("open", "Open", () -> {
      selectedMenuItem = "open";
    }), new MenuItem("disabled", "Unavailable", null, false)], 32.0, 24.0, () -> {
      menuDismissals++;
    }, selectFirstOnOpen: true);
    var menuRoot = context.submit(new Keyed("menu-smoke", menu), dialogFrame);
    var menuGeometry:ResolvedLayoutItem = cast menuRoot.children[1].resolved;
    if (context.focus.focusedId == null
      || menuRoot.children[0].style.background.alpha != 0.0 || (menuGeometry.x
      - (dialogFrame.width - menuGeometry.width - 8.0).clamp(8.0, 32.0)).abs() > 0.1 || menuGeometry.y != 24.0
      || menuRoot.children[1].style.radius.topLeft != 6.0)
      throw new Exception('Menu at ${menuGeometry.x}, ${menuGeometry.y} (${menuGeometry.width} wide) in a ${dialogFrame.width} frame (check 74)');
    context.key(UiEventKind.KeyDown, UiKey.Enter);
    var disabledMenuPresent = false;
    menuRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.MenuItem
        && node.semantics.label == "Unavailable" && !node.enabled) disabledMenuPresent = true;
    });
    if (selectedMenuItem != "open" || menuDismissals != 1 || !disabledMenuPresent) return 75;

    var unavailableMenuDismissals = 0;
    var unavailableMenu = new Menu([new MenuItem("disabled-only", "Unavailable", null, false)], 4.0, 4.0, () -> {
      unavailableMenuDismissals++;
    });
    var unavailableMenuRoot = context.submit(new Keyed("unavailable-menu-smoke", unavailableMenu), dialogFrame);
    if (context.focus.focusedId == null) return 1016;
    // A menu that fits to the right of its anchor opens there.
    var unavailableMenuBounds = unavailableMenuRoot.children[1].resolved;
    if (unavailableMenuBounds == null
      || (unavailableMenuBounds.x - 8.0).abs() > 0.1
      || (unavailableMenuBounds.y - 8.0).abs() > 0.1) return 1019;
    context.key(UiEventKind.KeyDown, UiKey.Escape);
    if (unavailableMenuDismissals != 1) return 1017;

    var overflowChoice = -1;
    var overflowMenuItems:Array<MenuItem> = [];
    for (index in 0...18) {
      var choice = index;
      overflowMenuItems.push(new MenuItem("choice-" + index, "Choice " + index, () -> {
        overflowChoice = choice;
      }));
    }
    var overflowMenu = new Menu(overflowMenuItems, 250.0, 115.0, selectFirstOnOpen: true);
    var overflowMenuFrame = new LayoutFrame(256.0, 120.0);
    var overflowMenuRoot = context.submit(new Keyed("overflow-menu-smoke", overflowMenu), overflowMenuFrame);
    var overflowMenuBounds = overflowMenuRoot.children[1].resolved;
    if (overflowMenuBounds == null || overflowMenuBounds.x < 0 || overflowMenuBounds.y < 0 || overflowMenuBounds.x
      + overflowMenuBounds.width > 256.1 || overflowMenuBounds.y + overflowMenuBounds.height > 120.1) return 1008;
    // Without room to the right, the menu opens to the left of its anchor.
    if ((overflowMenuBounds.x + overflowMenuBounds.width - 248.0).abs() > 0.1) return 1020;
    for (overflowIndex in 0...17) {
      context.key(UiEventKind.KeyDown, UiKey.Down);
      overflowMenuRoot = context.submit(new Keyed("overflow-menu-smoke", overflowMenu), overflowMenuFrame);
      var stepFocus = context.focus.focusedId;
      if (stepFocus == null) return 1013;
      var stepItem = overflowMenuRoot.find(stepFocus);
      if (stepItem == null
        || stepItem.semantics == null
        || stepItem.semantics.label != "Choice " + (overflowIndex + 1)) return 1014;
    }
    var focusedOverflowItem = context.focus.focusedId;
    if (focusedOverflowItem == null) return 1009;
    var lastOverflowItem = overflowMenuRoot.find(focusedOverflowItem);
    if (lastOverflowItem == null
      || lastOverflowItem.semantics == null || lastOverflowItem.semantics.label != "Choice 17") return 1010;
    var lastOverflowGeometry = lastOverflowItem.resolved;
    if (lastOverflowGeometry == null || !lastOverflowGeometry.visible) return 1011;
    var lastOverflowBounds = lastOverflowGeometry.viewportBounds();
    if (lastOverflowBounds.y < 0 || lastOverflowBounds.y + lastOverflowBounds.height > 120.1) return 1015;
    context.key(UiEventKind.KeyDown, UiKey.Enter);
    if (overflowChoice != 17) return 1012;

    var longMenuLabel = "Attach existing Codex thread with a very long descriptive name…";
    var boundedMenu = new Menu([new MenuItem("long-action", longMenuLabel)], 799.0, 399.0);
    var boundedMenuFrame = new LayoutFrame(800.0, 400.0);
    var boundedMenuRoot = context.submit(new Keyed("bounded-menu-smoke", boundedMenu), boundedMenuFrame);
    boundedMenuRoot = context.submit(new Keyed("bounded-menu-smoke", boundedMenu), boundedMenuFrame);
    var boundedMenuBounds = boundedMenuRoot.children[1].resolved;
    if (boundedMenuBounds == null || boundedMenuBounds.width > 360.1
      || boundedMenuBounds.x < 7.9 || boundedMenuBounds.x + boundedMenuBounds.width > 792.1) return 1021;
    var hasEllipsis = false, hasFullActionName = false;
    boundedMenuRoot.walk(node -> {
      var shown = node.resolved == null ? null : (cast node.resolved:ResolvedLayoutItem).shownText;
      if (shown != null && shown != longMenuLabel && shown.endsWith("…")) hasEllipsis = true;
      if (node.semantics != null && node.semantics.role == AccessibilityRole.MenuItem
        && node.semantics.label == longMenuLabel) hasFullActionName = true;
    });
    if (!hasEllipsis || !hasFullActionName) return 1022;
    var narrowMenuRoot = context.submit(new Keyed("bounded-menu-smoke", boundedMenu),
      new LayoutFrame(180.0, 200.0));
    narrowMenuRoot = context.submit(new Keyed("bounded-menu-smoke", boundedMenu),
      new LayoutFrame(180.0, 200.0));
    var narrowMenuBounds = narrowMenuRoot.children[1].resolved;
    if (narrowMenuBounds == null
      || narrowMenuBounds.x < 7.9 || narrowMenuBounds.x + narrowMenuBounds.width > 172.1) return 1023;

    context.pointerLeave();
    var tooltip = new Tooltip(new Button("Anchor"), new Text("Hint"));
    var tooltipFrame = new LayoutFrame(256.0, 192.0);
    var tooltipRoot = context.submit(new Keyed("tooltip-smoke", tooltip), tooltipFrame);
    var tooltipGeometry:ResolvedLayoutItem = cast tooltipRoot.children[1].resolved;
    var tooltipRootGeometry:ResolvedLayoutItem = cast tooltipRoot.resolved;
    var anchorGeometry:ResolvedLayoutItem = cast tooltipRoot.children[0].resolved;
    if (tooltipRootGeometry.height < anchorGeometry.height) return 101;
    if (tooltipGeometry.visible) return 76;
    context.pointerMove(anchorGeometry.x + 4.0, anchorGeometry.y + 4.0);
    tooltipRoot = context.submit(new Keyed("tooltip-smoke", tooltip), tooltipFrame);
    tooltipGeometry = cast tooltipRoot.children[1].resolved;
    if (!tooltipGeometry.visible) return 77;
    context.pointerMove(250.0, 190.0);
    tooltipRoot = context.submit(new Keyed("tooltip-smoke", tooltip), tooltipFrame);
    tooltipGeometry = cast tooltipRoot.children[1].resolved;
    if (tooltipGeometry.visible) return 78;
    var tooltipCardStyle = new LayoutStyle {
      width = LayoutAxis.fixed(220.0),
      height = LayoutAxis.fit(),
      padding = new Insets(12.0, 12.0, 12.0, 12.0),
      childGap = 6.0
    };
    var tooltipCard = new Column([
      new Keyed("heading", new Text("Open an overlay")),
      new Keyed("anchor",
        new Tooltip(new Button("Hover for tooltip"), new Text("Hint")))
    ],
      tooltipCardStyle);
    var tooltipCardRoot = context.submit(new Keyed("tooltip-card", tooltipCard), tooltipFrame);
    var tooltipCardGeometry:ResolvedLayoutItem = cast tooltipCardRoot.resolved;
    var tooltipCardAnchor:ResolvedLayoutItem = cast tooltipCardRoot.children[1].children[0].resolved;
    if (tooltipCardAnchor.y + tooltipCardAnchor.height
      > tooltipCardGeometry.y + tooltipCardGeometry.height - 12.0 + 0.1) return 103;

    var radioChanges = 0;
    var radioValue = "red";
    function radioView():RadioGroup
      return new RadioGroup([
        new RadioOption("red", "Red", "red"),
        new RadioOption("blocked", "Blocked", "blocked", false),
        new RadioOption("green", "Green", "green")
      ], radioValue, next -> {
        radioChanges++;
        radioValue = next;
      });
    var radioGroup = radioView();
    var radioFrame = new LayoutFrame(256.0, 192.0);
    var radioRoot = context.submit(radioGroup, radioFrame);
    if (radioRoot.children.length != 3 || !hasState(radioRoot.children[0], AccessibilityState.Selected)
      || !context.focusWidget(radioRoot.children[0].id)) return 92;
    var radioIndicator:ResolvedLayoutItem = cast radioRoot.children[0].children[0].resolved;
    var radioDot:ResolvedLayoutItem = cast radioRoot.children[0].children[0].children[0].resolved;
    if (((radioIndicator.x + radioIndicator.width * 0.5) - (radioDot.x + radioDot.width * 0.5)).abs() > 0.01
      || ((radioIndicator.y + radioIndicator.height * 0.5) - (radioDot.y + radioDot.height * 0.5)).abs()
      > 0.01) return 253;
    context.key(UiEventKind.KeyDown, UiKey.Right);
    if (radioValue != "green" || radioChanges != 1
      || context.focus.focusedId == null || !context.focus.focusedId.equals(radioRoot.children[2].id)) return 93;
    radioRoot = context.submit(radioView(), radioFrame);
    if (!hasState(radioRoot.children[2], AccessibilityState.Selected)) return 94;

    var tabChanges = 0;
    var retainedHeaderBuilds = 0;
    var retainedHeaderBuilt = function(_:String, _:haxeon.ui.core.RenderNode):Void {
      retainedHeaderBuilds++;
    };
    var firstPage = new Text("first page"), secondPage = new Text("second page");
    function retainedTabs(selected:String, firstLabel:String):Tabs {
      return new Tabs([new TabItem("first", firstLabel, firstPage), new TabItem("second", "Second", secondPage)],
        selected,
        selectionMode: haxeon.ui.widgets.controls.Tabs.TabsSelectionMode.Controlled,
        onTabHeaderBuilt: retainedHeaderBuilt);
    }
    context.submit(retainedTabs("first", "First"), new LayoutFrame(320, 192));
    context.submit(retainedTabs("first", "First"), new LayoutFrame(320, 192));
    if (retainedHeaderBuilds != 2) throw new Exception("Tabs described with equal inputs must keep their headers");
    context.submit(retainedTabs("second", "First"), new LayoutFrame(320, 192));
    if (retainedHeaderBuilds != 4) throw new Exception("Selection changes must build the tab headers again");
    context.submit(retainedTabs("second", "First *"), new LayoutFrame(320, 192));
    if (retainedHeaderBuilds != 6) throw new Exception("Label changes must build the tab headers again");
    var onTabChange = function(_:String):Void {
      tabChanges++;
    };
    var tabs = new Tabs([
      new TabItem("first", "First", new Text("First page")),
      new TabItem("second", "Second", new Text("Second page")),
      new TabItem("locked", "Locked", new Text("Locked page"), false)
    ], "first", onTabChange);
    var tabsFrame = new LayoutFrame(256.0, 192.0);
    var tabsRoot = context.submit(tabs, tabsFrame);
    var secondTab = tabStrip(tabsRoot).children[1].children[0];
    var secondTabGeometry:ResolvedLayoutItem = cast secondTab.resolved;
    context.pointerDown(secondTabGeometry.x + 2.0, secondTabGeometry.y + 2.0, 0);
    context.pointerUp(secondTabGeometry.x + 2.0, secondTabGeometry.y + 2.0, 0);
    if (tabChanges != 1) return 95;
    tabsRoot = context.submit(tabs, tabsFrame);
    var secondPage:Semantics = cast tabsRoot.children[1].semantics;
    if (secondPage.role != AccessibilityRole.TabPanel || secondPage.label != "Second"
      || !hasState(tabStrip(tabsRoot).children[1].children[0], AccessibilityState.Selected)) return 96;
    if (!context.focusWidget(tabStrip(tabsRoot).children[1].children[0].id)) return 97;
    context.key(UiEventKind.KeyDown, UiKey.Left);
    if (tabs.selectedKey != "first" || context.focus.focusedId == null
      || !context.focus.focusedId.equals(tabStrip(tabsRoot).children[0].children[0].id)) return 98;

    var tabMenus = 0;
    var menuTab = "";
    // The same key keeps the strip and its local selection.
    tabs = new Tabs(tabs.items, "first", onTabChange, onTabContextMenu: (key, event) -> {
      tabMenus++;
      menuTab = key;
    });
    tabsRoot = context.submit(tabs, tabsFrame);
    var tabContextGeometry = tabStrip(tabsRoot).children[1].children[0].resolved;
    if (tabContextGeometry == null) return 1001;
    context.pointerDown(tabContextGeometry.x + 2.0, tabContextGeometry.y + 2.0, 1);
    context.pointerUp(tabContextGeometry.x + 2.0, tabContextGeometry.y + 2.0, 1);
    if (tabMenus != 1 || menuTab != "second" || tabs.selectedKey != "first" || tabChanges != 2) return 1002;
    if (!context.focusWidget(tabStrip(tabsRoot).children[0].children[0].id)) return 1003;
    context.key(UiEventKind.KeyDown, UiKey.F10);
    if (tabMenus != 1) return 1004;
    context.key(UiEventKind.KeyDown, UiKey.F10, UiModifier.Shift);
    if (tabMenus != 2 || menuTab != "first" || tabs.selectedKey != "first") return 1005;
    context.key(UiEventKind.KeyDown, UiKey.Menu);
    if (tabMenus != 3 || menuTab != "first") return 1018;
    var lockedTabContextGeometry = tabStrip(tabsRoot).children[2].children[0].resolved;
    if (lockedTabContextGeometry == null) return 1006;
    context.pointerDown(lockedTabContextGeometry.x + 2.0, lockedTabContextGeometry.y + 2.0, 1);
    context.pointerUp(lockedTabContextGeometry.x + 2.0, lockedTabContextGeometry.y + 2.0, 1);
    if (tabMenus != 3 || tabs.selectedKey != "first") return 1007;

    var closes = 0, closeSelections = 0, closeDrags = 0;
    var closable = new TabItem("closable", "Close me", new Text("close page"), onClose: () -> closes++);
    var closeTabs = new Tabs([new TabItem("keep", "Keep", new Text("keep page")), closable],
      "keep",
      _ -> closeSelections++,
      null,
      (_, _) -> closeDrags++);
    context.pointerMove(0, 180);
    var closeRoot = context.submit(new Keyed("close-tabs", closeTabs), tabsFrame);
    var closeRow = tabStrip(closeRoot).children[1].children[0];
    var closeNode = closeRow.children[1].children[0];
    var closeWidth = closeRow.globalBounds().width;
    var closeSemantics = closeNode.semantics;
    if (closeNode.style.visible || closeSemantics == null || closeSemantics.label != "Close Close me")
      throw new Exception("Close buttons must start hidden and expose an accessible name");
    var closeBounds = closeRow.globalBounds();
    context.pointerMove(closeBounds.x + 2, closeBounds.y + 2);
    closeRoot = context.submit(new Keyed("close-tabs", closeTabs), tabsFrame);
    closeRow = tabStrip(closeRoot).children[1].children[0];
    closeNode = closeRow.children[1].children[0];
    if (!closeNode.style.visible || closeRow.globalBounds().width
      != closeWidth) throw new Exception("Hover must reveal the close target without changing tab width");
    closeBounds = closeNode.globalBounds();
    context.pointerMove(closeBounds.x + 12, closeBounds.y + 12);
    context.pointerDown(closeBounds.x + 12, closeBounds.y + 12, 0);
    context.pointerUp(closeBounds.x + 12, closeBounds.y + 12, 0);
    if (closes != 1 || closeSelections != 0 || closeDrags != 0
      || closeTabs.selectedKey != "keep")
      throw new Exception('Closing an inactive tab must not select it or start a drag: closes=$closes selections=$closeSelections drags=$closeDrags selected=${closeTabs.selectedKey}');
    var tabBody = closeRow.children[0].globalBounds();
    context.pointerDown(tabBody.x + 2, tabBody.y + 2, 2);
    closeRoot = context.submit(new Keyed("close-tabs", closeTabs), tabsFrame);
    context.pointerUp(tabBody.x + 2, tabBody.y + 2, 2);
    if (closes != 2 || closeSelections != 0 || closeDrags != 0 || closeTabs.selectedKey
      != "keep") throw new Exception("Middle-click must close an inactive tab without selecting or dragging it");
    closeRow = tabStrip(closeRoot).children[1].children[0];
    closeNode = closeRow.children[1].children[0];
    context.focusWidget(tabStrip(closeRoot).children[0].children[0].id);
    context.pointerMove(0, 180);
    closeRoot = context.submit(new Keyed("close-tabs", closeTabs), tabsFrame);
    closeRow = tabStrip(closeRoot).children[1].children[0];
    closeNode = closeRow.children[1].children[0];
    if (closeNode.style.visible) throw new Exception("Leaving a tab must hide its close target");
    context.focusWidget(closeRow.children[0].id);
    // Focus updates state and the frame builds the close action visible; the node shown is the new tree's.
    closeRoot = context.submit(new Keyed("close-tabs", closeTabs), tabsFrame);
    closeNode = tabStrip(closeRoot).children[1].children[0].children[1].children[0];
    if (!closeNode.style.visible) throw new Exception("Keyboard focus must reveal the close action");

    for (value in ["🙂🙂🙂🙂🙂🙂🙂🙂-a-very-long-filename.txt", "日本語の長いファイル名-a-very-long-filename.hx"]) {
      var ellipsisStyle = new LayoutStyle();
      ellipsisStyle.width = LayoutAxis.fixed(31);
      var ellipsis = haxeon.ui.widgets.text.MiddleEllipsisText(value);
      context.submit(new Keyed("unicode-ellipsis-row",
        new Row([new Keyed("label", ellipsis)], ellipsisStyle)),
        tabsFrame);
      var ellipsisRow = context.submit(new Keyed("unicode-ellipsis-row",
        new Row([new Keyed("label", ellipsis)], ellipsisStyle)),
        tabsFrame);
      if (ellipsisRow.children[0].resolved?.shownText == null)
        throw new Exception("Unicode ellipsis fixture did not exercise truncation");
    }
    return 0;
  }

  private static function checkFrameworkThemesAndStylesheets(context:UiContext, theme:Theme):Int {
    if (theme.tokens.radiusMedium != 6.0 || theme.tokens.spacingMedium != Length.rem(0.5)) return 225;
    // The theme's rules refer to its tokens, so a token change restyles without remaking the rules.
    var tokenContext = new BuildContext(new StateStore(), null, null, null, theme);
    var hoveredButton = new StyleTarget(Button.Kind, null, null, StyleState.Hovered);
    var revisionBefore = tokenContext.styleRevision;
    if (tokenContext.resolveStyle(hoveredButton, null).getColor(StyleProperty.Background)
      != theme.tokens.accentHover) return 225;
    var customHover = Color.rgba(0.51, 0.52, 0.53, 1.0);
    theme.tokens.accentHover = customHover;
    if (tokenContext.styleRevision == revisionBefore
      || tokenContext.resolveStyle(hoveredButton, null).getColor(StyleProperty.Background) != customHover)
      return 225;
    // A token no rule refers to leaves the styles as they are.
    var revisionAfter = tokenContext.styleRevision;
    theme.tokens.danger = Color.rgba(0.9, 0.1, 0.1, 1.0);
    if (tokenContext.styleRevision != revisionAfter) return 225;
    theme.tokens.textPrimary = Color.rgba(0.10, 0.14, 0.21, 1.0);
    theme.tokens.textOnAccent = Color.rgba(1.0, 1.0, 1.0, 1.0);
    var styleTheme = new StyleSheet("StyleTheme");
    styleTheme.rule(StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.1, 0.1, 0.1, 1.0))]);
    styleTheme.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered),
      [StyleValue.background(Color.rgba(0.2, 0.2, 0.2, 1.0))]);
    var styleApplication = new StyleSheet("StyleApplication");
    styleApplication.rule(StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.3, 0.3, 0.3, 1.0))]);
    styleApplication.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered),
      [StyleValue.background(Color.rgba(0.4, 0.4, 0.4, 1.0))]);
    var localStyle = new LayoutStyle();
    localStyle.width = LayoutAxis.fixed(88.0);
    var computed = new StyleResolver().resolve(new StyleTarget(Button.Kind, "style-id",
      [TestStyles.PrimaryClass], StyleState.Hovered),
      null,
      styleTheme,
      styleApplication,
      localStyle);
    var computedSource:Null<StyleSource> = computed.source(StyleProperty.Background);
    var computedSourceStylesheet = computedSource == null ? "" : computedSource.stylesheet;
    var computedSourceSelector = computedSource == null ? "" : computedSource.selector;
    if (computed.getColor(StyleProperty.Background).red != 0.4 || computed.getAxis(StyleProperty.Width).sizing
      != LayoutSizing.Fixed || computed.getAxis(StyleProperty.Width).value != 88.0 || computedSource == null
      || computedSourceStylesheet != "StyleApplication" || computedSourceSelector != "button:hovered") return 214;
    var cacheSheet = new StyleSheet("CacheStyles");
    cacheSheet.rule(StyleSelector.widget(Button.Kind),
      [
        StyleValue.background(Color.rgba(0.3, 0.3, 0.3, 1.0)),
        StyleValue.width(LayoutAxis.grow(100.0, 500.0, 3.0))
      ]);
    var cacheResolver = new StyleResolver();
    var cacheTarget = new StyleTarget(Button.Kind, "cache-key");
    var cachedFirst = cacheResolver.resolve(cacheTarget, null, null, cacheSheet);
    var cachedSecond = cacheResolver.resolve(cacheTarget, null, null, cacheSheet);
    if (cacheResolver.cacheMisses != 1 || cacheResolver.cacheHits != 1
      || cacheResolver.cachedStyleCount != 1
      || cachedSecond.getColor(StyleProperty.Background).red != 0.3) return 230;
    if (cachedSecond != cachedFirst) throw new Exception("A cache hit must hand out the style the miss resolved");
    var cachedAxisLayout = cachedSecond.toNodeStyle();
    if (cachedAxisLayout.width.sizing != LayoutSizing.Grow || cachedAxisLayout.width.min != 100.0
      || cachedAxisLayout.width.max != 500.0 || cachedAxisLayout.width.growWeight != 3.0) return 236;
    var cachedEdit = cachedFirst.edit();
    cachedEdit.setColor(StyleProperty.Background, Color.rgba(1.0, 0.0, 0.0, 1.0), null);
    if (cachedEdit.build().getColor(StyleProperty.Background).red != 1.0
      || cachedFirst.getColor(StyleProperty.Background).red != 0.3)
      throw new Exception("An edit of a resolved style must leave the style as it is");
    var cachedThird = cacheResolver.resolve(cacheTarget, null, null, cacheSheet);
    if (cacheResolver.cacheHits != 2 || cachedThird.getColor(StyleProperty.Background).red != 0.3
      || cachedThird.getAxis(StyleProperty.Width).value >= 0.0) return 231;
    // The cache holds the styles of the sheets it resolves against now: another sheet starts it over, and coming back
    // resolves again rather than finding what the first sheet left.
    var sheetResolver = new StyleResolver();
    var otherSheet = new StyleSheet("OtherStyles");
    otherSheet.rule(StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.6, 0.6, 0.6, 1.0))]);
    sheetResolver.resolve(cacheTarget, null, null, cacheSheet);
    var switched = sheetResolver.resolve(cacheTarget, null, null, otherSheet);
    if (sheetResolver.cachedStyleCount != 1 || sheetResolver.cacheMisses != 2
      || switched.getColor(StyleProperty.Background).red != 0.6)
      throw new Exception("Another sheet must start the style cache over");
    var back = sheetResolver.resolve(cacheTarget, null, null, cacheSheet);
    if (sheetResolver.cachedStyleCount != 1 || sheetResolver.cacheMisses != 3
      || back.getColor(StyleProperty.Background).red != 0.3)
      throw new Exception("Coming back to a sheet must resolve again, holding only its styles");
    var colorResolver = new StyleResolver();
    var colorTarget = new StyleTarget(Text.Kind);
    var red = Color.rgba(1, 0, 0), blue = Color.rgba(0, 0, 1);
    var colored = colorResolver.resolve(colorTarget, null, null, null, null, null, red);
    var sameColor = colorResolver.resolve(colorTarget, null, null, null, null, null, Color.rgba(1, 0, 0));
    var coloredSource = colored.source(StyleProperty.TextColor);
    if (coloredSource == null) throw new Exception("Missing local text provenance");
    if (colored != sameColor || colorResolver.cacheHits != 1 || coloredSource.selector != "text"
      || coloredSource.layer != "local")
      throw new Exception("Local text color must retain cache sharing and provenance");
    var blueStyle = colorResolver.resolve(colorTarget, null, null, null, null, null, blue);
    var noColor = colorResolver.resolve(colorTarget);
    var noColorSource = noColor.source(StyleProperty.TextColor);
    if (noColorSource == null) throw new Exception("Missing framework text provenance");
    if (blueStyle.getColor(StyleProperty.TextColor).blue != 1 || noColorSource.layer
      != "framework") throw new Exception("Text color variants and absent overrides must resolve independently");
    var coloredEdit = colored.edit();
    coloredEdit.setColor(StyleProperty.TextColor, blue, null);
    coloredEdit.build();
    var redAgain = colorResolver.resolve(colorTarget, null, null, null, null, null, red);
    if (redAgain.getColor(StyleProperty.TextColor).red
      != 1) throw new Exception("Mutating a returned colored style must preserve the cache");
    var localAxis = new LayoutStyle();
    localAxis.width = LayoutAxis.fit(100.0, 500.0);
    var localAxisResolver = new StyleResolver();
    var localAxisTarget = new StyleTarget(TestStyles.BoxType, "local-axis");
    var localAxisFirst = localAxisResolver.resolve(localAxisTarget, null, null, null, localAxis);
    var localAxisFirstValue = localAxisFirst.getAxis(StyleProperty.Width);
    if (localAxisResolver.cacheMisses != 1 || !localAxisFirst.has(StyleProperty.Width) || localAxisFirstValue.min
      != 100.0
      || localAxisFirstValue.max != 500.0) throw new Exception("Local axis style resolution (check 237)");
    localAxis.width = LayoutAxis.grow(100.0, 500.0, 3.0);
    var localAxisSecond = localAxisResolver.resolve(localAxisTarget, null, null, null, localAxis);
    var localAxisSecondValue = localAxisSecond.getAxis(StyleProperty.Width);
    if (localAxisResolver.cacheMisses != 2 || localAxisResolver.cacheHits != 0
      || localAxisSecondValue.sizing != LayoutSizing.Grow || localAxisSecondValue.growWeight != 3.0) return 238;
    localAxis.width = LayoutAxis.grow(100.0, 500.0, 4.0);
    var localAxisThird = localAxisResolver.resolve(localAxisTarget, null, null, null, localAxis);
    if (localAxisResolver.cacheMisses != 3
      || localAxisThird.getAxis(StyleProperty.Width).growWeight != 4.0) return 239;
    var axisBeforeBuilder = new StyleBuilder();
    axisBeforeBuilder.setAxis(StyleProperty.Width, LayoutAxis.grow(100.0, 500.0, 3.0), null);
    var axisBefore = axisBeforeBuilder.build();
    var axisAfterBuilder = new StyleBuilder();
    axisAfterBuilder.setAxis(StyleProperty.Width, LayoutAxis.grow(100.0, 500.0, 4.0), null);
    var axisAfter = axisAfterBuilder.build();
    if (!StyleDiff.compare(axisBefore, axisAfter).changed) return 240;
    cacheSheet.rule(StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.6, 0.6, 0.6, 1.0))]);
    var revised = cacheResolver.resolve(cacheTarget, null, null, cacheSheet);
    if (cacheResolver.cacheMisses != 2 || revised.getColor(StyleProperty.Background).red != 0.6) return 232;
    cacheTarget = new StyleTarget(Button.Kind, "cache-key", null, StyleState.Hovered);
    var stateChanged = cacheResolver.resolve(cacheTarget, null, null, cacheSheet);
    if (cacheResolver.cacheMisses != 3 || stateChanged.getColor(StyleProperty.Background).red != 0.6) return 233;
    var cacheEnvironment = new StyleEnvironment(500.0, 800.0);
    var environmentSheet = new StyleSheet("CacheEnvironment");
    environmentSheet.rule(StyleSelector.widget(Button.Kind), [StyleValue.paddingSymmetric(12.0, 8.0)]);
    environmentSheet.when(Environment.width.lessThan(600.0),
      StyleSelector.widget(Button.Kind),
      [StyleValue.paddingSymmetric(6.0, 4.0)]);
    var environmentResolver = new StyleResolver();
    environmentResolver.resolve(cacheTarget, null, null, environmentSheet, null, cacheEnvironment);
    environmentResolver.resolve(cacheTarget, null, null, environmentSheet, null, cacheEnvironment);
    cacheEnvironment.setViewport(800.0, 500.0);
    var environmentChanged = environmentResolver.resolve(cacheTarget,
      null,
      null,
      environmentSheet,
      null,
      cacheEnvironment);
    if (environmentResolver.cacheHits != 1 || environmentResolver.cacheMisses != 2
      || environmentChanged.getInsets(StyleProperty.Padding).left != 12.0) return 234;
    var replacementEnvironment = new StyleEnvironment(800.0, 500.0);
    var replacementEnvironmentStyle = environmentResolver.resolve(cacheTarget,
      null,
      null,
      environmentSheet,
      null,
      replacementEnvironment);
    if (environmentResolver.cacheMisses != 3
      || replacementEnvironmentStyle.getInsets(StyleProperty.Padding).left != 12.0) return 235;
    var inheritedBuilder = new StyleBuilder();
    inheritedBuilder.setColor(StyleProperty.TextColor, Color.rgba(0.7, 0.7, 0.7, 1.0), null);
    var inherited = inheritedBuilder.build();
    var inheritedChild = new StyleResolver().resolve(new StyleTarget(TestStyles.LabelType), inherited);
    if (inheritedChild.getColor(StyleProperty.TextColor).red != 0.7) return 215;
    var inheritedResolver = new StyleResolver();
    var inheritedTarget = new StyleTarget(TestStyles.LabelType, "inherited-cache-key");
    inheritedResolver.resolve(inheritedTarget, inherited);
    var inheritedEdit = inherited.edit();
    inheritedEdit.setColor(StyleProperty.TextColor, Color.rgba(0.2, 0.2, 0.2, 1.0), null);
    var changedInherited = inheritedResolver.resolve(inheritedTarget, inheritedEdit.build());
    var unchangedInherited = inheritedResolver.resolve(inheritedTarget, inherited);
    if (changedInherited.getColor(StyleProperty.TextColor).red != 0.2
      || unchangedInherited.getColor(StyleProperty.TextColor).red != 0.7
      || inheritedResolver.cacheMisses != 2 || inheritedResolver.cacheHits != 1) return 268;
    var transitionSheet = new StyleSheet("TransitionSheet");
    transitionSheet.rule(StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.0, 0.0, 0.0, 1.0))]);
    transitionSheet.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered),
      [StyleValue.background(Color.rgba(1.0, 1.0, 1.0, 1.0))]);
    transitionSheet.transition(StyleProperty.Background, 0.1, Easing.Linear);
    var transitionScheduler = new AnimationScheduler();
    var transitionResolver = new StyleResolver(transitionScheduler);
    var transitionTarget = new StyleTarget(Button.Kind, "transition-id", null,
      haxeon.ui.style.StyleState.empty());
    var normalComputed = transitionResolver.resolve(transitionTarget, null, transitionSheet);
    transitionTarget = new StyleTarget(Button.Kind, "transition-id", null,
      StyleState.Hovered);
    var animatedComputed = transitionResolver.resolve(transitionTarget, null, transitionSheet);
    if (animatedComputed.getColor(StyleProperty.Background).red != 0.0
      || transitionScheduler.activeCount != 1) return 216;
    transitionScheduler.advance(0.05);
    animatedComputed = transitionResolver.resolve(transitionTarget, null, transitionSheet);
    if (animatedComputed.getColor(StyleProperty.Background).red <= 0.0
      || animatedComputed.getColor(StyleProperty.Background).red >= 1.0) return 217;
    transitionScheduler.advance(0.05);
    animatedComputed = transitionResolver.resolve(transitionTarget, null, transitionSheet);
    if (animatedComputed.getColor(StyleProperty.Background).red != 1.0
      || transitionScheduler.activeCount != 0 || normalComputed.getColor(StyleProperty.Background).red != 0.0
      || transitionResolver.cacheHits != 0 || transitionResolver.cacheMisses != 4) return 218;
    animatedComputed = transitionResolver.resolve(transitionTarget, null, transitionSheet);
    if (animatedComputed.getColor(StyleProperty.Background).red != 1.0
      || transitionResolver.cacheHits != 1) return 271;
    if (!styleTransitionFrames()) return 219;
    var effectChain = EffectChain.of([new BlurEffect(12.0), ColorFactorEffect.saturate(1.15)]);
    var effectOverflow = effectChain.inkOverflow();
    if (effectChain.effects.length != 2
      || effectOverflow.left != 36.0 || effectOverflow.top != 36.0 || effectOverflow.right != 36.0
      || effectOverflow.bottom != 36.0 || !effectChain.isEqual(effectChain.copy())) return 240;
    var normalizedEffects = EffectChain.of([
      ColorFactorEffect.brightness(1.2),
      ColorFactorEffect.contrast(0.8),
      new BlurEffect(3.0),
      ColorFactorEffect.saturate(1.1)
    ]).normalized();
    if (normalizedEffects.effects.length != 3 || normalizedEffects.effects[0].kind != EffectKind.ColorMatrix
      || normalizedEffects.effects[1].kind != EffectKind.Blur
      || normalizedEffects.effects[2].kind != EffectKind.ColorMatrix) return 242;
    var blurThenMatrix = EffectChain.of([new BlurEffect(2.0),
      ColorFactorEffect.brightness(1.2)]).normalized();
    var multipleBlurs = EffectChain.of([new BlurEffect(2.0), new BlurEffect(4.0)]).normalized();
    if (blurThenMatrix.effects.length != 2 || blurThenMatrix.effects[0].kind != EffectKind.Blur
      || blurThenMatrix.effects[1].kind != EffectKind.ColorMatrix
      || multipleBlurs.effects.length != 2) return 246;
    var customDefinition = new CustomEffectDefinition(7,
      "wave",
      [
        EffectParameterType.Float,
        EffectParameterType.Color
      ],
      new InkOverflow(2.0, 3.0, 4.0, 5.0));
    var custom = new CustomEffect(customDefinition,
      [
        EffectParameter.scalar(0.25),
        EffectParameter.color(Color.rgba(0.1, 0.2, 0.3, 0.4))
      ]);
    var customCopy:CustomEffect = cast custom.copy();
    var customMid:CustomEffect = cast custom.interpolate(new CustomEffect(customDefinition,
      [
        EffectParameter.scalar(0.75),
        EffectParameter.color(Color.rgba(0.5, 0.6, 0.7, 0.8))
      ]),
      0.5);
    if (custom.components.length != 5 || custom.components[0] != 0.25 || custom.components[4] != 0.4
      || !custom.isEqual(customCopy) || custom.inkOverflow().right != 4.0
      || (customMid.components[0] - 0.5).abs()
      > 0.00001 || (customMid.components[1] - 0.3).abs() > 0.00001) return 250;
    var customRuntime = new CustomEffect(new CustomEffectDefinition(8, "multiply", [EffectParameterType.Float],
      new InkOverflow(1.0, 1.0, 1.0, 1.0)),
      [EffectParameter.scalar(0.75)]);
    var mixedCustom = EffectChain.of([ColorFactorEffect.brightness(1.2),
      customRuntime, new BlurEffect(3.0)]).normalized();
    if (mixedCustom.effects.length != 3 || mixedCustom.effects[0].kind != EffectKind.ColorMatrix
      || mixedCustom.effects[1].kind != EffectKind.Custom
      || mixedCustom.effects[2].kind != EffectKind.Blur) return 246;
    var interpolatedEffects = EffectChain.interpolate(EffectChain.of([
      new BlurEffect(4.0),
      ColorFactorEffect.brightness(1.0)
    ]),
      EffectChain.of([
        new BlurEffect(12.0),
        ColorFactorEffect.brightness(2.0)
      ]),
      0.5);
    var interpolatedBlur:BlurEffect = cast interpolatedEffects.effects[0];
    var interpolatedBrightness:ColorFactorEffect = cast interpolatedEffects.effects[1];
    if (interpolatedBlur == null || interpolatedBlur.sigma != 8.0
      || interpolatedBrightness == null || interpolatedBrightness.factor != 1.5) return 241;
    var effectTransitionSheet = new StyleSheet("EffectTransitionSheet");
    effectTransitionSheet.rule(StyleSelector.widget(TestStyles.PanelType),
      [StyleValue.effects(EffectChain.of([new BlurEffect(4.0)]))]);
    effectTransitionSheet.rule(StyleSelector.widget(TestStyles.PanelType).state(StyleState.Hovered),
      [StyleValue.effects(EffectChain.of([new BlurEffect(12.0)]))]);
    effectTransitionSheet.transition(StyleProperty.Effects, 0.1, Easing.Linear);
    var effectTransitionScheduler = new AnimationScheduler();
    var effectTransitionResolver = new StyleResolver(effectTransitionScheduler);
    var effectTransitionTarget = new StyleTarget(TestStyles.PanelType, "effect-transition-id", null,
      haxeon.ui.style.StyleState.empty());
    effectTransitionResolver.resolve(effectTransitionTarget, null, effectTransitionSheet);
    effectTransitionTarget = new StyleTarget(TestStyles.PanelType, "effect-transition-id",
      null, StyleState.Hovered);
    effectTransitionResolver.resolve(effectTransitionTarget, null, effectTransitionSheet);
    if (effectTransitionScheduler.activeCount != 1) return 245;
    effectTransitionScheduler.advance(0.05);
    var effectTransitionComputed = effectTransitionResolver.resolve(effectTransitionTarget,
      null, effectTransitionSheet);
    var effectTransitionChain = effectTransitionComputed.getEffects(StyleProperty.Effects);
    var effectTransitionBlur:Null<BlurEffect> = effectTransitionChain == null
      ? null : cast effectTransitionChain.effects[0];
    if (effectTransitionBlur == null || effectTransitionBlur.sigma != 8.0) return 246;
    var dropShadow = new DropShadowEffect(0.0, 6.0, 12.0, Color.rgba(0.0, 0.0, 0.0, 0.35));
    var matrixDropMatrix = EffectChain.of([
      ColorFactorEffect.brightness(1.2),
      dropShadow,
      ColorFactorEffect.contrast(0.8)
    ]).normalized();
    if (matrixDropMatrix.effects.length != 3 || matrixDropMatrix.effects[0].kind != EffectKind.ColorMatrix
      || matrixDropMatrix.effects[1].kind != EffectKind.DropShadow
      || matrixDropMatrix.effects[2].kind != EffectKind.ColorMatrix) return 246;
    var dropOverflow = dropShadow.inkOverflow();
    if (dropOverflow.left != 36.0
      || dropOverflow.top != 30.0 || dropOverflow.right != 36.0 || dropOverflow.bottom != 42.0) return 242;
    var effectSheet = new StyleSheet("EffectSheet");
    effectSheet.rule(StyleSelector.widget(TestStyles.PanelType),
      [
        StyleValue.effects(effectChain),
        StyleValue.backdropEffects(EffectChain.of([
          new BlurEffect(8.0),
          ColorFactorEffect.contrast(1.1),
          new HueRotateEffect(12.0),
          ColorMatrixEffect.identity(),
          dropShadow
        ]))
      ]);
    var effectTarget = new StyleTarget(TestStyles.PanelType, "effect-key");
    var effectComputed = new StyleResolver().resolve(effectTarget, null, null, effectSheet);
    var effectsSource = effectComputed.source(StyleProperty.Effects);
    var backdropSource = effectComputed.source(StyleProperty.BackdropEffects);
    var computedEffects = effectComputed.getEffects(StyleProperty.Effects);
    if (computedEffects == null || !computedEffects.isEqual(effectChain)
      || effectsSource == null || effectsSource.stylesheet != "EffectSheet"
      || backdropSource == null || !effectComputed.has(StyleProperty.BackdropEffects)) return 243;
    var emptyEffectsBuilder = new StyleBuilder();
    emptyEffectsBuilder.setEffects(StyleProperty.Effects, EffectChain.empty(), null);
    var emptyEffects = emptyEffectsBuilder.build();
    var changedEffectsBuilder = new StyleBuilder();
    changedEffectsBuilder.setEffects(StyleProperty.Effects, effectChain, null);
    var changedEffects = changedEffectsBuilder.build();
    var effectsDiff = StyleDiff.compare(emptyEffects, changedEffects);
    var effectDescription = "";
    for (entry in effectComputed.entries()) if (entry.name == "effects") effectDescription = entry.describe();
    if (!effectsDiff.changed || effectsDiff.impact != StyleImpact.Composite || effectComputed.entries().length
      < StyleProperty.all().length || effectDescription.indexOf("[blur(12") != 0) return 244;
    var decorationContractResult = decorationStyleContract();
    if (decorationContractResult != 0) return decorationContractResult;
    var colorAdjustments = EffectChain.of([ColorFactorEffect.brightness(2.0), ColorFactorEffect.contrast(0.5)]);
    var colorMatrix = colorAdjustments.colorMatrix();
    if (colorMatrix.length != ColorMatrixEffect.ComponentCount
      || colorMatrix[0] != 1.0 || colorMatrix[6] != 1.0 || colorMatrix[12] != 1.0 || colorMatrix[18] != 1.0
      || colorMatrix[4] != 0.25 || colorMatrix[9] != 0.25 || colorMatrix[14] != 0.25) return 247;
    var effectCanvas = new Canvas();
    var effectList = DisplayList.create();
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0), colorAdjustments);
    effectCanvas.update(effectList);
    if (effectList.info().commandCount != 4) return 248;
    effectList.dispose();
    effectCanvas.reset();
    var boundedEmptyList = DisplayList.create();
    effectCanvas.withLayer(1.0, _ -> {}, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0));
    effectCanvas.update(boundedEmptyList);
    var boundedEmptyInfo = boundedEmptyList.info();
    if (boundedEmptyInfo.commandCount != 2 || boundedEmptyInfo.commandBytes >= 3220) return 256;
    boundedEmptyList.dispose();
    effectCanvas.reset();
    var customList = DisplayList.create();
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0), EffectChain.of([customRuntime]));
    effectCanvas.update(customList);
    if (customList.info().commandCount != 4) return 251;
    customList.dispose();
    effectCanvas.reset();
    var blurList = DisplayList.create();
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0), EffectChain.of([new BlurEffect(4.0)]));
    effectCanvas.update(blurList);
    if (blurList.info().commandCount != 4) return 249;
    blurList.dispose();
    effectCanvas.reset();
    var dropShadowList = DisplayList.create();
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0), EffectChain.of([dropShadow]));
    effectCanvas.update(dropShadowList);
    if (dropShadowList.info().commandCount != 4) return 250;
    dropShadowList.dispose();
    effectCanvas.reset();
    var roundedMask = Mask.roundedRect(10.0);
    if (!roundedMask.isEqual(roundedMask.copy())) return 251;
    var maskSheet = new StyleSheet("MaskSheet");
    maskSheet.rule(StyleSelector.widget(TestStyles.PanelType), [StyleValue.mask(roundedMask)]);
    var noMaskParent:Null<ComputedStyle> = null;
    var noMaskTheme:Null<StyleSheet> = null;
    var maskComputed = new StyleResolver().resolve(new StyleTarget(TestStyles.PanelType, "mask-key"),
      noMaskParent,
      noMaskTheme,
      maskSheet);
    var maskSource = maskComputed.source(StyleProperty.Mask);
    var computedMask = maskComputed.getMask();
    if (computedMask == null || !computedMask.isEqual(roundedMask)
      || maskSource == null || maskSource.stylesheet != "MaskSheet") return 252;
    var emptyMaskBuilder = new StyleBuilder();
    var noMask:Null<Mask> = null;
    var noMaskSource:Null<StyleSource> = null;
    emptyMaskBuilder.setMask(noMask, noMaskSource);
    var emptyMask = emptyMaskBuilder.build();
    var changedMaskBuilder = new StyleBuilder();
    var typedMask:Mask = roundedMask;
    changedMaskBuilder.setMask(typedMask, noMaskSource);
    var changedMask = changedMaskBuilder.build();
    var maskDiff = StyleDiff.compare(emptyMask, changedMask);
    if (!maskDiff.changed || maskDiff.impact != StyleImpact.Composite) return 253;
    var maskList = DisplayList.create();
    var noMaskEffects:Null<EffectChain> = null;
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver, new Rect(4.0, 6.0, 24.0, 18.0), noMaskEffects, roundedMask);
    effectCanvas.update(maskList);
    if (maskList.info().commandCount != 4) return 254;
    maskList.dispose();
    effectCanvas.reset();
    var backdropList = DisplayList.create();
    effectCanvas.withLayer(1.0, canvas -> {
      canvas.fillRect(new Rect(4.0, 6.0, 24.0, 18.0), Color.rgba(0.2, 0.4, 0.8, 1.0));
    }, CompositeMode.SourceOver,
      new Rect(4.0, 6.0, 24.0, 18.0), null, null, EffectChain.of([ColorFactorEffect.brightness(1.1)]));
    effectCanvas.update(backdropList);
    if (backdropList.info().commandCount != 4) return 255;
    backdropList.dispose();
    effectCanvas.reset();
    var eightOperations = EffectChain.of([
      new BlurEffect(1.0),
      new BlurEffect(2.0),
      new BlurEffect(3.0),
      new BlurEffect(4.0),
      new BlurEffect(5.0),
      new BlurEffect(6.0),
      new BlurEffect(7.0),
      new BlurEffect(8.0)
    ]);
    var eightOperationCanvas = new Canvas();
    var eightOperationList = DisplayList.create();
    eightOperationCanvas.beginLayer(1.0, CompositeMode.SourceOver, null, eightOperations);
    eightOperationCanvas.endLayer();
    eightOperationCanvas.update(eightOperationList);
    eightOperationList.dispose();
    var rejectedNineOperations = false;
    try {
      new Canvas().beginLayer(1.0,
        CompositeMode.SourceOver,
        null,
        EffectChain.of([
          new BlurEffect(1.0),
          new BlurEffect(2.0),
          new BlurEffect(3.0),
          new BlurEffect(4.0),
          new BlurEffect(5.0),
          new BlurEffect(6.0),
          new BlurEffect(7.0),
          new BlurEffect(8.0),
          new BlurEffect(9.0)
        ]));
    } catch (_:Exception) {
      rejectedNineOperations = true;
    }
    if (!rejectedNineOperations) return 257;
    var responsiveSheet = new StyleSheet("ResponsiveSheet");
    responsiveSheet.rule(StyleSelector.widget(Button.Kind), [StyleValue.paddingSymmetric(12.0, 8.0)]);
    responsiveSheet.when(Environment.width.lessThan(600.0),
      StyleSelector.widget(Button.Kind),
      [StyleValue.paddingSymmetric(6.0, 4.0)]);
    responsiveSheet.when(Environment.colorScheme(EnvironmentColorScheme.Dark),
      StyleSelector.widget(Button.Kind),
      [StyleValue.background(Color.rgba(0.05, 0.05, 0.05, 1.0))]);
    var responsiveEnvironment = new StyleEnvironment(500.0, 800.0);
    var responsive = new StyleResolver().resolve(transitionTarget,
      null,
      null,
      responsiveSheet,
      null,
      responsiveEnvironment);
    if (responsive.getInsets(StyleProperty.Padding).left != 6.0) return 219;
    responsiveEnvironment.setViewport(800.0, 500.0);
    responsiveEnvironment.colorScheme = EnvironmentColorScheme.Dark;
    responsive = new StyleResolver().resolve(transitionTarget,
      null, null, responsiveSheet, null, responsiveEnvironment);
    if (responsive.getInsets(StyleProperty.Padding).left != 12.0
      || responsive.getColor(StyleProperty.Background).red != 0.05) return 220;
    var inheritanceSheet = new StyleSheet("InheritanceSheet");
    inheritanceSheet.rule(StyleSelector.id("inherit-parent"),
      [
        StyleValue.textColor(Color.rgba(0.75, 0.25, 0.15, 1.0)),
        StyleValue.fontSize(22.0)
      ]);
    context.setStyleSheet(inheritanceSheet);
    var inheritanceRoot = context.submit(new Keyed("inherit-parent",
      new Column([new Keyed("inherited-label", new Text("Inherited"))], styleId: "inherit-parent")),
      new LayoutFrame(256.0, 192.0));
    var inheritedTextNode = inheritanceRoot.children[0];
    var inheritedStyle = inheritedTextNode.computedStyle;
    var inheritedTextSource:Null<StyleSource> = inheritedStyle == null
      ? null : inheritedStyle.source(StyleProperty.TextColor);
    if (inheritedStyle == null || inheritedStyle.getColor(StyleProperty.TextColor).red != 0.75
      || inheritedStyle.getNumber(StyleProperty.FontSize) != 22.0
      || inheritedTextSource == null || inheritedTextSource.stylesheet != "InheritanceSheet") return 224;
    return 0;
  }

  private static function checkFrameworkRolesSplitsAndCache(context:UiContext, theme:Theme):Int {
    context.setStyleSheet(new StyleSheet("Application"));
    var lightNeutral = Color.rgba(0.87, 0.90, 0.95, 1.0);
    var accentButton = Color.rgba(0.18, 0.39, 0.70, 1.0);
    if (Theme.contrastRatio(theme.buttonLabelColor(true, lightNeutral), lightNeutral) < 4.5
      || theme.buttonLabelColor(true,
      lightNeutral,
      theme.tokens.textPrimary) != theme.tokens.textPrimary || theme.buttonLabelColor(true,
      accentButton) != theme.tokens.textOnAccent || theme.buttonLabelColor(false,
      accentButton) != theme.tokens.textDisabled)
      throw new Exception("Button labels must retain readable preferences, choose contrasting defaults and honor disabled colors");
    theme.tokens.accentHover = Color.rgba(0.8, 0.1, 0.1, 1.0);
    theme.tokens.accentPressed = Color.rgba(0.7, 0.05, 0.05, 1.0);
    theme.tokens.focusRing = Color.rgba(0.4, 0.2, 0.8, 1.0);
    theme.tokens.surfaceSunken = Color.rgba(0.2, 0.2, 0.2, 1.0);
    // Role sizes are tokens; the rest of running text's look is a rule on the root, which everything inherits.
    theme.tokens.bodyFontSize = Length.px(17.0);
    theme.tokens.headingFontSize = Length.px(26.0);
    theme.tokens.labelFontSize = Length.px(13.0);
    theme.tokens.captionFontSize = Length.px(11.0);
    var rootText = new StyleSheet("RootText");
    rootText.rule(StyleSelector.widget(ThemeRules.RootType), [
      StyleValue.letterSpacing(-0.25),
      StyleValue.textWrap(TextWrap.Word),
      StyleValue.lineHeight(21.0),
      StyleValue.textDirection(TextDirection.Ltr)
    ]);
    context.setStyleSheet(rootText);
    context.setTheme(theme);
    if (!(context.dirtyFlags).contains(UiDirtyFlag.NeedsStyle)
      || !(context.dirtyFlags).contains(UiDirtyFlag.NeedsPaint)) return 222;
    var themedTextRoot = context.submit(new Text("Theme typography"), new LayoutFrame(256.0, 192.0));
    if (themedTextRoot.textStyle.fontSize != 17.0 || themedTextRoot.textStyle.letterSpacing != -0.25
      || themedTextRoot.paragraphStyle.wrap != TextWrap.Word
      || themedTextRoot.paragraphStyle.lineHeight != 21.0 || themedTextRoot.paragraphStyle.direction
      != TextDirection.Ltr || themedTextRoot.textColor != theme.tokens.textPrimary) return 214;
    var roleRoot = context.submit(new Keyed("text-roles", new Column([
      new Keyed("body", new Text("Body")),
      new Keyed("heading", new Text("Heading", null, null, null, TextRole.Heading)),
      new Keyed("label", new Text("Label", null, null, null, TextRole.Label)),
      new Keyed("caption", new Text("Caption", null, null, null, TextRole.Caption)),
      new Keyed("button", new Text("Button", null, null, null, TextRole.Button))
    ])),
      new LayoutFrame(320.0, 320.0));
    if (roleRoot.children[0].textStyle.fontSize != 17.0) return 218;
    if (roleRoot.children[1].textStyle.fontSize != 26.0) return 219;
    // A label takes its size from its role and inherits its color.
    if (roleRoot.children[2].textStyle.fontSize != 13.0
      || roleRoot.children[2].textColor != theme.tokens.textPrimary) return 220;
    if (roleRoot.children[2].paragraphStyle.wrap != TextWrap.None) return 223;
    if (roleRoot.children[3].textStyle.fontSize != 11.0
      || roleRoot.children[3].textColor != theme.tokens.textSecondary) return 221;
    // A button label inherits the size of what it is in.
    if (roleRoot.children[4].textStyle.fontSize != 17.0
      || roleRoot.children[4].paragraphStyle.wrap != TextWrap.None) return 222;
    var appShell = new AppShell(new Text("Content"),
      new Text("Top bar"),
      new Text("Sidebar"),
      new Text("Inspector"));
    var appShellRoot = context.submit(new Keyed("app-shell-smoke", appShell), new LayoutFrame(320.0, 192.0));
    if (appShellRoot.children.length != 2 || appShellRoot.children[0].visualKind != LayoutVisualKind.Text
      || appShellRoot.children[1].style.direction != LayoutDirection.LeftToRight
      || appShellRoot.children[1].children.length != 3) return 224;
    var appShellBody = appShellRoot.children[1];
    var appShellContentSlot = appShellBody.children[1];
    if (appShellBody.children[0].visualKind != LayoutVisualKind.Text
      || appShellContentSlot.children.length != 1
      || appShellContentSlot.children[0].visualKind != LayoutVisualKind.Text
      || appShellBody.children[2].visualKind != LayoutVisualKind.Text
      || appShellContentSlot.resolved == null
      || (cast appShellContentSlot.resolved:ResolvedLayoutItem).width <= 0.0
      || (cast appShellContentSlot.resolved:ResolvedLayoutItem).height <= 0.0) return 225;
    var shellWithBottom = new AppShell(new Text("Content"),
      new Text("Top bar"),
      null,
      null,
      null,
      null,
      new Text("Bottom bar"));
    var bottomRoot = context.submit(new Keyed("app-shell-bottom-smoke", shellWithBottom),
      new LayoutFrame(320.0, 192.0));
    var bottomBody = bottomRoot.children[1].resolved;
    var bottomBar = bottomRoot.children[2].resolved;
    if (bottomRoot.children.length != 3 || bottomRoot.children[2].text != "Bottom bar"
      || bottomBody == null || bottomBar == null || bottomBody.y + bottomBody.height > bottomBar.y) return 228;
    for (mask in 0...8) {
      var hasTopBar = (mask & 1) != 0;
      var hasSidebar = (mask & 2) != 0;
      var hasInspector = (mask & 4) != 0;
      var permutation = new AppShell(new Text("Content"),
        hasTopBar ? new Text("Top bar") : null,
        hasSidebar ? new Text("Sidebar") : null,
        hasInspector ? new Text("Inspector") : null);
      var permutationRoot = context.submit(permutation, new LayoutFrame(320.0, 192.0));
      var bodyIndex = hasTopBar ? 1 : 0;
      var expectedBodyChildren = 1 + (hasSidebar ? 1 : 0) + (hasInspector ? 1 : 0);
      if (permutationRoot.children.length != (hasTopBar ? 2 : 1)
        || permutationRoot.children[bodyIndex].children.length != expectedBodyChildren) return 226;
      var permutationBody = permutationRoot.children[bodyIndex];
      var contentIndex = hasSidebar ? 1 : 0;
      var permutationContent = permutationBody.children[contentIndex];
      if (permutationContent.children.length != 1 || permutationContent.resolved == null
        || (cast permutationContent.resolved:ResolvedLayoutItem).width <= 0.0
        || (cast permutationContent.resolved:ResolvedLayoutItem).height <= 0.0) return 227;
      var rebuiltRoot = context.submit(permutation, new LayoutFrame(320.0, 192.0));
      var rebuiltBody = rebuiltRoot.children[bodyIndex];
      if (!permutationRoot.id.equals(rebuiltRoot.id)
        || !permutationContent.id.equals(rebuiltBody.children[contentIndex].id)) return 228;
    }
    var sourceStyle = new LayoutStyle {
      width = LayoutAxis.fixed(280.0),
      height = LayoutAxis.fixed(120.0),
      padding = new Insets(11.0, 12.0, 13.0, 14.0)
    };
    var sourceBodyStyle = new LayoutStyle {direction = LayoutDirection.TopToBottom, childGap = 17.0};
    // The caller's styles override the shell's defaults, except the body's direction, which is always a row.
    var styledAppShell = new AppShell(new Text("Content"),
      null,
      null,
      null,
      sourceStyle,
      sourceBodyStyle);
    if (styledAppShell.style.width.value != 280.0 || styledAppShell.style.height.value != 120.0
      || styledAppShell.style.padding.left != 11.0 || styledAppShell.bodyStyle.childGap != 17.0
      || styledAppShell.bodyStyle.direction != LayoutDirection.LeftToRight) return 229;
    var resizedExtent = 0.0, splitExtent = 96.0, splitCollapsed = false;
    // The caller controls the extent and collapse: it keeps what the view reports and describes the view with it.
    function smokeSplit():SplitView
      return new SplitView(new Text("Primary"), new Text("Secondary"),
        resizableSide: SplitSide.Trailing,
        extent: splitExtent, minimumExtent: 64.0, maximumExtent: 144.0, collapsed: splitCollapsed,
        onResize: value -> {
          resizedExtent = value;
          splitExtent = value;
        }, onCollapsedChanged: next -> splitCollapsed = next);
    var split = smokeSplit();
    var splitRoot = context.submit(split, new LayoutFrame(320.0, 192.0));
    if (splitRoot.children.length != 3
      || splitRoot.children[0].children.length != 1 || splitRoot.children[2].children.length != 1) return 230;
    var splitDividerSemantics:Semantics = cast splitRoot.children[1].semantics;
    if (splitDividerSemantics == null || splitDividerSemantics.role != AccessibilityRole.Separator
      || !splitRoot.children[1].focusable
      || !splitDividerSemantics.actions.contains(AccessibilityAction.Increment)
      || !splitDividerSemantics.actions.contains(AccessibilityAction.Decrement)) return 230;
    var splitDividerGeometry:ResolvedLayoutItem = cast splitRoot.children[1].resolved;
    var splitPointerX = splitDividerGeometry.x + splitDividerGeometry.width * 0.5;
    var splitPointerY = splitDividerGeometry.y + splitDividerGeometry.height * 0.5;
    var observedCursor = UiCursorShape.Arrow;
    context.setCursorHandler(shape -> {
      observedCursor = shape;
    });
    context.pointerMove(splitPointerX, splitPointerY);
    if (context.events.cursorShape() != UiCursorShape.HorizontalResize
      || observedCursor != UiCursorShape.HorizontalResize) return 236;
    context.pointerDown(splitPointerX, splitPointerY, 0);
    // The native showcase rebuilds its view tree between input events. The
    // divider must retain the active drag across that frame boundary.
    splitRoot = context.submit(split, new LayoutFrame(320.0, 192.0));
    context.pointerMove(splitPointerX + 20.0, splitPointerY);
    if (context.events.cursorShape()
      != UiCursorShape.HorizontalResize) throw new Exception("Split drag cursor after rebuild (check 237)");
    context.pointerUp(splitPointerX + 20.0, splitPointerY, 0);
    if (resizedExtent != 76.0 || splitExtent != 76.0) return 231;
    context.pointerMove(splitPointerX, splitPointerY);
    context.pointerDown(splitPointerX, splitPointerY, 0);
    context.pointerCancel(0, splitPointerX + 40.0, splitPointerY);
    if (context.events.cursorShape() != UiCursorShape.Arrow || observedCursor != UiCursorShape.Arrow) return 238;
    context.setCursorHandler(null);
    splitCollapsed = true;
    splitRoot = context.submit(smokeSplit(), new LayoutFrame(320.0, 192.0));
    var collapsedSecondaryGeometry:ResolvedLayoutItem = cast splitRoot.children[2].resolved;
    if (splitRoot.children[2].style.visible || collapsedSecondaryGeometry.width != 0.0) return 232;
    splitCollapsed = false;
    var expandedSplitRoot = context.submit(smokeSplit(), new LayoutFrame(320.0, 192.0));
    if (!expandedSplitRoot.children[2].style.visible
      || !splitRoot.children[2].id.equals(expandedSplitRoot.children[2].id)) return 233;
    var verticalSplit = new SplitView(new Text("Top"), new Text("Bottom"),
      orientation: SplitOrientation.Vertical, resizableSide: SplitSide.Trailing, extent: 72.0,
      minimumExtent: 48.0, maximumExtent: 120.0, onResize: value -> {
        resizedExtent = value;
      });
    var verticalRoot = context.submit(new Keyed("vertical-split-smoke", verticalSplit),
      new LayoutFrame(320.0, 192.0));
    if (verticalRoot.children.length != 3
      || verticalRoot.style.direction != LayoutDirection.TopToBottom) return 234;
    var verticalDividerGeometry:ResolvedLayoutItem = cast verticalRoot.children[1].resolved;
    var verticalPointerX = verticalDividerGeometry.x + verticalDividerGeometry.width * 0.5;
    var verticalPointerY = verticalDividerGeometry.y + verticalDividerGeometry.height * 0.5;
    context.pointerMove(verticalPointerX, verticalPointerY);
    if (context.events.cursorShape() != UiCursorShape.VerticalResize) return 239;
    context.pointerDown(verticalPointerX, verticalPointerY, 0);
    context.pointerMove(verticalPointerX, verticalPointerY + 20.0);
    if (context.events.cursorShape() != UiCursorShape.VerticalResize) return 240;
    context.pointerUp(verticalPointerX, verticalPointerY + 20.0, 0);
    if (resizedExtent != 52.0) return 235;
    var captureClicks = 0;
    var captureExtent = 120.0;
    var captureSplit = new SplitView(new Text("Leading"), new Button("Drag target", null, () -> {
      captureClicks++;
    }), resizableSide: SplitSide.Trailing, extent: 120.0, onResize: next -> captureExtent = next);
    var captureRoot = context.submit(new Keyed("pointer-capture-split", captureSplit),
      new LayoutFrame(320.0, 192.0));
    var platformCaptureStates:Array<Bool> = [];
    context.setPointerCaptureHandler(captured -> platformCaptureStates.push(captured));
    var captureDivider = captureRoot.children[1];
    var captureButton = captureRoot.children[2].children[0];
    var captureHoverEnters = 0;
    var capturePointerDowns = 0;
    captureButton.on(UiEventKind.HoverEnter, event -> {
      if (event.target.equals(captureButton.id)) captureHoverEnters++;
    });
    captureButton.on(UiEventKind.PointerDown, _ -> {
      capturePointerDowns++;
    });
    var captureDividerGeometry:ResolvedLayoutItem = cast captureDivider.resolved;
    var captureButtonGeometry:ResolvedLayoutItem = cast captureButton.resolved;
    var captureDividerX = captureDividerGeometry.x + captureDividerGeometry.width * 0.5;
    var captureDividerY = captureDividerGeometry.y + captureDividerGeometry.height * 0.5;
    var captureButtonX = captureButtonGeometry.x + 2.0;
    var captureButtonY = captureButtonGeometry.y + 2.0;
    context.pointerMove(captureDividerX, captureDividerY);
    context.pointerDown(captureDividerX, captureDividerY, 0);
    if (!context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 1 || !platformCaptureStates[0]) return 248;
    context.pointerLeave();
    if (!context.events.hasPointerCapture(captureDivider.id) || platformCaptureStates.length != 1) return 248;
    context.pointerMove(captureDividerX - 15.0, captureDividerY);
    if (captureExtent != 175.0) return 248;
    context.pointerMove(captureDividerX, captureDividerY);
    // Physical capture is shared by the window, while logical capture stays
    // independent per pointer. Releasing pointer 1 must not release pointer 0.
    context.pointerDown(captureDividerX, captureDividerY, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 1);
    if (!context.events.hasPointerCapture(captureDivider.id, 1) || platformCaptureStates.length != 1) return 253;
    context.pointerUp(captureDividerX, captureDividerY, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 1);
    if (context.events.hasPointerCapture(captureDivider.id,
      1) || !context.events.hasPointerCapture(captureDivider.id) || platformCaptureStates.length != 1) return 254;
    context.pointerMove(captureButtonX, captureButtonY);
    var captureHovered = context.events.hoveredId();
    if (captureHoverEnters != 0 || capturePointerDowns != 0 || captureClicks != 0
      || captureHovered == null || !captureHovered.equals(captureDivider.id)
      || context.events.cursorShape() != UiCursorShape.HorizontalResize) return 249;
    context.pointerUp(captureButtonX, captureButtonY, 0);
    captureHovered = context.events.hoveredId();
    if (captureHoverEnters != 1 || captureClicks != 0 || context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 2 || platformCaptureStates[1]
      || captureHovered == null || captureButton.find(captureHovered) == null
      || context.events.cursorShape() != UiCursorShape.Arrow) return 250;
    context.pointerMove(captureDividerX, captureDividerY);
    context.pointerDown(captureDividerX, captureDividerY, 0);
    context.pointerMove(captureButtonX, captureButtonY);
    context.pointerCancel(0, captureButtonX, captureButtonY);
    if (context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 4 || !platformCaptureStates[2] || platformCaptureStates[3]
      || context.events.hoveredId() != null || context.events.cursorShape() != UiCursorShape.Arrow) return 251;
    // Detaching the host bridge releases the OS capture but preserves the
    // logical owner; reattaching must immediately restore physical capture.
    context.pointerMove(captureDividerX, captureDividerY);
    context.pointerDown(captureDividerX, captureDividerY, 0);
    if (!context.events.hasPointerCapture(captureDivider.id) || platformCaptureStates.length != 5) return 255;
    context.setPointerCaptureHandler(null);
    if (!context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 6 || platformCaptureStates[5]) return 256;
    context.setPointerCaptureHandler(captured -> platformCaptureStates.push(captured));
    if (!context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 7 || !platformCaptureStates[6]) return 257;
    context.windowFocusLost();
    if (context.events.hasPointerCapture(captureDivider.id) || platformCaptureStates.length != 8
      || platformCaptureStates[7] || context.events.hoveredId() != null) return 258;
    context.pointerMove(captureDividerX, captureDividerY);
    context.pointerDown(captureDividerX, captureDividerY, 0);
    context.submit(new Text("Unmounted capture owner"), new LayoutFrame(320.0, 192.0));
    if (context.events.hasPointerCapture(captureDivider.id)
      || platformCaptureStates.length != 10 || !platformCaptureStates[8] || platformCaptureStates[9]) return 252;
    context.setPointerCaptureHandler(null);
    if (!checkSplitKeyboard(context)) return 247;
    var reentryExtent = 200.0;
    var reentrySplit = new SplitView(new Text("First"), new Text("Second"), extent: 200.0,
      onResize: next -> reentryExtent = next);
    var reentryRoot = context.submit(new Keyed("reentry-split", reentrySplit), new LayoutFrame(400.0, 192.0));
    var reentryDivider = reentryRoot.children[1];
    var reentryGeometry:ResolvedLayoutItem = cast reentryDivider.resolved;
    var reentryX = reentryGeometry.x + reentryGeometry.width * 0.5;
    var reentryY = reentryGeometry.y + reentryGeometry.height * 0.5;
    context.pointerDown(reentryX, reentryY, 0);
    context.pointerLeave();
    if (!context.events.hasPointerCapture(reentryDivider.id)) return 248;
    context.pointerReenter(false, reentryX, reentryY);
    if (context.events.hasPointerCapture(reentryDivider.id)) return 248;
    context.pointerMove(reentryX - 20.0, reentryY);
    if (reentryExtent != 200.0) return 248;
    // Without onResize the view keeps the extent the user drags to, across builds of the same description.
    var localSplit = new SplitView(new Text("First"), new Text("Second"), extent: 120.0,
      minimumExtent: 64.0);
    var localRoot = context.submit(new Keyed("local-split", localSplit), new LayoutFrame(400.0, 192.0));
    var localGeometry:ResolvedLayoutItem = cast localRoot.children[1].resolved;
    var localX = localGeometry.x + localGeometry.width * 0.5, localY = localGeometry.y + localGeometry.height * 0.5;
    context.pointerDown(localX, localY, 0);
    context.pointerMove(localX - 20.0, localY);
    context.pointerUp(localX - 20.0, localY, 0);
    localRoot = context.submit(new Keyed("local-split", localSplit), new LayoutFrame(400.0, 192.0));
    var localSemantics:Semantics = cast localRoot.children[1].semantics;
    var localTrailing:ResolvedLayoutItem = cast localRoot.children[2].resolved;
    if (localSemantics.numericValue != 140.0 || localTrailing.width != 140.0)
      throw new Exception('A local split did not keep its dragged extent: ${localSemantics.numericValue}, ${localTrailing.width}');
    var inheritedColor = Color.rgba(0.24, 0.31, 0.42, 1.0);
    var nestedColor = Color.rgba(0.76, 0.42, 0.18, 1.0);
    var outerStyle = TextStyleOverride.combine(TextStyleOverride.text(Length.px(22.0), Length.px(1.25),
      inheritedColor),
      TextStyleOverride.paragraph(null, TextAlignment.Center, Length.px(30.0), TextDirection.Rtl));
    if (outerStyle == null) throw new Exception("Combining two text style overrides gave none");
    var typography = new DefaultTextStyle(new Column([
      new Keyed("outer", new Text("Outer")),
      new Keyed("nested",
        new DefaultTextStyle(new Text("Nested"), TextStyleOverride.text(Length.px(28.0), null, nestedColor))),
      new Keyed("after", new Text("After"))
    ]), outerStyle);
    var typographyRoot = context.submit(typography, new LayoutFrame(320.0, 192.0));
    var outerText = typographyRoot.children[0];
    var nestedText = typographyRoot.children[1];
    var afterText = typographyRoot.children[2];
    if (outerText.textStyle.fontSize != 22.0 || outerText.textStyle.letterSpacing != 1.25
      || outerText.paragraphStyle.alignment != TextAlignment.Center
      || outerText.paragraphStyle.lineHeight
      != 30.0 || outerText.paragraphStyle.direction != TextDirection.Rtl
      || outerText.textColor != inheritedColor || nestedText.textStyle.fontSize != 28.0
      || nestedText.textStyle.letterSpacing != 1.25 || nestedText.paragraphStyle.alignment
      != TextAlignment.Center || nestedText.textColor != nestedColor
      || afterText.textStyle.fontSize != 22.0 || afterText.textColor != inheritedColor) return 215;
    var inheritedField = new TextField("edit");
    var inheritedFieldRoot = context.submit(new DefaultTextStyle(inheritedField,
      TextStyleOverride.text(Length.px(19.0))),
      new LayoutFrame(320.0, 192.0));
    if (inheritedFieldRoot.children[0].children[0].textStyle.fontSize != 19.0) return 216;
    inheritedFieldRoot = context.submit(new DefaultTextStyle(inheritedField,
      TextStyleOverride.text(Length.px(23.0))),
      new LayoutFrame(320.0, 192.0));
    var inheritedEditorState:TextFieldState = context.mountState(inheritedFieldRoot.id, TextFieldState);
    var inheritedEditor:TextEditorState = cast inheritedEditorState.editor;
    if (inheritedFieldRoot.children[0].children[0].textStyle.fontSize != 23.0
      || inheritedEditor.textStyle.fontSize != 23.0) return 217;
    var paragraphField = new TextField("edit", tabWidth: 8, wrap: TextWrap.None);
    var paragraphRoot = context.submit(new DefaultTextStyle(new Column([
      new Keyed("field", paragraphField),
      new Keyed("sibling", new Text("Sibling"))
    ]),
      TextStyleOverride.paragraph(TextWrap.Word, null, null, null, 3)),
      new LayoutFrame(320.0, 192.0));
    var fieldParagraph = paragraphRoot.children[0].children[0].children[0].paragraphStyle;
    var siblingParagraph = paragraphRoot.children[1].paragraphStyle;
    if (fieldParagraph.wrap != TextWrap.None || fieldParagraph.tabWidth != 8
      || siblingParagraph.wrap != TextWrap.Word
      || siblingParagraph.tabWidth != 3)
      throw new Exception("A text field changed its sibling's inherited paragraph style");
    var themedClicks = 0;
    var themedButton = new Button("Themed", onClick: () -> {
      themedClicks++;
    }, variant: ButtonVariant.Primary);
    var themedFrame = new LayoutFrame(256.0, 192.0);
    var themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    if (!frameMetricsValid(context, false)) return 236;
    if (!context.focusWidget(themedRoot.id)) return 80;
    context.key(UiEventKind.KeyDown, UiKey.Tab);
    themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    var themedStyle = themedRoot.computedStyle;
    if (themedRoot.style.background != theme.tokens.accent || themedStyle == null
      || themedStyle.getColor(StyleProperty.BorderColor) != theme.tokens.textOnAccent
      || themedStyle.getNumber(StyleProperty.BorderWidth)
      != 1.0) throw new Exception("Focused primary buttons must retain their fill and show a contrasting border");
    themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    // Equal inputs keep the button's body, so the repeated frame resolves nothing that misses the style cache.
    var repeatedMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (repeatedMetrics == null || repeatedMetrics.nodeCount != 2
      || repeatedMetrics.styleCacheMisses != 0)
      throw new Exception("Repeated themed frame cache hits (check 237)");
    if (!frameInvalidationValid(context, false, false)) return 238;
    var themedLabelGeometry:ResolvedLayoutItem = cast themedRoot.children[0].resolved;
    var themedX = themedLabelGeometry.x + themedLabelGeometry.width * 0.5;
    var themedY = themedLabelGeometry.y + themedLabelGeometry.height * 0.5;
    context.pointerMove(themedX, themedY);
    themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    var themedSnapshot = context.inspect();
    if (themedRoot.style.background.red != 0.8
      || !themedSnapshot[0].hovered || !themedSnapshot[1].hovered) return 82;
    if (!frameInvalidationValid(context, true, true)) return 239;
    // The label is on the hover path too; built again or kept, it carries the routed state the same.
    if (context.verifyRetention(themedFrame) != null) return 505;
    context.pointerDown(themedX, themedY, 0);
    themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    themedSnapshot = context.inspect();
    if (themedRoot.style.background.red != 0.7
      || !themedSnapshot[0].pressed || themedSnapshot[1].pressed) return 83;
    context.pointerUp(themedX, themedY, 0);
    if (themedClicks != 1 || context.inspect()[0].pressed) return 84;
    themedButton = new Button("Themed", onClick: () -> {
      themedClicks++;
    }, enabled: false, variant: ButtonVariant.Primary);
    themedRoot = context.submit(new Keyed("Themed", themedButton), themedFrame);
    if (themedRoot.style.background.red != 0.2) return 85;
    var inspected = context.inspect();
    var inspectedBackgroundSource:Null<StyleSource> = inspected[0].computedStyle == null
      ? null : inspected[0].computedStyle.source(StyleProperty.Background);
    if (inspected.length != 2 || inspected[0].label != "Themed" || inspected[1].parentId != inspected[0].id
      || context.dumpTree().length == 0 || context.auditAccessibility().length != 0
      || inspected[0].styleType != "button" || inspected[0].computedStyle == null
      || inspectedBackgroundSource == null || inspectedBackgroundSource.selector != "button:disabled"
      || !inspected[0].interactionStates.contains(StyleState.Disabled)) return 99;
    var inspectorEffects = new StyleSheet("InspectorEffects");
    inspectorEffects.rule(StyleSelector.widget(Button.Kind),
      [
        StyleValue.effects(EffectChain.of([new BlurEffect(4.0)])),
        StyleValue.backdropEffects(EffectChain.of([ColorFactorEffect.brightness(1.1)])),
        StyleValue.mask(Mask.roundedRect(6.0))
      ]);
    context.setStyleSheet(inspectorEffects);
    context.submit(new Keyed("Inspector effects", new Button("Inspector effects", null, () -> {})),
      new LayoutFrame(256.0, 192.0));
    var effectSnapshot = context.inspect()[0];
    if (!effectSnapshot.causesIsolation || effectSnapshot.effectPasses != 3
      || effectSnapshot.backdropEffectPasses != 1
      || effectSnapshot.maskPasses != 1 || effectSnapshot.effectDescriptions.length != 1
      || effectSnapshot.backdropEffectDescriptions.length != 1 || effectSnapshot.isolationReasons.join(",")
      != "effects,backdrop-effects,mask" || effectSnapshot.estimatedIntermediateTargets != 5
      || effectSnapshot.inkOverflow.left != 12.0
      || effectSnapshot.paintBounds.width <= effectSnapshot.bounds.width
      || effectSnapshot.estimatedRenderTargetBytes <= 0.0) return 101;
    context.setStyleSheet(new StyleSheet("Application"));
    var unnamedSemantics:Semantics = cast themedRoot.semantics;
    themedRoot.semantics = unnamedSemantics.with(label: "");
    if (AccessibilityAudit.isValid(themedRoot)) return 100;
    var navigationTokens = new ThemeTokens {
      surfaceRaised = Color.rgba(0.11, 0.12, 0.13, 1.0),
      surfaceHover = Color.rgba(0.31, 0.32, 0.33, 1.0)
    };
    context.setTheme(new Theme(navigationTokens));
    context.pointerLeave();
    var navigationButton = new Button("Navigation", variant: ButtonVariant.Navigation);
    var navigationRoot = context.submit(new Keyed("Navigation", navigationButton), themedFrame);
    if (navigationRoot.styleClasses.indexOf("navigation") < 0 || navigationRoot.style.background.red
      != 0.11) throw new Exception("FrameworkSmoke: navigation button initial background");
    var navigationGeometry:ResolvedLayoutItem = cast navigationRoot.resolved;
    context.pointerMove(navigationGeometry.x + 2.0, navigationGeometry.y + 2.0);
    navigationRoot = context.submit(new Keyed("Navigation", navigationButton), themedFrame);
    if (navigationRoot.style.background.red != 0.31) return 241;
    var navigationReplacement = new Button("Navigation replacement", variant: ButtonVariant.Navigation);
    var replacementRoot = context.submit(new Keyed("Navigation replacement", navigationReplacement),
      themedFrame);
    if (replacementRoot.style.background.red
      != 0.31)
      throw new Exception("A newly mounted button under a stationary pointer must resolve its hover style before paint");
    return 0;
  }

  private static function checkFrameworkWidgetsAndReactive(fonts:FontCollection, context:UiContext):Int {
    // Remaining widgets resolve through the same application cascade, including
    // paint-only properties consumed by their retained custom painters.
    var migratedStyles = new StyleSheet("MigratedWidgets");
    migratedStyles.rule(StyleSelector.widget(Slider.Kind),
      [
        StyleValue.sliderTrackColor(Color.rgba(0.11, 0.12, 0.14, 1.0)),
        StyleValue.sliderFillColor(Color.rgba(0.91, 0.31, 0.18, 1.0)),
        StyleValue.sliderThumbColor(Color.rgba(0.98, 0.98, 0.98, 1.0))
      ]);
    migratedStyles.rule(StyleSelector.widget(ProgressBar.Kind),
      [
        StyleValue.progressTrackColor(Color.rgba(0.12, 0.13, 0.15, 1.0)),
        StyleValue.progressFillColor(Color.rgba(0.20, 0.78, 0.42, 1.0))
      ]);
    migratedStyles.rule(StyleSelector.widget(Popup.ContentType),
      [StyleValue.background(Color.rgba(0.18, 0.12, 0.22, 1.0))]);
    migratedStyles.rule(StyleSelector.widget(Tooltip.Kind),
      [StyleValue.background(Color.rgba(0.92, 0.72, 0.12, 1.0))]);
    context.setStyleSheet(migratedStyles);
    var migratedSlider = new Slider("Level", 0.5);
    var migratedSliderRoot = context.submit(new Keyed("migrated-slider", migratedSlider),
      new LayoutFrame(256.0, 192.0));
    var sliderFillSource:Null<StyleSource> = migratedSliderRoot.computedStyle
      == null ? null : migratedSliderRoot.computedStyle.source(StyleProperty.SliderFillColor);
    if (migratedSliderRoot.computedStyle == null
      || migratedSliderRoot.computedStyle.getColor(StyleProperty.SliderFillColor).red != 0.91
      || sliderFillSource == null
      || sliderFillSource.stylesheet != "MigratedWidgets" || migratedSliderRoot.styleType != "slider") return 226;
    var migratedProgressRoot = context.submit(new Keyed("migrated-progress", new ProgressBar(0.5)),
      new LayoutFrame(256.0, 192.0));
    var progressFillSource:Null<StyleSource> = migratedProgressRoot.computedStyle
      == null ? null : migratedProgressRoot.computedStyle.source(StyleProperty.ProgressFillColor);
    if (migratedProgressRoot.computedStyle == null
      || migratedProgressRoot.computedStyle.getColor(StyleProperty.ProgressFillColor).green != 0.78
      || progressFillSource == null || progressFillSource.stylesheet != "MigratedWidgets") return 227;
    var migratedPopupRoot = context.submit(new Keyed("migrated-popup", new Popup(new Text("Popup"))),
      new LayoutFrame(256.0, 192.0));
    var migratedPopupPanel = migratedPopupRoot.children[1];
    var popupBackgroundSource:Null<StyleSource> = migratedPopupPanel.computedStyle
      == null ? null : migratedPopupPanel.computedStyle.source(StyleProperty.Background);
    if (migratedPopupPanel.computedStyle == null
      || migratedPopupPanel.computedStyle.getColor(StyleProperty.Background).red != 0.18
      || popupBackgroundSource == null || popupBackgroundSource.stylesheet != "MigratedWidgets"
      || migratedPopupPanel.styleType != "popup-content") return 228;
    var migratedTooltipRoot = context.submit(new Keyed("migrated-tooltip",
      new Tooltip(new Text("Anchor"), new Text("Hint"))),
      new LayoutFrame(256.0, 192.0));
    var migratedTooltipNode = migratedTooltipRoot.children[1];
    var tooltipBackgroundSource:Null<StyleSource> = migratedTooltipNode.computedStyle
      == null ? null : migratedTooltipNode.computedStyle.source(StyleProperty.Background);
    if (migratedTooltipNode.computedStyle == null
      || migratedTooltipNode.computedStyle.getColor(StyleProperty.Background).red != 0.92
      || tooltipBackgroundSource == null || tooltipBackgroundSource.stylesheet != "MigratedWidgets") return 229;
    context.setStyleSheet(new StyleSheet("Application"));

    var taps = 0;
    var doubleTaps = 0;
    var longPresses = 0;
    var dragStarts = 0;
    var dragMoves = 0;
    var dragEnds = 0;
    var gestures = new GestureDetector(new SizedBox(new Text("Drag here"),
      LayoutAxis.fixed(100.0),
      LayoutAxis.fixed(60.0)), [GestureRecognizer.tap((_:GestureEvent) -> {
        taps++;
      }), GestureRecognizer.doubleTap((_:GestureEvent) -> {
      doubleTaps++;
    }), GestureRecognizer.longPress((_:GestureEvent) -> {
      longPresses++;
    }), GestureRecognizer.drag(6.0, (_:GestureEvent) -> {
      dragStarts++;
    }, (_:GestureEvent) -> {
      dragMoves++;
    }, (_:GestureEvent) -> {
      dragEnds++;
    })]);
    var gestureFrame = new LayoutFrame(256.0, 192.0);
    var gestureRoot = context.submit(new Keyed("gesture-smoke", gestures), gestureFrame);
    var gestureGeometry:ResolvedLayoutItem = cast gestureRoot.children[0].resolved;
    var gestureX = gestureGeometry.x + 10.0;
    var gestureY = gestureGeometry.y + 10.0;
    context.pointerDown(gestureX, gestureY, 0);
    context.pointerUp(gestureX, gestureY, 0);
    gestureFrame.deltaSeconds = 0.1;
    gestureRoot = context.submit(new Keyed("gesture-smoke", gestures), gestureFrame);
    gestureFrame.deltaSeconds = 0.0;
    context.pointerDown(gestureX, gestureY, 0);
    context.pointerUp(gestureX, gestureY, 0);
    if (taps != 2 || doubleTaps != 1) return 86;
    context.pointerDown(gestureX, gestureY, 0);
    gestureFrame.deltaSeconds = 0.6;
    gestureRoot = context.submit(new Keyed("gesture-smoke", gestures), gestureFrame);
    gestureFrame.deltaSeconds = 0.0;
    context.pointerUp(gestureX, gestureY, 0);
    if (longPresses != 1 || taps != 2) return 87;
    context.pointerDown(gestureX, gestureY, 0);
    context.pointerMove(gestureX + 20.0, gestureY + 10.0);
    context.pointerUp(gestureX + 20.0, gestureY + 10.0, 0);
    if (dragStarts != 1 || dragMoves == 0 || dragEnds != 1 || taps != 2) return 88;

    var animationUpdates = 0;
    var animationCompletions = 0;
    var animation = new AnimationController(context.animations, _ -> {
      animationUpdates++;
    }, () -> {
      animationCompletions++;
    });
    animation.play(0.0, 100.0, 1.0, Easing.EaseInOut);
    var animationFrame = new LayoutFrame(256.0, 192.0);
    animationFrame.deltaSeconds = 0.5;
    context.submit(new Text("Tween"), animationFrame);
    if (animation.value < 49.9 || animation.value > 50.1 || animationUpdates != 1) return 89;
    context.submit(new Text("Tween"), animationFrame);
    if (animation.value != 100.0 || animation.active || animationCompletions != 1) return 90;

    // Transform animation is a composite-only change: the resolved box keeps
    // its layout size while the visual transform changes between submits.
    var transformStyle = new LayoutStyle {width = LayoutAxis.fixed(120.0), height = LayoutAxis.fixed(48.0)};
    var transformCanvas = new TranslatedCanvas(transformStyle);
    var transformFrame = new LayoutFrame(256.0, 192.0);
    transformFrame.deltaSeconds = 0.0;
    var transformRoot = context.submit(transformCanvas, transformFrame);
    var initialTransformGeometry:ResolvedLayoutItem = cast transformRoot.resolved;
    var transformWidth = initialTransformGeometry.width;
    var transformHeight = initialTransformGeometry.height;
    var initialContentRevision = transformRoot.contentRevision;
    var initialGeometryRevision = transformRoot.geometryRevision;
    var initialCompositeRevision = transformRoot.compositeRevision;
    var transformAnimation = new AnimationController(context.animations, value -> {
      transformCanvas.offset = value;
    });
    transformAnimation.play(0.0, 48.0, 1.0, Easing.EaseInOut);
    transformFrame.deltaSeconds = 0.5;
    transformRoot = context.submit(transformCanvas, transformFrame);
    var transformGeometry:ResolvedLayoutItem = cast transformRoot.resolved;
    var transformMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (transformMetrics == null || transformMetrics.layoutInvalidatedNodes != 0
      || !transformMetrics.nativeLayoutSubmitted || transformMetrics.nativeLayoutReused
      || transformMetrics.compositeInvalidatedNodes <= 0 || transformMetrics.hitGeometryInvalidatedNodes <= 0
      || transformGeometry.width != transformWidth || transformGeometry.height != transformHeight
      || transformGeometry.transform.tx == 0.0 || transformRoot.contentRevision != initialContentRevision
      || transformRoot.geometryRevision <= initialGeometryRevision
      || transformRoot.compositeRevision <= initialCompositeRevision) return 241;
    var opacitySheet = new StyleSheet("RevisionOpacity");
    opacitySheet.rule(StyleSelector.widget(CanvasView.Kind), [StyleValue.opacity(0.5)]);
    context.setStyleSheet(opacitySheet);
    transformFrame.deltaSeconds = 0.0;
    var opacityRoot = context.submit(transformCanvas, transformFrame);
    if (opacityRoot.geometryRevision != transformRoot.geometryRevision
      || opacityRoot.contentRevision != transformRoot.contentRevision || opacityRoot.compositeRevision
      <= transformRoot.compositeRevision || !(opacityRoot.invalidationFlags).contains(UiDirtyFlag.NeedsComposite)
      || (opacityRoot.invalidationFlags).contains(UiDirtyFlag.NeedsHitGeometry)) {
      println('revision opacity check failed content=${opacityRoot.contentRevision}/${transformRoot.contentRevision} geometry=${opacityRoot.geometryRevision}/${transformRoot.geometryRevision} composite=${opacityRoot.compositeRevision}/${transformRoot.compositeRevision} flags=${opacityRoot.invalidationFlags}');
      return 242;
    }
    var opacityMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (opacityMetrics == null || opacityMetrics.nativeLayoutSubmitted
      || !opacityMetrics.nativeLayoutReused || opacityMetrics.resolvedGeometryChangedNodes != 0
      || opacityMetrics.resolvedGeometryReusedNodes != 1) return 243;
    context.setStyleSheet(new StyleSheet("Application"));
    var spring = new SpringController(0.0, 180.0, 24.0, 1.0, 0.001, context.animations);
    spring.setTarget(1.0);
    animationFrame.deltaSeconds = 1.0 / 60.0;
    for (_ in 0...120) context.submit(new Text("Spring"), animationFrame);
    if (spring.value < 0.99 || spring.active || context.animations.activeCount != 0) return 91;
    var restarting:Null<AnimationController> = null;
    var restartCompletions = 0;
    var restart = new AnimationController(context.animations, null, () -> {
      restartCompletions++;
      var controller = restarting;
      if (restartCompletions == 1 && controller != null) controller.play(0.0, 1.0, 0.1);
    });
    restarting = restart;
    restart.play(0.0, 1.0, 0.1);
    animationFrame.deltaSeconds = 0.1;
    context.submit(new Text("Restart"), animationFrame);
    if (restartCompletions != 1 || !restart.active || context.animations.activeCount != 1) return 119;
    context.submit(new Text("Restart"), animationFrame);
    if (restartCompletions != 2 || restart.active || context.animations.activeCount != 0) return 121;
    var loop = new LoopAnimation();
    var firstHandle = context.animations.track(loop);
    var secondHandle = context.animations.track(loop);
    if (firstHandle != secondHandle || context.animations.activeCount != 1) return 117;
    firstHandle.cancel();
    if (firstHandle.active || context.animations.activeCount != 0) return 118;

    function spinnerView(running:Bool):Spinner
      return new Spinner("Loading", null, SpinnerKind.Dots, Color.rgba(0.3, 0.7, 1.0, 1.0), 1.5,
        running:);
    var spinner = spinnerView(true);
    var spinnerFrame = new LayoutFrame(256.0, 192.0);
    var animationRequests = 0;
    context.onAnimationFrameRequested = () -> {
      animationRequests++;
    };
    var spinnerRoot = context.submit(spinner, spinnerFrame);
    var spinnerSemantics:Semantics = cast spinnerRoot.semantics;
    if (spinnerRoot.resolved == null || (cast spinnerRoot.resolved:ResolvedLayoutItem).width != 24.0
      || (cast spinnerRoot.resolved:ResolvedLayoutItem).height != 24.0
      || spinnerSemantics == null || spinnerSemantics.role != AccessibilityRole.ProgressBar
      || spinnerSemantics.label != "Loading" || !spinnerSemantics.states.contains(AccessibilityState.Busy)
      || context.animations.activeCount != 1 || animationRequests == 0) return 109;
    // The dots spinner steps at a fixed rate: the host waits for the next step instead of drawing every refresh, and its
    // frames rebuild nothing (the spinner's paint has no cache key, so it repaints in a reused frame).
    var spinnerWait = context.animationWaitSeconds();
    if (context.needsAnimationFrame || context.isDirty()
      || spinnerWait <= 0.0 || spinnerWait > 1.0 / SpinnerClock.StepsPerSecond + 0.0001) return 109;
    spinnerFrame.deltaSeconds = 0.25;
    context.submit(spinner, spinnerFrame);
    if (context.animations.activeCount != 1
      || context.needsAnimationFrame || context.isDirty() || context.animationWaitSeconds() <= 0.0) return 110;
    var cachedSpinner = () -> spinner;
    context.submit(new KeyedRoot("spinner-smoke", cachedSpinner), spinnerFrame);
    spinnerFrame.deltaSeconds = 1.0 / SpinnerClock.StepsPerSecond;
    context.submit(new KeyedRoot("spinner-smoke", cachedSpinner), spinnerFrame);
    var spinnerMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (spinnerMetrics == null || !spinnerMetrics.reusedSubmission) return 110;
    var ringClock = new SpinnerClock(1.5, SpinnerKind.Ring);
    ringClock.advance(1.0 / 120.0);
    if (ringClock.delaySeconds() != 0.0 || (ringClock.phase - 0.0125).abs() > 1e-9) return 110;
    ringClock.advance(0.75);
    if ((ringClock.phase - 0.1375).abs() > 1e-9) return 110;
    var clock = new SpinnerClock(1.0, SpinnerKind.Dots);
    clock.advance(0.5 / SpinnerClock.StepsPerSecond);
    if (clock.steps != 0
      || clock.phase != 0.0
      || (clock.delaySeconds() - 0.5 / SpinnerClock.StepsPerSecond).abs() > 1e-9) return 110;
    // A wake within timer jitter of the boundary takes the step rather than scheduling another wake.
    clock.advance(0.5 / SpinnerClock.StepsPerSecond - 0.001);
    if (clock.steps != 1 || clock.delaySeconds() <= 1.0 / SpinnerClock.StepsPerSecond) return 110;
    clock.advance(3.0 / SpinnerClock.StepsPerSecond);
    if (clock.steps != 4 || (clock.phase - 4.0 / SpinnerClock.StepsPerSecond).abs() > 1e-9) return 110;
    spinnerFrame.deltaSeconds = 0.0;
    spinnerRoot = context.submit(spinnerView(false), spinnerFrame);
    spinnerSemantics = cast spinnerRoot.semantics;
    if (context.animations.activeCount != 0 || spinnerSemantics.states.contains(AccessibilityState.Busy)
      || spinnerSemantics.value != "Paused" || context.needsAnimationFrame || context.isDirty()) return 111;
    spinnerRoot = context.submit(spinnerView(true), spinnerFrame);
    if (context.animations.activeCount != 1) return 112;
    var spinnerId = spinnerRoot.id;
    context.onAnimationFrameRequested = null;
    context.submit(new Text("Unmount"), spinnerFrame);
    if (context.stateStore.contains(spinnerId) || context.animations.activeCount != 0) return 112;

    var spinnerGeometry = new ResolvedLayoutItem(1,
      1,
      0.0,
      0.0,
      24.0,
      24.0,
      new Rect(0.0, 0.0, 24.0, 24.0),
      new Rect(0.0, 0.0, 24.0, 24.0),
      Transform2D.identity(),
      0.0);
    var spinnerPainter = new SpinnerPainter(context.animations, Color.rgba(0.3, 0.7, 1.0, 1.0), 1.0);
    spinnerPainter.setRunning(true);
    if (!context.animations.needsFrame) return 113;
    var spinnerCanvas = new Canvas();
    var spinnerList = DisplayList.create();
    spinnerPainter.paintFrame(spinnerCanvas, spinnerGeometry);
    spinnerCanvas.update(spinnerList);
    if (spinnerList.info().commandCount <= 0) return 113;
    spinnerList.clear();
    spinnerCanvas.reset();
    spinnerPainter.configure(SpinnerKind.Dots, Color.rgba(0.3, 0.7, 1.0, 1.0), 1.0);
    if (context.animations.needsFrame || context.animations.activeCount != 1) return 114;
    spinnerPainter.paintFrame(spinnerCanvas, spinnerGeometry);
    spinnerCanvas.update(spinnerList);
    if (spinnerList.info().commandCount <= 0) return 114;
    spinnerList.clear();
    spinnerCanvas.reset();
    spinnerPainter.configure(SpinnerKind.Bars, Color.rgba(0.3, 0.7, 1.0, 1.0), 1.0);
    spinnerPainter.paintFrame(spinnerCanvas, spinnerGeometry);
    spinnerCanvas.update(spinnerList);
    if (spinnerList.info().commandCount <= 0) return 115;
    spinnerList.clear();
    spinnerCanvas.reset();
    spinnerPainter.configure(SpinnerKind.Pulse, Color.rgba(0.3, 0.7, 1.0, 1.0), 1.0);
    spinnerPainter.paintFrame(spinnerCanvas, spinnerGeometry);
    spinnerCanvas.update(spinnerList);
    if (spinnerList.info().commandCount <= 0) return 116;
    spinnerList.clear();
    spinnerCanvas.reset();
    spinnerList.dispose();
    spinnerPainter.dispose();
    var accessibilityResult = AccessibilityContract.run(fonts);
    if (accessibilityResult != 0) return 120 + accessibilityResult;

    var degenerateCanvas = new Canvas();
    var degenerateList = DisplayList.create();
    if (degenerateCanvas.fillRectIfPositive(new Rect(0.0,
      0.0, 0.0, 4.0), Color.rgba(0.2, 0.4, 0.8, 0.5))
      || degenerateCanvas.fillRectIfPositive(new Rect(0.0, 0.0, 4.0, -1.0),
      Color.rgba(0.2, 0.4, 0.8, 0.5))) return 107;
    degenerateCanvas.update(degenerateList);
    if (degenerateList.info().commandCount != 0) return 108;
    degenerateList.dispose();

    var overlayCanvas = new Canvas();
    var overlayList = DisplayList.create();
    overlayCanvas.fillRect(new Rect(2.0, 3.0, 12.0, 8.0), Color.rgba(0.2, 0.4, 0.8, 0.5));
    overlayCanvas.update(overlayList);
    if (overlayList.info().commandCount != 2) return 29;
    overlayList.clear();
    overlayList.dispose();

    var gradientCanvas = new Canvas();
    var gradientList = DisplayList.create();
    gradientCanvas.fillLinearGradientRect(new Rect(0.0, 0.0, 32.0, 16.0),
      0.0,
      0.0,
      32.0,
      0.0,
      [
        new GradientStop(0.0, Color.rgba(0.2, 0.4, 0.8, 1.0)),
        new GradientStop(1.0, Color.rgba(0.2, 0.8, 0.4, 1.0))
      ]);
    gradientCanvas.update(gradientList);
    if (gradientList.info().commandCount != 2) return 235;
    gradientCanvas.reset();
    gradientList.dispose();
    var gradientDecorationCanvas = new Canvas();
    var gradientDecorationList = DisplayList.create();
    new GradientDecoration(Color.rgba(0.2, 0.4, 0.8, 1.0),
      Color.rgba(0.2, 0.8, 0.4, 1.0)).paint(gradientDecorationCanvas,
      new ResolvedLayoutItem(602,
      1,
      0.0,
      0.0,
      32.0,
      16.0,
      new Rect(0.0, 0.0, 32.0, 16.0),
      new Rect(0.0, 0.0, 32.0, 16.0),
      Transform2D.identity(),
      0.0),
      ComputedStyle.empty());
    gradientDecorationCanvas.update(gradientDecorationList);
    if (gradientDecorationList.info().commandCount != 2) return 264;
    gradientDecorationList.dispose();

    var cachedBuilds = 0;
    var cachedFrame = new LayoutFrame(256.0, 192.0);
    var cachedRoot = context.submit(new KeyedRoot("framework-cache", () -> {
      cachedBuilds++;
      return new Text("Cached");
    }), cachedFrame);
    var reusedRoot = context.submit(new KeyedRoot("framework-cache", () -> {
      cachedBuilds++;
      return new Text("Should not build");
    }), cachedFrame);
    var cachedMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (cachedBuilds != 1 || reusedRoot != cachedRoot
      || cachedMetrics == null || !cachedMetrics.reusedSubmission
      || cachedMetrics.styleResolutions != 0) return 109;
    cachedFrame.deltaSeconds = 0.1;
    var jitteredRoot = context.submit(new KeyedRoot("framework-cache", () -> {
      cachedBuilds++;
      return new Text("Should still reuse on timing jitter");
    }), cachedFrame);
    cachedMetrics = context.frameMetrics;
    if (cachedBuilds != 1
      || jitteredRoot != cachedRoot || cachedMetrics == null || !cachedMetrics.reusedSubmission) return 110;

    // A component root over observed state, submitted with `submit` every frame as an application does: equal to the last
    // one and with nothing it read changed, nothing builds and the whole frame is reused; a change to what it read builds
    // it again.
    var rootState = new SmokeRootState(), rootBuilds = new SmokeBuildCount();
    context.submit(new SmokeComponentRoot(rootState, rootBuilds), cachedFrame);
    context.submit(new SmokeComponentRoot(rootState, rootBuilds), cachedFrame);
    var rootMetrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (rootBuilds.count != 1 || rootMetrics == null || !rootMetrics.reusedSubmission) return 265;
    rootState.label = "Changed";
    var changedRoot = context.submit(new SmokeComponentRoot(rootState, rootBuilds), cachedFrame);
    var shown = false;
    changedRoot.walk(node -> if (node.semantics != null && node.semantics.label == "Changed") shown = true);
    if (rootBuilds.count != 2 || !shown) return 266;
    // A frame that only runs the root's body again releases the resource state the body stopped using, in that frame.
    var holderState = new SmokeRootState(), holderCounts = new SmokeBuildCount();
    context.submit(new SmokeResourceRoot(holderState, holderCounts), cachedFrame);
    context.submit(new SmokeResourceRoot(holderState, holderCounts), cachedFrame);
    if (holderCounts.held != 1) return 267;
    holderState.label = "Released";
    context.submit(new SmokeResourceRoot(holderState, holderCounts), cachedFrame);
    if (holderCounts.count != 2 || holderCounts.held != 0) return 268;
    if (!checkWindowChrome(context)) return 231;
    checkUiOverlay();

    // Disposing the context disposes the state of what is mounted.
    var cleaned = 0;
    context.submit(new DockPanelSmoke(() -> {}, () -> cleaned++), cachedFrame);
    context.dispose();
    if (cleaned != 1) return 31;
    return 0;
  }

  static function propertyInputContrastValid(fonts:FontCollection):Bool {
    var theme = haxeon.ui.theme.Theme.light();
    var context = new UiContext(null, fonts, theme);
    context.diagnose(diagnostics);
    var values = ["1.5", "0.1", "Blue box", "#458AFF"];
    for (index in 0...values.length) {
      var fieldStyle = new LayoutStyle();
      fieldStyle.width = LayoutAxis.fixed(220.0);
      var field = new TextField(values[index], null, fieldStyle, enabled: index != 1,
        classes: [PropertyEditor.InputClass]);
      var root = context.submit(field, new LayoutFrame(240.0, 40.0));
      var expected = field.enabled ? theme.tokens.textPrimary : theme.tokens.textDisabled;
      var computed = root.computedStyle;
      if (computed == null) {
        context.dispose();
        return false;
      }
      var foreground:Color = computed.getColor(haxeon.ui.style.StyleProperty.TextColor);
      var background:Color = computed.getColor(haxeon.ui.style.StyleProperty.Background);
      var rendered:Color = root.children[0].children[0].textColor;
      if (foreground == null || background == null || rendered == null
        || root.children[0].children[0].visualKind
        != LayoutVisualKind.Text || foreground.red != expected.red || foreground.green != expected.green
        || foreground.blue != expected.blue || rendered.red != expected.red || rendered.green != expected.green
        || rendered.blue != expected.blue || background.red != theme.tokens.surfaceSunken.red
        || background.green
        != theme.tokens.surfaceSunken.green || background.blue != theme.tokens.surfaceSunken.blue
        || contrastRatio(foreground,
        background) < 4.5) {
        context.dispose();
        return false;
      }
    }
    context.dispose();
    return true;
  }

  static function defaultTextFieldContrastValid(fonts:FontCollection):Bool {
    for (theme in [haxeon.ui.theme.Theme.light(), haxeon.ui.theme.Theme.dark()]) {
      var context = new UiContext(null, fonts, theme);
      context.diagnose(diagnostics);
      var root = context.submit(new Keyed("default-field", new TextField("Rename me")),
        new LayoutFrame(280.0, 48.0));
      var computed = root.computedStyle;
      if (computed == null) {
        context.dispose();
        return false;
      }
      var background:Color = computed.getColor(haxeon.ui.style.StyleProperty.Background);
      var foreground:Color = root.children[0].children[0].textColor;
      var valid = background != null && foreground != null
        && background.red == theme.tokens.surfaceSunken.red
        && background.green == theme.tokens.surfaceSunken.green
        && background.blue == theme.tokens.surfaceSunken.blue && contrastRatio(foreground,
        background) >= 4.5;
      context.dispose();
      if (!valid) return false;
    }
    return true;
  }

  /**
	 * A field changes only its width by starting from `TextField.defaultStyle`, a new style each call: it keeps the default's
	 * height and padding.
	 */
  static function textFieldDefaultStyleRefines(fonts:FontCollection):Bool {
    var style = TextField.defaultStyle();
    style.width = LayoutAxis.fixed(320.0);
    if (TextField.defaultStyle().width.value != 240.0
      || TextField.defaultStyle(true).height.value != 120.0) return false;
    var context = new UiContext(null, fonts, haxeon.ui.theme.Theme.light());
    context.diagnose(diagnostics);
    var root = context.submit(new Keyed("wide-field", new TextField("Wide", style:)),
      new LayoutFrame(400.0, 80.0));
    var geometry:ResolvedLayoutItem = cast root.resolved;
    var valid = geometry.width == 320.0 && geometry.height == 40.0 && root.style.padding.left == 10.0;
    context.dispose();
    return valid;
  }

  /**
	 * A widget's style overrides the theme in each field it assigns, a value equal to LayoutStyle's default included: the
	 * theme gives text fields a background, and a field asked for a transparent one gets it.
	 */
  static function localDefaultValueOverridesTheme(fonts:FontCollection):Bool {
    var theme = haxeon.ui.theme.Theme.light();
    var context = new UiContext(null, fonts, theme);
    context.diagnose(diagnostics);
    var style = new LayoutStyle {width = LayoutAxis.fixed(200.0), background = Color.rgba(0.0, 0.0, 0.0, 0.0)};
    var root = context.submit(new Keyed("transparent-field", new TextField("Text", null, style)),
      new LayoutFrame(280.0, 48.0));
    var computed = root.computedStyle;
    context.dispose();
    if (computed == null) return false;
    var background:Color = computed.getColor(haxeon.ui.style.StyleProperty.Background);
    var plain = new UiContext(null, fonts, theme);
    plain.diagnose(diagnostics);
    var unset = plain.submit(new TextField("Text"), new LayoutFrame(280.0, 48.0));
    var unsetStyle = unset.computedStyle;
    plain.dispose();
    if (unsetStyle == null) return false;
    var themed:Color = unsetStyle.getColor(haxeon.ui.style.StyleProperty.Background);
    return background != null && background.alpha == 0.0 && themed != null && themed.alpha == 1.0;
  }

  /** Retained readers are dirtied by the signals they read, without state revision snapshots. */
  static function signalsTrackOnlyReaders():Bool {
    var open = new Signal<Bool>(false);
    var other = new Signal<Int>(0);
    var openCapture = new Dependencies(true);
    var otherCapture = new Dependencies(true);
    ReactiveRuntime.withTracking(openCapture, () -> open.value);
    ReactiveRuntime.withTracking(otherCapture, () -> other.value);
    var openDependencies = new Dependencies();
    var otherDependencies = new Dependencies();
    openDependencies.replaceSlice(openCapture, 0);
    otherDependencies.replaceSlice(otherCapture, 0);
    if (!openDependencies.current() || !otherDependencies.current()) return false;
    open.update(true);
    if (openDependencies.current() || !otherDependencies.current()) return false;
    other.update(3);
    var failed = false;
    try ReactiveRuntime.withTracking(otherCapture, () -> other.update(4)) catch (_:Exception) failed = true;
    var fresh:Null<Signal<Int>> = null, freshSignalRejected = false, freshStateRejected = false;
    ReactiveRuntime.withTracking(openCapture, function():Void {
      var created = new Signal<Int>(1);
      fresh = created;
      try created.update(2) catch (_:Exception) freshSignalRejected = true;
    });
    var freshState = new Signal<Int>(0);
    try ReactiveRuntime.withTracking(openCapture,
      () -> freshState.update(1)) catch (_:Exception) freshStateRejected = true;
    return !otherDependencies.current() && failed
      && freshSignalRejected && freshStateRejected && fresh != null && fresh.value == 1 && freshState.value == 0;
  }

  /** Observable fields share one source while keeping independent reader versions and capture bits. */
  static function observableFieldsTrackIndependently():Bool {
    var source = new ObservableSource(5), firstValue = 1, secondValue = 2, firstRuns = 0, secondRuns = 0;
    var first = new Derived<Int>(() -> {
      firstRuns++;
      source.recordFieldRead(3);
      return firstValue;
    });
    var second = new Derived<Int>(() -> {
      secondRuns++;
      source.recordFieldRead(4);
      return secondValue;
    });
    if (first.value != 1 || second.value != 2 || firstRuns != 1 || secondRuns != 1) return false;
    firstValue = 5;
    source.invalidateField(3);
    if (!first.dirty || second.dirty || first.value != 5 || firstRuns != 2 || secondRuns != 1) return false;
    secondValue = 6;
    source.invalidateField(4);
    if (!second.dirty || first.dirty || second.value != 6 || firstRuns != 2 || secondRuns != 2) return false;
    var capture = new Dependencies(true);
    ReactiveRuntime.withTracking(capture, () -> {
      source.recordFieldRead(3);
      source.recordFieldRead(3);
      source.recordFieldRead(4);
    });
    var valid = capture.pendingCount() == 2 && capture.pendingFieldBitAt(0) == 3
      && capture.pendingFieldBitAt(1) == 4;
    first.dispose();
    second.dispose();
    return valid;
  }

  /** Derived values pull latest inputs once, suppress equal outputs, and effects coalesce writes. */
  static function reactiveValuesRecomputeWithoutGlitches():Bool {
    var source = new Signal<Int>(2);
    var derived = new Derived<Int>(() -> source.value * 3);
    var effectRuns = 0;
    var effect = new Effect(() -> {
      source.value;
      effectRuns++;
    });
    if (derived.value != 6 || effectRuns != 1) return false;
    source.update(4);
    source.update(5);
    if (derived.value != 15 || effectRuns != 1) return false;
    ReactiveRuntime.flushEffects();
    var ok = effectRuns == 2 && derived.value == 15;
    effect.dispose();
    derived.dispose();
    if (!ok) return false;

    var paritySource = new Signal<Int>(0), foldedRuns = 0, projectionRuns = 0, downstreamRuns = 0;
    var folded = new Derived<Int>(() -> {
      foldedRuns++;
      return paritySource.value & 1;
    });
    var projection = new Derived<String>(() -> {
      projectionRuns++;
      return folded.value == 0 ? "even" : "odd";
    });
    var downstream = new Effect(() -> {
      projection.value;
      downstreamRuns++;
    });
    paritySource.update(2);
    ReactiveRuntime.flushEffects();
    if (foldedRuns != 2 || projectionRuns != 1 || downstreamRuns != 1) return false;
    paritySource.update(3);
    ReactiveRuntime.flushEffects();
    if (foldedRuns != 3 || projectionRuns != 2 || downstreamRuns != 2 || projection.value != "odd") return false;
    downstream.dispose();
    projection.dispose();
    folded.dispose();

    var diamondSource = new Signal<Int>(1), leftRuns = 0, rightRuns = 0, sumRuns = 0, diamondEffects = 0;
    var left = new Derived<Int>(() -> {
      leftRuns++;
      return diamondSource.value + 1;
    });
    var right = new Derived<Int>(() -> {
      rightRuns++;
      return diamondSource.value * 2;
    });
    var sum = new Derived<Int>(() -> {
      sumRuns++;
      return left.value + right.value;
    });
    var diamondEffect = new Effect(() -> {
      sum.value;
      diamondEffects++;
    });
    diamondSource.update(4);
    ReactiveRuntime.flushEffects();
    var diamondOk = leftRuns == 2 && rightRuns == 2 && sumRuns == 2 && diamondEffects == 2 && sum.value == 13;
    diamondEffect.dispose();
    sum.dispose();
    right.dispose();
    left.dispose();
    return diamondOk;
  }

  /** Repeated routing queries in one event transaction share their change records. */
  static function interactionChangesReuseStorage():Bool {
    var store = new InteractionStateStore();
    var id = new NodeId(1);
    store.set(id, StyleState.Hovered);
    var first = store.changes();
    if (first.length != 1 || first[0].id != id.value
      || !first[0].before.isEmpty() || first[0].after != StyleState.Hovered
      || first != store.changes()) return false;
    store.acknowledge();
    if (store.changes().length != 0) return false;
    store.set(id, StyleState.Pressed);
    var next = store.changes();
    return next == first && next.length == 1
      && next[0].id == id.value && next[0].before == StyleState.Hovered && next[0].after == StyleState.Pressed;
  }

  static function checkNavigationThemeSwap(fonts:FontCollection):Void {
    var light = Theme.light();
    var dark = Theme.dark();
    var context = new UiContext(LayoutSession.create(), fonts, light);
    context.diagnose(diagnostics);
    var bar = new BottomBar([], "", _ -> {});
    var stack = new NavigationStack(new NavigationController({id: "home", build: _ -> bar}));
    for (theme in [light, dark, light]) {
      context.setTheme(theme);
      var root = context.submit(new KeyedRoot("navigation", () -> stack), new LayoutFrame(256, 192));
      var entry = root.children[0], barNode = entry.children[0];
      if (root.style.background != theme.tokens.surface
        || entry.style.background != theme.tokens.surface
        || barNode.style.background != theme.tokens.surfaceRaised
        || barNode.children[0].style.background != theme.tokens.border)
        throw new Exception("Navigation surfaces did not follow the active theme");
    }
    context.dispose();
  }

  /** Retained views compare this fingerprint, so a light-to-dark swap must never reuse one. */
  static function themeSwapChangesStyleRevision():Bool {
    var context = new BuildContext(new StateStore(), null, null, null, Theme.light());
    var light = context.styleRevision;
    if (context.styleRevision != light) return false;
    context.setTheme(Theme.dark());
    var dark = context.styleRevision;
    context.setTheme(Theme.light());
    var lightAgain = context.styleRevision;
    context.setStyleSheet(new StyleSheet("Replacement"));
    return light != dark && dark != lightAgain && light != lightAgain && context.styleRevision != lightAgain;
  }

  static function retainedStateUsageValid():Bool {
    var store = new StateStore();
    var id = new NodeId(90501);
    var disposals = 0;
    store.beginFrame();
    store.initialize(id, "editor");
    store.onUnmount(id, () -> disposals++);
    store.endFrame();
    store.beginFrame();
    var parentMarker = store.usageMarker();
    store.retain([haxeon.ui.core.NodeId.ResourceId.widget(id)]);
    var parentIds = store.usedIdsSince(parentMarker);
    store.endFrame();
    store.beginFrame();
    store.retain(parentIds);
    store.endFrame();
    var retained = parentIds.length == 1
      && parentIds[0] == haxeon.ui.core.NodeId.ResourceId.widget(id) && store.contains(id) && disposals == 0;
    store.beginFrame();
    store.endFrame();
    return retained && !store.contains(id) && disposals == 1;
  }

  static function hasState(node:RenderNode, state:AccessibilityState):Bool {
    var semantics = node.semantics;
    return semantics != null && semantics.states.contains(state);
  }

  static function tabStrip(root:RenderNode):RenderNode {
    var found:Null<RenderNode> = null;
    root.walk(node -> {
      if (node.children.length == 0
        || node.children[0].children.length == 0 || node.children[0].children[0].children.length == 0) return;
      var semantics = node.children[0].children[0].semantics;
      if (found == null && semantics != null && semantics.role == AccessibilityRole.Tab) found = node;
    });
    if (found == null) throw new Exception("Missing tab strip");
    return found;
  }

  static function tabHierarchyValid(fonts:FontCollection):Bool {
    var theme = haxeon.ui.theme.Theme.light();
    var context = new UiContext(null, fonts, theme);
    context.diagnose(diagnostics);
    var tabs = new Tabs([
      new TabItem("one", "One", new Text("First")),
      new TabItem("two", "Two", new Text("Second"))
    ],
      "one");
    var root = context.submit(tabs, new LayoutFrame(300.0, 120.0));
    var first = tabStrip(root).children[0];
    var second = tabStrip(root).children[1];
    var active = first.children[0].style.background;
    var inactive = second.children[0].style.background;
    var indicator = first.children[1].style.background;
    var tabHeight = theme.tokens.tabHeaderHeight.pixels(theme.tokens.rootFontSize, theme.tokens.rootFontSize);
    var result = active.red == theme.tokens.surface.red && active.green == theme.tokens.surface.green
      && inactive.alpha == 0.0 && indicator.red == theme.tokens.accent.red
      && indicator.green == theme.tokens.accent.green
      && first.children[1].style.positionY == tabHeight - 2.0
      && endsWithDivider(first, 3, theme) && endsWithDivider(second, 2, theme);
    var bounds = second.children[0].globalBounds();
    context.pointerDown(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
    context.pointerUp(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
    root = context.submit(tabs, new LayoutFrame(300.0, 120.0));
    first = tabStrip(root).children[0];
    second = tabStrip(root).children[1];
    result = result && endsWithDivider(first, 2, theme)
      && endsWithDivider(second, 3, theme) && second.children[1].style.background.red == theme.tokens.accent.red
      && second.children[1].style.background.green == theme.tokens.accent.green;
    context.dispose();
    return result;
  }

  /** Whether a tab's header has `parts` parts, the last of them the divider after it. */
  static function endsWithDivider(header:RenderNode, parts:Int, theme:Theme):Bool {
    if (header.children.length != parts) return false;
    var divider = header.children[parts - 1], border = theme.tokens.border, color = divider.style.background;
    return divider.style.width == LayoutAxis.fixed(1.0)
      && color.red == border.red && color.green == border.green && color.blue == border.blue;
  }

  static function contrastRatio(a:Color, b:Color):Float {
    var aLuminance = colorLuminance(a);
    var bLuminance = colorLuminance(b);
    return (aLuminance.max(bLuminance) + 0.05) / (aLuminance.min(bLuminance) + 0.05);
  }

  static function colorLuminance(color:Color):Float {
    return 0.2126 * linearChannel(color.red) + 0.7152 * linearChannel(color.green) + 0.0722
      * linearChannel(color.blue);
  }

  static function linearChannel(channel:Float):Float return channel <= 0.04045
    ? channel / 12.92 : ((channel + 0.055) / 1.055).pow(2.4);

  static function hostFrameLifecycleValid():Bool {
    var state = new UiHostFrameState(800, 600);
    if (state.canRender()) return false;
    state.setSurfaceAvailable(true);
    state.setScale(2);
    state.setZoom(1.25);
    if (state.layoutWidth != 640
      || state.layoutHeight != 480 || state.renderScale != 2.5 || state.scale != 2) return false;
    state.setZoom(1);
    if (!state.canRender() || state.nextDelta(10.0) != 0.0) return false;
    if (state.nextDelta(10.25) != 0.1) return false;
    state.setSurfaceAvailable(false);
    state.resize(1024, 768, 2048, 1536);
    if (state.canRender()) return false;
    state.setSurfaceAvailable(true);
    if (!state.canRender() || state.nextDelta(30.0) != 0.0) return false;
    state.resize(1024, 768, 0, 0);
    return !state.canRender();
  }

  /** A retained canvas keeps every rectangle its last paint drew, however many, so an identical repaint of a large
		paint records identical commands; it disposes only the rectangles a paint stopped drawing. */
  @:access(haxeon.canvas.Canvas) static function retainedRectanglesFollowThePaint():Bool {
    var canvas = new Canvas();
    canvas.retainRectangles = true;
    var color = Color.fromBytes(10, 20, 30);
    function paint(rects:Int):Void {
      canvas.reset();
      for (i in 0...rects) canvas.fillRect(new Rect(i, 0, 1, 1), color);
      canvas.fillRect(new Rect(0, 0, 1, 1), color);
    }
    function count(entries:Null<Map<haxeon.canvas.Canvas.PaintedRect, {path:Path, paint:Paint}>>):Int {
      var n = 0;
      if (entries != null) for (_ in entries) n++;
      return n;
    }
    paint(600);
    var painted = canvas.paintedRects;
    if (painted == null) return false;
    var first = new Map<haxeon.canvas.Canvas.PaintedRect, Path>();
    for (key => entry in painted) first.set(key, entry.path);
    paint(600);
    var reused = count(canvas.paintedRects) == 600;
    var repainted = canvas.paintedRects;
    if (repainted == null) return false;
    for (key => path in first) {
      var entry = repainted.get(key);
      if (entry == null || entry.path != path) reused = false;
    }
    paint(10);
    canvas.reset();
    var swept = count(canvas.retainedRects) == 10 && count(canvas.paintedRects) == 0;
    canvas.releaseRetained();
    return first.keys().hasNext() && reused && swept && count(canvas.retainedRects) == 0;
  }

  /**
	 * A fitted viewport follows its laid-out size without touching the camera, which navigation then takes over until the
	 * caller gives a different margin.
	 */
  @:access(haxeon.ui.widgets.GpuViewport) @:access(haxeon.ui.widgets.GpuViewportState)
  static function gpuViewportFitsToView():Bool {
    var ui = new UiContext(LayoutSession.create());
    var content = new SmokeViewportContent(640.0, 480.0);
    var camera = new ViewportCamera();
    var viewport = new GpuViewport(content, camera, fitMargin: 0.0);
    var state = viewport.createState(ui.buildContext);
    viewport.updateState(state);
    function paintAt(width:Float, height:Float):Void
      viewport.paint(state, new Canvas(), new ResolvedLayoutItem(1, 0, 0.0, 0.0, width, height,
        new Rect(0.0, 0.0, width, height), new Rect(0.0, 0.0, width, height), Transform2D.identity(), 0.0));
    paintAt(320.0, 180.0);
    if (viewport.view(state).zoom != 0.375 || camera.zoom != 1.0 || camera.revision != 1) return false;
    paintAt(640.0, 480.0);
    if (viewport.view(state).zoom != 1.0 || viewport.view(state).panX != 0.0) return false;
    paintAt(320.0, 180.0);
    viewport.takeCamera(state);
    if (viewport.view(state) != camera || camera.zoom != 0.375 || camera.panX != state.fitted.panX) return false;
    paintAt(640.0, 480.0);
    viewport.updateState(state);
    if (camera.zoom != 0.375 || viewport.view(state) != camera) return false;
    var refitted = new GpuViewport(content, camera, fitMargin: 8.0);
    refitted.updateState(state);
    var own = new GpuViewport(content);
    var ownState = own.createState(ui.buildContext);
    ui.dispose();
    return refitted.view(state) == state.fitted && own.cameraOf(ownState) == ownState.ownCamera;
  }

  /** A painter's list is kept across frames until a value it read as it painted changes. */
  @:access(haxeon.ui.core.UiContext) static function retainedPaintFollowsReads():Bool {
    var ui = new UiContext(LayoutSession.create());
    var tint = new Signal<Float>(0.2);
    var paints = 0;
    var frame = new LayoutFrame(64.0, 64.0);
    var view = new CanvasView((canvas, geometry) -> {
      paints++;
      canvas.fillRect(new Rect(0.0, 0.0, geometry.width, geometry.height), Color.rgba(tint.value, 0.2, 0.2, 1.0));
    });
    // A root kept across frames, as an app's is: a body that runs again registers its painters anew.
    var paintsAfter = () -> {
      ui.submit(new KeyedRoot("follows", () -> view), frame);
      ui.paintCustomNodes();
      return paints;
    };
    var result = paintsAfter() == 1 && paintsAfter() == 1;
    tint.value = 0.6;
    result = result && ui.isDirty() && paintsAfter() == 2 && paintsAfter() == 2;
    ui.dispose();
    return result;
  }

  static function hostFlagsRefineDiagnostics():Bool {
    var app = new HostDiagnostics();
    var plain = app.withArguments(["--app-flag", "--frame-gc=off", "--input-script=input.txt"]).unwrap();
    if (plain.capture != null || plain.frameCollection || plain.inputScriptPath != "input.txt"
      || !app.frameCollection || app.inputScriptPath != null) return false;
    var captured = app.withArguments(["--capture-seconds=2", "--capture=out", "--capture-allocations"]).unwrap();
    var capture = captured.capture;
    if (capture == null || capture.directory != "out" || !capture.trigger.match(After(2.0)) || !capture.allocations)
      return false;
    if (!app.withArguments(["--capture-seconds=2"]).match(Err(Requires("--capture-seconds", "--capture")))
      || !app.withArguments(["--capture-allocations"]).match(Err(Requires("--capture-allocations", "--capture")))
      || !app.withArguments(["--capture-seconds=soon", "--capture=out"])
      .match(Err(InvalidValue("--capture-seconds", "soon", _)))
      || !app.withArguments(["--frame-gc=maybe"]).match(Err(InvalidValue("--frame-gc", "maybe", _))))
      return false;
    // A flag refines the capture the application set, keeping what it does not name.
    var set = new Capture("app", Frames(5));
    app.capture = set;
    var refined = app.withArguments(["--capture-allocations"]).unwrap().capture;
    if (refined == null || refined.directory != "app" || !refined.trigger.match(Frames(5)) || !refined.allocations)
      return false;
    var redirected = app.withArguments(["--capture=elsewhere"]).unwrap().capture;
    return redirected != null && redirected.directory == "elsewhere" && redirected.trigger.match(Frames(5))
      && !redirected.allocations && app.capture == set;
  }

  /**
	 * A reveal of a row the same synchronization expands into view lands in one submit, although the last layout measured
	 * the tree collapsed, when its content fit the viewport.
	 */
  static function revealAfterExpansionValid(fonts:FontCollection):Bool {
    var built:Array<String> = [];
    var model = new RevealTreeModel(built);
    var controller = new ScrollController();
    var style = new LayoutStyle();
    style.width = LayoutAxis.fixed(256.0);
    style.height = LayoutAxis.fixed(120.0);
    var context = new UiContext(null, fonts);
    var expansion = new TreeController();
    var tree = new TreeView(model, style, controller, 120.0, treeController: expansion);
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    expansion.setExpanded("branch", true);
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    expansion.setExpanded("branch", false);
    context.submit(tree, new LayoutFrame(256.0, 120.0));
    if (controller.offsetY != 0.0) {
      context.dispose();
      return false;
    }
    built.truncate(0);
    context.submit(new TreeView(model, style, controller, 120.0, onStateReady: tree -> {
      tree.setExpanded("branch", true);
      tree.scrollIntoView("branch:child:30");
    }, treeController: expansion), new LayoutFrame(256.0, 120.0));
    var revealed = controller.offsetY > 0.0 && built.indexOf("branch:child:30") >= 0;
    context.dispose();
    return revealed;
  }

  static function detachedHostContextValid(fonts:FontCollection):Bool {
    var requests = 0;
    var counted = UiHostContext.detached(fonts, new EventPump(), () -> requests++);
    counted.requestFrame();
    counted.requestClose();
    var silent = UiHostContext.detached(fonts, new EventPump());
    silent.requestFrame();
    silent.zoom = 2.0;
    return requests == 1 && counted.fonts == fonts && silent.windowControls == null
      && silent.windowPlacement == null
      && silent.zoom == 2.0;
  }

  static function hostRuntimeLifecycleValid(fonts:FontCollection):Bool {
    var lifetime = testHostRuntime(fonts);
    if (!lifetime.isActive() || lifetime.state != UiHostLifecycle.Starting) return false;
    lifetime.transition(UiHostLifecycle.LoadingResources);
    lifetime.transition(UiHostLifecycle.Running);
    lifetime.transition(UiHostLifecycle.Running);
    if (!lifetime.isActive() || lifetime.state != UiHostLifecycle.Running) return false;
    lifetime.stop();
    lifetime.stop();
    if (lifetime.isActive() || lifetime.state != UiHostLifecycle.Stopping) return false;
    lifetime.dispose();
    if (lifetime.state != UiHostLifecycle.Stopped) return false;
    var rejected = false;
    try lifetime.transition(UiHostLifecycle.Running) catch (_:Exception) rejected = true;
    if (!rejected) return false;

    var failedRuntime = testHostRuntime(fonts);
    var factoryCalls = 0;
    failedRuntime.start(_ -> {
      factoryCalls++;
      throw new Exception("factory failure");
    });
    if (failedRuntime.state != UiHostLifecycle.Failed || failedRuntime.error == null
      || factoryCalls != 1) return false;
    var originalError:haxeon.ui.host.UiHostError = cast failedRuntime.error;
    if (originalError.stage != UiHostStage.ApplicationStart || originalError.previous == null
      || originalError.message != "factory failure") return false;
    var originalFailure = originalError.message;
    failedRuntime.start(_ -> {
      factoryCalls++;
      return new SmokeHostApplication(false);
    });
    var retainedError:haxeon.ui.host.UiHostError = cast failedRuntime.error;
    if (factoryCalls != 1 || retainedError.message != originalFailure
      || originalError.stackTrace.length == 0) return false;

    // An application that stops while it is made is disposed of at once, and its failure to dispose is kept.
    var stoppedRuntime = testHostRuntime(fonts);
    var stoppedApp = new SmokeHostApplication(true);
    stoppedRuntime.start(_ -> {
      stoppedRuntime.stop();
      return stoppedApp;
    });
    return stoppedRuntime.state == UiHostLifecycle.Stopping && stoppedApp.disposeCalls == 1
      && stoppedRuntime.cleanupErrors.length == 1 && !stoppedRuntime.isCallbackActive();
  }

  static function testHostRuntime(fonts:FontCollection):UiHostRuntime {
    var runtime:Null<UiHostRuntime> = null;
    var context = new UiHostContext(fonts, new EventPump(), () -> {
      var started = runtime;
      if (started != null) started.stop();
    }, () -> {});
    var created = new UiHostRuntime(context, WindowHandle.invalid(), SurfaceHandle.invalid(), 800, 600);
    runtime = created;
    return created;
  }

  static function decorationStyleContract():Int {
    var decorationsA = DecorationChain.of([
      new BackgroundDecoration(Color.rgba(0.1, 0.2, 0.3, 1.0)),
      new GradientDecoration(Color.rgba(0.0, 0.2, 0.8, 1.0), Color.rgba(0.2, 0.8, 0.4, 1.0)),
      new BorderDecoration(Color.rgba(0.8, 0.9, 1.0, 1.0), 2.0)
    ]);
    var decorationsB = DecorationChain.of([
      new BackgroundDecoration(Color.rgba(0.8, 0.2, 0.1, 1.0)),
      new GradientDecoration(Color.rgba(1.0, 0.2, 0.0, 1.0), Color.rgba(0.8, 0.1, 0.5, 1.0)),
      new BorderDecoration(Color.rgba(1.0, 0.8, 0.2, 1.0), 4.0)
    ]);
    if (decorationsA.decorations.length != 3
      || !decorationsA.isEqual(decorationsA.copy()) || decorationsA.isEqual(decorationsB)) return 260;
    var directMid:GradientDecoration = cast DecorationChain.interpolate(decorationsA, decorationsB,
      0.5).decorations[1];
    if (directMid == null
      || (directMid.start.red - 0.5).abs() > 0.00001
      || (directMid.end.green - 0.45).abs() > 0.00001) return 264;
    var customDecorationA = new Decoration();
    var customDecorationB = new Decoration();
    var customChainA = DecorationChain.of([customDecorationA]);
    var customChainB = DecorationChain.of([customDecorationB]);
    var customEarly = DecorationChain.interpolate(customChainA, customChainB, 0.25);
    var customLate = DecorationChain.interpolate(customChainA, customChainB, 0.75);
    if (!customChainA.isEqual(customChainA.copy()) || customChainA.isEqual(customChainB)
      || customEarly.decorations[0] != customDecorationA
      || customLate.decorations[0] != customDecorationB) return 265;
    var decorationSheet = new StyleSheet("DecorationSheet");
    decorationSheet.rule(StyleSelector.widget(TestStyles.PanelType), [StyleValue.decorations(decorationsA)]);
    decorationSheet.rule(StyleSelector.widget(TestStyles.PanelType).state(StyleState.Hovered),
      [StyleValue.decorations(decorationsB)]);
    var decorationResolver = new StyleResolver();
    var decorationTarget = new StyleTarget(TestStyles.PanelType, "decoration-id", null,
      haxeon.ui.style.StyleState.empty());
    var normalDecorated = decorationResolver.resolve(decorationTarget, null, null, decorationSheet);
    decorationTarget = new StyleTarget(TestStyles.PanelType, "decoration-id", null,
      StyleState.Hovered);
    var hoveredDecorated = decorationResolver.resolve(decorationTarget, null, null, decorationSheet);
    var decorationSource = hoveredDecorated.source(StyleProperty.Decorations);
    var normalDecorations = normalDecorated.getDecorations();
    var hoveredDecorations = hoveredDecorated.getDecorations();
    if (normalDecorations == null || !normalDecorations.isEqual(decorationsA)
      || hoveredDecorations == null || !hoveredDecorations.isEqual(decorationsB)
      || decorationSource == null || decorationSource.selector != "panel:hovered"
      || StyleDiff.compare(normalDecorated,
      hoveredDecorated).impact != StyleImpact.Paint) return 261;
    var decorationTransitionSheet = new StyleSheet("DecorationTransitionSheet");
    decorationTransitionSheet.rule(StyleSelector.widget(TestStyles.PanelType),
      [StyleValue.decorations(decorationsA)]);
    decorationTransitionSheet.rule(StyleSelector.widget(TestStyles.PanelType).state(StyleState.Hovered),
      [StyleValue.decorations(decorationsB)]);
    decorationTransitionSheet.transition(StyleProperty.Decorations, 0.1, Easing.Linear);
    var decorationScheduler = new AnimationScheduler();
    var decorationTransitionResolver = new StyleResolver(decorationScheduler);
    var decorationTransitionTarget = new StyleTarget(TestStyles.PanelType, "decoration-transition-id", null,
      haxeon.ui.style.StyleState.empty());
    decorationTransitionResolver.resolve(decorationTransitionTarget, null, null, decorationTransitionSheet);
    decorationTransitionTarget = new StyleTarget(TestStyles.PanelType, "decoration-transition-id", null,
      StyleState.Hovered);
    decorationTransitionResolver.resolve(decorationTransitionTarget, null, null, decorationTransitionSheet);
    if (decorationScheduler.activeCount != 1) return 262;
    decorationScheduler.advance(0.05);
    var midDecorated = decorationTransitionResolver.resolve(decorationTransitionTarget,
      null,
      null,
      decorationTransitionSheet);
    var midChain = midDecorated.getDecorations();
    if (midChain == null) return 263;
    var midGradient:GradientDecoration = cast midChain.decorations[1];
    if (midGradient == null || (midGradient.start.red - 0.5).abs() > 0.00001
      || (midGradient.end.green - 0.45).abs() > 0.00001) return 263;
    return 0;
  }

  @:access(haxeon.ui.host.UiOverlay)
  static function checkUiOverlay():Void {
    var fonts = FontCollection.create();
    defer fonts.dispose();
    fonts.addDefaultFonts();

    scoped var runtime = Runtime.start();
    var options = new WindowOptions(320, 192);
    options.title = "UI overlay smoke";
    var window = runtime.createWindow(options);
    // The overlay covers part of the window, and moves (`setBounds`): a surface filling the window sizes itself.
    var surfaceOptions = GpuSurfaceOptions.forGpu(320, 192);
    surfaceOptions.flags = surfaceOptions.flags.remove(SurfaceFlags.FillWindow);
    var surface = window.createSurface(surfaceOptions);
    var ready = false;
    surface.onReady(() -> ready = true);
    var deadline = Instant.now().after(5.0);
    while (!ready && Instant.now().isBefore(deadline))
      if (!runtime.events.poll()) runtime.events.wait(0.01);
    if (!ready) throw new Exception("UI overlay surface was not ready");
    checkPublishedCaret(surface);

    // A connected context reads the clipboard through its pump, so its text fields paste, and disconnecting ends
    // those reads. They go through this runtime's pump, which shuts down with it.
    {
      var connected = new UiContext(null, fonts);
      connected.diagnose(diagnostics);
      defer connected.dispose();
      var pasteWaits = () -> {
        var waiting = true;
        connected.clipboard.readText(_ -> waiting = false);
        return waiting;
      };
      if (pasteWaits()) throw new Exception("An unconnected context did not answer a clipboard read at once");
      var binding = UiSurfaceBinding.attach(connected, window, surface, runtime.events);
      if (!pasteWaits()) throw new Exception("A connected context did not read the clipboard through its pump");
      binding.dispose();
      if (pasteWaits()) throw new Exception("A disconnected context still read the clipboard");
    }

    var rejected = false;
    try UiOverlay.attach(window, surface, runtime.events, FloatMethods.NaN, fonts) catch (error:BindingError) {
      rejected = error.kind == BindingErrorKind.InvalidArgument && error.operation == "UiOverlay.attach";
    }
    if (!rejected) throw new Exception("UiOverlay did not reject an invalid logical width");

    var overlay = UiOverlay.attach(window, surface, runtime.events, 320, fonts);
    defer overlay.dispose();
    var context = overlay.context;
    if (context == null) throw new Exception("The overlay did not create its context");
    var view = new OverlaySmokeView();
    // Frames are drawn as the surface delivers them, as an app draws: a surface has a drawable only for a frame it
    // delivers (macOS has none outside one), and the frame brings its framebuffer's size.
    var frames = new OverlayFrames();
    // What a stalled frame is reported with: what the surface did around it.
    scoped var completions = surface.onFrameComplete((_, result) -> {
      frames.completed++;
      switch result {
        case Err(error): frames.lastFailure = '$error';
        case Ok(_):
      }
    });
    scoped var lost = surface.onLost(() -> frames.lost = true);
    scoped var subscription = surface.onFrame((width, height) -> {
      frames.width = width;
      frames.count++;
      try {
        var frame = surface.acquireFrame();
        defer frame.cancel();
        scoped var step = overlay.frameStep(view, frame,
          new FrameTick(PlatformClock.now(), width, height, 0.016));
      } catch (error:Exception) {
        frames.error = error;
      }
      frames.delivered = true;
    });
    drawOverlayFrame(surface, runtime.events, frames, "the first frame");
    var builds = view.builds;
    drawOverlayFrame(surface, runtime.events, frames, "a clean frame");
    if (builds == 0 || view.builds != builds) throw new Exception("The overlay rebuilt a clean view");

    overlay.invalidate();
    drawOverlayFrame(surface, runtime.events, frames, "an invalidated frame");
    if (view.builds <= builds) throw new Exception("Overlay invalidation did not rebuild the view");
    builds = view.builds;
    context.setStyleSheet(new StyleSheet("overlay-smoke"));
    drawOverlayFrame(surface, runtime.events, frames, "a restyled frame");
    if (view.builds <= builds) throw new Exception("A dirty UI context did not rebuild the overlay");
    builds = view.builds;

    var initialWidth = frames.width;
    surface.setBounds(0, 0, 288, 160);
    deadline = Instant.now().after(5.0);
    drawOverlayFrame(surface, runtime.events, frames, "a resized frame");
    while (frames.width == initialWidth && Instant.now().isBefore(deadline))
      drawOverlayFrame(surface, runtime.events, frames, "a resized frame");
    if (frames.width == initialWidth) throw new Exception("UI overlay surface did not resize");
    if (view.builds <= builds) throw new Exception("Resizing did not rebuild the overlay");

    if (context.onAnimationFrameRequested == null)
      throw new Exception("The overlay did not connect frame requests");
    overlay.dispose();
    if (context.onAnimationFrameRequested != null)
      throw new Exception("Overlay disposal left a frame request connected");
    if (!fonts.isDisposed()) throw new Exception("Overlay disposal did not release the supplied fonts");
  }

  /** A control that is not a TextField publishes its caret through the bridge's cache, and only as the bridge's owner. */
  @:access(haxeon.ui.core.TextInputBridge)
  static function checkPublishedCaret(surface:Surface):Void {
    var bridge = new haxeon.ui.core.TextInputBridge();
    defer bridge.dispose();
    bridge.attach(surface);
    var owner = new NodeId(90601), other = new NodeId(90602);
    bridge.activate(owner);
    bridge.publishCaret(other, new Rect(10, 20, 1, 16));
    if (bridge.published != null)
      throw new Exception("A control that does not own the text input published its caret");
    bridge.publishCaret(owner, new Rect(10, 20, 1, 16));
    // A surface without platform text input publishes nothing.
    if (bridge.platformChecked && !bridge.platformSupported) return;
    var published = bridge.published;
    if (published == null || published.text != "" || published.documentLength != 0 || published.cursorX != 10
      || published.cursorY != 20 || published.cursorHeight != 16)
      throw new Exception("The owner's caret was not published as an empty document");
    // Non-finite cursor coordinates are ignored so NaN never causes repeated native updates.
    bridge.publishCaret(owner, new Rect(Math.NaN, 20, 1, 16));
    if (bridge.published == null || bridge.published.cursorX != 10)
      throw new Exception("A NaN caret overwrote the published caret");
    bridge.publishCaret(owner, new Rect(10, 20, 1, 16), nativekit.ffi.NativeKitTypes.TextInputType.Text,
      nativekit.ffi.NativeKitTypes.TextInputFlags.Multiline);
    if (bridge.published == null
      || bridge.published.flags.rawValue != nativekit.ffi.NativeKitTypes.TextInputFlags.Multiline.rawValue)
      throw new Exception("publishCaret did not forward optional TextInputFlags");
    bridge.deactivate(owner);
    if (bridge.published != null) throw new Exception("Deactivating the text input kept the published caret");
  }

  /**
	 * Requests a frame of `surface` and runs `events` until its callback has drawn it, rethrowing what drawing threw. A
	 * frame that never comes is reported with `step` and what the surface did before it.
	 */
  static function drawOverlayFrame(surface:Surface, events:EventPump, frames:OverlayFrames, step:String):Void {
    frames.delivered = false;
    surface.requestFrame();
    var deadline = Instant.now().after(5.0);
    while (!frames.delivered && Instant.now().isBefore(deadline))
      if (!events.poll()) events.wait(0.01);
    if (frames.error != null) throw frames.error;
    if (!frames.delivered)
      throw new Exception('The UI overlay surface delivered no frame for $step: ${frames.count} delivered and ${frames.completed} '
        + 'completed before, last failure ${frames.lastFailure ?? "none"}, ${frames.lost ? "surface lost" : "surface not lost"}');
  }

  static function checkWindowChrome(context:UiContext):Bool {
    var runtime:Null<Runtime> = null;
    var attached = false;
    var result = false;
    try {
      var initOptions = new InitOptions();
      initOptions.set_api_version(NativeKit.nk_api_version());
      runtime = Runtime.startNative(initOptions);
      var windowOptions = new NativeWindowOptions();
      windowOptions.set_width(320);
      windowOptions.set_height(192);
      windowOptions.set_title("NativeKit UI chrome smoke");
      windowOptions.set_flags(WindowFlags.Hidden | WindowFlags.Borderless);
      windowOptions.set_owner(WindowHandle.invalid());
      windowOptions.set_kind(WindowKind.Normal);
      var window = runtime.createWindowNative(windowOptions);
      context.attachPlatformWindow(window.nativeHandle());
      attached = true;
      var root = context.submit(new Keyed("chrome", new WindowChrome(WindowDecorationRegionKind.Drag,
        new Row([new Keyed("client",
        new WindowChrome(WindowDecorationRegionKind.Client, new Text("Client")))]))),
        new LayoutFrame(320.0, 192.0));
      result = root.windowDecoration == WindowDecorationRegionKind.Drag
        && root.children.length == 1 && root.children[0].windowDecoration == WindowDecorationRegionKind.Client
        && root.cursor == UiCursorShape.Arrow && root.children[0].cursor == UiCursorShape.Arrow
        && root.resolved != null && (cast root.resolved:ResolvedLayoutItem).width > 0.0
        && (cast root.resolved:ResolvedLayoutItem).height > 0.0;
      var diagonal = context.submit(new Keyed("chrome-diagonal",
        new WindowChrome(WindowDecorationRegionKind.ResizeNortheast, new Text("Resize"))),
        new LayoutFrame(320.0, 192.0));
      result = result && diagonal.cursor == UiCursorShape.NeswResize && diagonal.windowDecorationCursor == null;
      var custom = context.submit(new Keyed("chrome-custom",
        new WindowChrome(WindowDecorationRegionKind.Client,
        new Text("Custom"), UiCursorShape.Hand)),
        new LayoutFrame(320.0, 192.0));
      result = result && custom.cursor == UiCursorShape.Hand
        && custom.windowDecorationCursor == UiCursorShape.Hand;
    } catch (_:Exception) {}
    if (attached) {
      try {
        context.detachPlatformWindow();
      } catch (_:Exception) {}
    }
    if (runtime != null) {
      try {
        runtime.dispose();
      } catch (_:Exception) {}
    }
    return result;
  }

  static function checkSplitKeyboard(context:UiContext):Bool {
    var frame = new LayoutFrame(320.0, 192.0);
    var trailingExtent = 96.0;
    function trailingView():SplitView
      return new SplitView(new Text("Leading"), new Text("Trailing"),
        resizableSide: SplitSide.Trailing, extent: trailingExtent, minimumExtent: 64.0, maximumExtent: 144.0,
        onResize: next -> trailingExtent = next);
    var trailingRoot = context.submit(trailingView(), frame);
    var trailingDivider = trailingRoot.children[1];
    var trailingSemantics:Semantics = cast trailingDivider.semantics;
    if (trailingSemantics == null
      || !trailingDivider.focusable || !trailingSemantics.actions.contains(AccessibilityAction.Increment)
      || !trailingSemantics.actions.contains(AccessibilityAction.Decrement)
      || trailingSemantics.numericValue != 96.0) return false;
    if (!context.focusWidget(trailingDivider.id)) return false;
    context.key(UiEventKind.KeyDown, UiKey.Right);
    if (trailingExtent != 88.0) return false;
    context.key(UiEventKind.KeyDown, UiKey.Home);
    if (trailingExtent != 64.0) return false;
    context.key(UiEventKind.KeyDown, UiKey.End);
    if (trailingExtent != 144.0) return false;
    trailingRoot = context.submit(trailingView(), frame);
    if (!context.accessibilityAction(trailingRoot.children[1].id.value,
      AccessibilityRequestAction.Decrement, null, -1, -1, 2) || trailingExtent != 128.0) return false;

    var leadingResizes = 0;
    var leadingExpansions = 0;
    var leadingExtent = 96.0, leadingCollapsed = false;
    function leadingView():SplitView
      return new SplitView(new Text("Leading"), new Text("Trailing"),
        resizableSide: SplitSide.Leading, extent: leadingExtent, minimumExtent: 64.0, maximumExtent: 144.0,
        collapsed: leadingCollapsed, onResize: value -> {
          leadingResizes = value.toInt();
          leadingExtent = value;
        }, onCollapsedChanged: collapsed -> {
        leadingCollapsed = collapsed;
        if (!collapsed) leadingExpansions++;
      });
    var leadingSplit = leadingView();
    var leadingRoot = context.submit(leadingSplit, frame);
    if (leadingRoot.children.length != 3 || leadingRoot.children[0].style.width.sizing != LayoutSizing.Fixed
      || leadingRoot.children[2].style.width.sizing != LayoutSizing.Grow) return false;
    var leadingDivider = leadingRoot.children[1];
    var leadingSemantics:Semantics = cast leadingDivider.semantics;
    if (leadingSemantics == null
      || leadingSemantics.label != "Leading pane divider" || leadingSemantics.numericValue != 96.0) return false;
    var leadingGeometry:ResolvedLayoutItem = cast leadingDivider.resolved;
    var leadingX = leadingGeometry.x + leadingGeometry.width * 0.5;
    var leadingY = leadingGeometry.y + leadingGeometry.height * 0.5;
    context.pointerDown(leadingX, leadingY, 0);
    context.pointerMove(leadingX + 20.0, leadingY);
    context.pointerUp(leadingX + 20.0, leadingY, 0);
    if (leadingResizes != 116 || leadingExtent != 116.0) return false;
    leadingCollapsed = true;
    leadingSplit = leadingView();
    leadingRoot = context.submit(leadingSplit, frame);
    var collapsedLeadingGeometry:ResolvedLayoutItem = cast leadingRoot.children[0].resolved;
    if (leadingRoot.children[0].style.visible || collapsedLeadingGeometry.width != 0.0) return false;
    var collapsedDividerGeometry:ResolvedLayoutItem = cast leadingRoot.children[1].resolved;
    var collapsedX = collapsedDividerGeometry.x + collapsedDividerGeometry.width * 0.5;
    var collapsedY = collapsedDividerGeometry.y + collapsedDividerGeometry.height * 0.5;
    context.pointerDown(collapsedX, collapsedY, 0);
    context.pointerMove(collapsedX + 20.0, collapsedY);
    context.pointerUp(collapsedX + 20.0, collapsedY, 0);
    if (leadingExpansions != 1 || leadingCollapsed || leadingExtent != 84.0) return false;
    leadingSplit = leadingView();
    leadingRoot = context.submit(leadingSplit, frame);
    if (!context.focusWidget(leadingRoot.children[1].id)) return false;
    context.key(UiEventKind.KeyDown, UiKey.Right);
    if (leadingExtent != 92.0) return false;
    leadingRoot = context.submit(leadingView(), frame);
    if (!context.accessibilityAction(leadingRoot.children[1].id.value,
      AccessibilityRequestAction.Decrement, null, -1, -1, 2) || leadingExtent != 76.0) return false;
    return true;
  }

  static function frameMetricsValid(context:UiContext, requireCacheHit:Bool):Bool {
    var metrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (metrics == null || metrics.frameNumber <= 0 || metrics.nodeCount != 2
      || metrics.styleResolutions <= 0 || metrics.submitSeconds < 0.0 || metrics.totalSeconds < 0.0) return false;
    return !requireCacheHit || (metrics.styleCacheHits > 0 && metrics.styleCacheMisses == 0);
  }

  static function frameInvalidationValid(context:UiContext, requireChanged:Bool, requirePaint:Bool):Bool {
    var metrics:Null<UiFrameMetrics> = context.frameMetrics;
    if (metrics == null || metrics.styleChangedNodes < 0 || metrics.styleUnchangedNodes < 0
      || metrics.layoutInvalidatedNodes < 0 || metrics.textLayoutInvalidatedNodes < 0
      || metrics.paintInvalidatedNodes
      < 0 || metrics.compositeInvalidatedNodes < 0 || metrics.semanticsInvalidatedNodes < 0) return false;
    if (!requireChanged && metrics.styleChangedNodes != 0) return false;
    if (!requireChanged && metrics.styleInvalidationFlags != UiDirtyFlag.None) return false;
    if (requireChanged && metrics.styleChangedNodes <= 0) return false;
    if (requireChanged && !(metrics.styleInvalidationFlags).contains(UiDirtyFlag.NeedsStyle)) return false;
    if (requirePaint && !(metrics.styleInvalidationFlags).contains(UiDirtyFlag.NeedsPaint)) return false;
    return !requirePaint || metrics.paintInvalidatedNodes > 0;
  }

  static function coordinateMathValid():Bool {
    var local = new Point(23.0, 11.0);
    var transforms:Array<Transform2D> = [
      Transform2D.translation(40.0, 25.0),
      Transform2D.identity().scaled(1.5, 0.75).translated(12.0, -8.0),
      Transform2D.identity().rotated(0.37).translated(18.0, 9.0),
      Transform2D.identity().skewed(0.17, -0.11).translated(-6.0, 14.0)
    ];
    for (transform in transforms) {
      var item = new ResolvedLayoutItem(900,
        1,
        17.0,
        13.0,
        120.0,
        64.0,
        new Rect(-1000.0, -1000.0, 2000.0, 2000.0),
        new Rect(0.0, 0.0, 0.0, 0.0),
        transform,
        0.0);
      var global = item.localToViewport(local);
      var roundTrip = item.viewportToLocal(global);
      if (!near(roundTrip.x, local.x) || !near(roundTrip.y, local.y)
        || !item.hitTest(global.x, global.y)) return false;
    }

    var parent = Transform2D.translation(100.0, 40.0).rotated(0.23).scaled(1.2, 0.8);
    var child = Transform2D.translation(12.0, 7.0).skewed(0.09, -0.04);
    var world = parent.multiply(child);
    var worldPoint = world.transformPoint(local);
    var nestedRoundTrip = world.inverse().transformPoint(worldPoint);
    if (!near(nestedRoundTrip.x, local.x) || !near(nestedRoundTrip.y, local.y)) return false;

    var singular = Transform2D.scale(0.0, 1.0);
    if (singular.isInvertible() || singular.tryInverse() != null) return false;
    var singularItem = new ResolvedLayoutItem(901,
      1,
      0.0,
      0.0,
      20.0,
      20.0,
      new Rect(-100.0, -100.0, 200.0, 200.0),
      new Rect(0.0, 0.0, 0.0, 0.0),
      singular,
      0.0);
    return !singularItem.hitTest(0.0, 0.0) && nestedSceneSemanticsValid();
  }

  static function commandHistoryValid(uiContext:UiContext):Bool {
    var history = new EditHistory();
    var value = 0;
    var latest = 1;
    var first = new EditOperation("Move", () -> value = latest, () -> value = 0, "drag", next -> {
      latest = cast next.mergeData;
      return true;
    }, 1);
    if (!history.apply(first) || value != 1 || history.undoCount != 1) return false;
    var second = new EditOperation("Move", () -> value = 2, () -> value = 1, "drag", null, 2);
    if (!history.apply(second) || value != 2 || history.undoCount != 1) return false;
    if (!history.undo() || value != 0 || history.canUndo || !history.canRedo) return false;
    if (!history.redo() || value != 2 || !history.canUndo || history.canRedo) return false;

    history.clear();
    value = 0;
    var transaction = history.begin("Transform");
    transaction.apply(new EditOperation("Translate X", () -> value = 4, () -> value = 0));
    transaction.apply(new EditOperation("Translate Y", () -> value = 9, () -> value = 4));
    if (!transaction.commit()
      || value != 9 || history.undoCount != 1 || history.undoLabel() != "Transform") return false;
    if (!history.undo() || value != 0 || !history.redo() || value != 9) return false;
    history.clear();
    value = 0;
    var dragStart = history.begin("Drag", "drag-transaction");
    dragStart.apply(new EditOperation("Move", () -> value = 4, () -> value = 0));
    if (!dragStart.commit()) return false;
    var dragEnd = history.begin("Drag", "drag-transaction");
    dragEnd.apply(new EditOperation("Move", () -> value = 9, () -> value = 4));
    if (!dragEnd.commit() || history.undoCount != 1 || value != 9 || !history.undo() || value != 0) return false;

    var document = new EditorDocument("scene");
    var documentValue = 0;
    if (document.isDirty || !document.apply(new EditOperation("Set value",
      () -> documentValue = 7,
      () -> documentValue = 0)) || documentValue != 7 || !document.isDirty) return false;
    document.markSaved();
    if (document.isDirty || !document.undo() || documentValue != 0
      || !document.isDirty || !document.redo() || documentValue != 7 || document.isDirty) return false;

    var registry = new CommandRegistry();
    var globalRuns = 0;
    var scopedRuns = 0;
    var enabled = true;
    var checked = false;
    registry.register(new Command("save",
      "Save",
      () -> globalRuns++,
      new Shortcut(UiKey.S, UiModifier.Control),
      () -> enabled,
      () -> checked));
    if (!registry.dispatch(UiKey.S, UiModifier.Control) || globalRuns != 1) return false;
    var save = registry.get("save");
    if (save == null || !save.isEnabled() || save.isChecked()) return false;
    checked = true;
    if (!save.isChecked()) return false;
    registry.pushScope("viewport");
    registry.register(new Command("viewport.save", "Save viewport", () -> scopedRuns++,
      new Shortcut(UiKey.S, UiModifier.Control)),
      "viewport");
    if (!registry.dispatch(UiKey.S,
      UiModifier.Control) || scopedRuns != 1 || globalRuns != 1 || !registry.popScope("viewport")) return false;
    enabled = false;
    if (registry.dispatch(UiKey.S, UiModifier.Control)) return false;
    var paletteRuns = 0;
    var paletteCommand = new Command("palette",
      "Open palette",
      () -> paletteRuns++,
      new Shortcut(UiKey.K, UiModifier.Control));
    paletteCommand.addShortcut(new Shortcut(UiKey.P, UiModifier.Control));
    registry.register(paletteCommand);
    if (!registry.dispatch(UiKey.K, UiModifier.Control) || !registry.dispatch(UiKey.P,
      UiModifier.Control) || paletteRuns != 2 || registry.ids().length != 3) return false;

    var parameters = new CommandParameters();
    parameters.setString("property", "mass");
    var commandContext = new CommandContext(document, ["body-1"], "main-viewport", parameters, "property-editor");
    uiContext.setCommandContext(commandContext);
    if (uiContext.commandContext != commandContext
      || uiContext.buildContext.commandContext != commandContext) return false;
    var mass = 2.0;
    var massSettings = new PropertyDescriptorOptions {
      category = "Physics",
      minimum = 0.0,
      maximum = 100.0,
      step = 0.1,
      unit = "kg",
      defaultValue = PropertyValue.Float(2.0)
    };
    var massProperty = new PropertyDescriptor("mass",
      "Mass", PropertyType.Float, () -> PropertyValue.Float(mass), (_,
      value) -> {
        switch (value) {
          case PropertyValue.Float(next):
            mass = next;
          case PropertyValue.Int(next):
            mass = next;
          default:
            throw new Exception("Mass requires a numeric value");
        }
      }, massSettings);
    var mode = "solid";
    var modeSettings = new PropertyDescriptorOptions {
      category = "Display",
      options = [new PropertyOption("solid", "Solid"), new PropertyOption("wire", "Wire")]
    };
    var modeProperty = new PropertyDescriptor("mode",
      "Mode", PropertyType.Enum, () -> PropertyValue.Enum(mode), (_,
      value) -> {
        switch (value) {
          case PropertyValue.Enum(next):
            mode = next;
          default:
            throw new Exception("Mode requires an enum value");
        }
      }, modeSettings);
    if (modeProperty.validateValue(commandContext, PropertyValue.Enum("wire")) != null
      || modeProperty.validateValue(commandContext,
      PropertyValue.Enum("invalid")) == null) return false;
    var mixedProperty = new PropertyDescriptor("visible",
      "Visible", PropertyType.Bool, () -> PropertyValue.Mixed, (_,
      _) -> {}, null);
    var inspectorRoot = uiContext.submit(new PropertyEditor([massProperty, modeProperty, mixedProperty]),
      new LayoutFrame(480.0, 320.0));
    var inspector:Null<PropertyEditorState> = inspectorRoot == null ? null : uiContext.mountState(inspectorRoot.id,
      PropertyEditorState);
    if (inspectorRoot == null || inspector == null || inspectorRoot.children.length < 4
      || !PropertyValue.same(PropertyValue.Float(2.0),
      PropertyValue.Float(2.0))) return false;
    var sectionChanges = 0, composedState = new PropertyInspectorController();
    function composed(scrollable:Bool):PropertyInspector
      return new PropertyInspector([massProperty, modeProperty, mixedProperty], null, null,
        [
          new PropertyInspectorSection("physics", "Physics", [massProperty]),
          new PropertyInspectorSection("display", "Display", [modeProperty, mixedProperty])
        ], composedState, scrollable:, onSectionExpanded: (id, expanded) -> {
          if (id == "display" && !expanded) sectionChanges++;
        });
    var composedRoot = uiContext.submit(composed(true), new LayoutFrame(480.0, 320.0));
    if (composedRoot == null || composedRoot.semantics == null
      || composedRoot.semantics.label != "Inspector"
      || !composedState.isExpanded("display")) return false;
    var displayHeader:Null<RenderNode> = null;
    composedRoot.walk(node -> {
      if (node.semantics != null && node.semantics.label == "Display") displayHeader = node;
    });
    if (displayHeader == null || !uiContext.accessibilityAction(displayHeader.id.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1, 1)
      || sectionChanges != 1 || composedState.isExpanded("display")) return false;
    composedRoot = uiContext.submit(composed(true), new LayoutFrame(480.0, 320.0));
    if (composedState.isExpanded("display")) return false;
    // The caller's state outlives the mount: an inspector mounted again with it keeps the section the user closed.
    uiContext.submit(new Text("elsewhere"), new LayoutFrame(480.0, 320.0));
    composedRoot = uiContext.submit(composed(true), new LayoutFrame(480.0, 320.0));
    if (composedState.isExpanded("display")) return false;
    // A description that changes what it says wins over the user's toggle, and mounting it writes nothing a build reads.
    function described(open:Bool):PropertyInspector
      return new PropertyInspector([massProperty, modeProperty, mixedProperty], null, null,
        [
          new PropertyInspectorSection("physics", "Physics", [massProperty]),
          new PropertyInspectorSection("display", "Display", [modeProperty, mixedProperty], open)
        ], composedState);
    uiContext.submit(described(false), new LayoutFrame(480.0, 320.0));
    if (composedState.isExpanded("display")) return false;
    uiContext.submit(described(true), new LayoutFrame(480.0, 320.0));
    if (!composedState.isExpanded("display")) return false;
    composedRoot = uiContext.submit(composed(true), new LayoutFrame(480.0, 320.0));
    if (!composedState.isExpanded("display") || !composedState.setExpanded("display", false)) return false;
    composedRoot = uiContext.submit(composed(true), new LayoutFrame(480.0, 320.0));
    if (composedState.isExpanded("display")) return false;
    if (composedRoot == null || composedRoot.children.length == 0 || composedRoot.children[0].children.length == 0
      || composedRoot.children[0].children[0].children.length != 3) return false;
    composedRoot = uiContext.submit(composed(false), new LayoutFrame(480.0, 320.0));
    if (composedRoot.styleType != "column" || composedRoot.semantics == null || composedRoot.semantics.role
      != AccessibilityRole.Group || composedRoot.semantics.label != "Inspector") return false;
    var embeddedScrolls = 0;
    composedRoot.walk(node -> {
      if (node.styleType == "scroll-view") embeddedScrolls++;
    });
    if (embeddedScrolls != 0) return false;
    var appliedMass = inspector.applyValue(uiContext.buildContext, massProperty, PropertyValue.Float(4.0));
    if (!appliedMass || mass != 4.0 || !document.isDirty) return false;
    var invalidMass = inspector.applyValue(uiContext.buildContext, massProperty, PropertyValue.Float(101.0));
    if (invalidMass || mass != 4.0) return false;
    var undoneMass = document.undo();
    var massAfterUndo = mass;
    var cleanAfterUndo = !document.isDirty;
    var redoneMass = document.redo();
    if (!undoneMass
      || massAfterUndo != 2.0 || !cleanAfterUndo || !redoneMass || mass != 4.0 || !document.isDirty) return false;
    var bindingValue = 1;
    var bindingDocument = new EditorDocument("binding");
    var bindingDescriptor = new PropertyDescriptor("value",
      "Value", PropertyType.Int, () -> PropertyValue.Int(bindingValue), (_,
      value) -> {
        switch (value) {
          case PropertyValue.Int(next):
            bindingValue = next;
          default:
            throw new Exception("Binding value requires an integer");
        }
      });
    var binding = new PropertyBinding(bindingDescriptor, new CommandContext(bindingDocument));
    if (binding.read() == null || binding.validate(PropertyValue.Int(2)) != null) return false;
    switch (binding.apply(PropertyValue.Int(2), "binding-drag")) {
      case PropertyEditResult.Applied:
      default:
        return false;
    }
    switch (binding.apply(PropertyValue.Int(3), "binding-drag")) {
      case PropertyEditResult.Applied:
      default:
        return false;
    }
    if (bindingValue != 3 || bindingDocument.history.undoCount != 1
      || !bindingDocument.undo() || bindingValue != 1 || !bindingDocument.redo()
      || bindingValue != 3) return false;

    var camera = new ViewportCamera();
    var cameraAnchor = camera.viewportToWorld(40.0, 30.0);
    if (!camera.zoomAt(2.0, 40.0, 30.0) || !near(camera.viewportToWorld(40.0, 30.0).x, cameraAnchor.x)
      || !near(camera.viewportToWorld(40.0, 30.0).y,
      cameraAnchor.y)) return false;
    if (!camera.panByScreen(10.0, 6.0) || camera.revision < 3) return false;
    var plotModel = new PlotModel();
    var plotSeries = new PlotSeries("temperature", "Temperature", Color.rgba(0.9, 0.35, 0.2, 1.0));
    plotSeries.setPoints([new PlotPoint(0.0, 1.0), new PlotPoint(1.0, 2.0), new PlotPoint(2.0, 1.5)]);
    plotModel.addSeries(plotSeries);
    var plotRange = plotModel.range();
    if (plotRange == null || plotRange.minimumX != 0.0 || plotRange.maximumX != 2.0) return false;
    var plotRoot = uiContext.submit(new PlotView(plotModel), new LayoutFrame(320.0, 180.0));
    if (plotRoot == null || plotRoot.semantics == null || plotRoot.semantics.label != "Plot") return false;
    var viewportContent = new SmokeViewportContent(640.0, 480.0);
    var viewportCamera = new ViewportCamera();
    var viewport = new GpuViewport(viewportContent, viewportCamera);
    var viewportRoot = uiContext.submit(viewport, new LayoutFrame(320.0, 180.0));
    if (viewportRoot == null
      || viewportRoot.semantics == null || viewportRoot.semantics.label != "GPU viewport") return false;
    uiContext.pointerDown(40.0, 40.0, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 7);
    uiContext.pointerMove(55.0, 52.0, haxeon.ui.core.UiEvent.UiModifier.empty(), 7);
    uiContext.pointerUp(55.0, 52.0, 0, haxeon.ui.core.UiEvent.UiModifier.empty(), 7);
    if (viewportCamera.panX == 0.0 || viewportCamera.panY == 0.0) return false;

    var vector = new SmokeVector(1.0, 2.0, 3.0);
    var customRegistry = new PropertyEditorRegistry();
    customRegistry.register(new SmokeVectorExtension());
    var vectorProperty = new PropertyDescriptor("position", "Position", PropertyType.Custom("vec3"), () -> {
      return PropertyValue.Custom("vec3", vector);
    }, (_, value) -> {
      switch (value) {
        case PropertyValue.Custom("vec3", next):
          vector = cast next;
        default:
          throw new Exception("Position requires a vec3 value");
      }
    });
    var customRoot = uiContext.submit(new PropertyEditor([vectorProperty], null,
      customRegistry),
      new LayoutFrame(480.0, 120.0));
    var customInspector:Null<PropertyEditorState> = customRoot == null ? null : uiContext.mountState(customRoot.id,
      PropertyEditorState);
    var customPresentationValid = customInspector != null && customRegistry.display(PropertyValue.Custom("vec3",
      vector)) == "1, 2, 3" && customRegistry.editableText(PropertyValue.Custom("vec3",
      vector)) == "1,2,3";
    if (customInspector == null || !customPresentationValid) return false;
    var parsedVector = customRegistry.parse(PropertyType.Custom("vec3"), "7,8,9");
    if (parsedVector == null || !customRegistry.same(parsedVector,
      PropertyValue.Custom("vec3", new SmokeVector(7.0, 8.0, 9.0)))) return false;
    var nextVector = new SmokeVector(4.0, 5.0, 6.0);
    var appliedVector = customInspector.applyValue(uiContext.buildContext,
      vectorProperty,
      PropertyValue.Custom("vec3", nextVector));
    if (!appliedVector || vector != nextVector) return false;
    var undoneVector = document.undo();
    var undoRestoredVector = vector.x == 1.0 && vector.y == 2.0 && vector.z == 3.0;
    var redoneVector = document.redo();
    var redoRestoredVector = vector.x == 4.0 && vector.y == 5.0 && vector.z == 6.0;
    if (!undoneVector || !undoRestoredVector || !redoneVector || !redoRestoredVector) return false;
    if (vectorProperty.validateValue(commandContext, PropertyValue.Custom("other", nextVector)) == null || vector
      != nextVector || !document.undo() || vector.x != 1.0 || vector.y != 2.0 || vector.z != 3.0) return false;
    var contextualRuns = 0;
    var contextualRegistry = new CommandRegistry();
    contextualRegistry.register(Command.contextual("property.reset", "Reset property", context -> {
      if (context.document != document || !context.hasSelected("body-1")
        || context.parameters.getString("property") != "mass")
        return CommandResult.rejected("Wrong command context");
      contextualRuns++;
      return CommandResult.executed();
    }, new Shortcut(UiKey.R, UiModifier.Control), context -> {
      return context.document == document && context.hasSelection;
    }));
    var contextualResult = contextualRegistry.dispatchContext(UiKey.R, UiModifier.Control, commandContext);
    if (!contextualResult.succeeded || contextualRuns != 1) return false;
    var wrongContextResult = contextualRegistry.executeContext("property.reset",
      new CommandContext(null, ["other"], "other-viewport"));
    if (wrongContextResult.succeeded || wrongContextResult.status == null) return false;

    var documentHistory = new CommandRegistry();
    documentHistory.installDocumentHistoryCommands(document);
    var undoResult = documentHistory.dispatchContext(UiKey.Z, UiModifier.Control, commandContext);
    if (!undoResult.succeeded || mass != 2.0 || document.isDirty) return false;
    var redoResult = documentHistory.dispatchContext(UiKey.Y, UiModifier.Control, commandContext);
    if (!redoResult.succeeded || mass != 4.0 || !document.isDirty) return false;

    var focus = new FocusManager();
    var routingRoot = new RenderNode(new NodeId(940));
    var routingTarget = new RenderNode(new NodeId(941));
    var broadClip = new Rect(-100.0, -100.0, 200.0, 200.0);
    routingRoot.resolved = new ResolvedLayoutItem(940,
      1,
      0.0,
      0.0,
      100.0,
      100.0,
      broadClip,
      new Rect(0.0, 0.0, 0.0, 0.0),
      Transform2D.identity(),
      0.0);
    routingTarget.resolved = new ResolvedLayoutItem(941,
      1,
      0.0,
      0.0,
      100.0,
      100.0,
      broadClip,
      new Rect(0.0, 0.0, 0.0, 0.0),
      Transform2D.identity(),
      0.0);
    routingTarget.focusable = true;
    routingRoot.add(routingTarget);
    focus.rebuild(routingRoot);
    if (!focus.focus(routingTarget.id)) return false;
    var routed = 0;
    var routingCommands = new CommandRegistry();
    routingCommands.register(Command.contextual("focus.command", "Focus command", context -> {
      if (context.document != document) return CommandResult.rejected("Missing active document");
      routed++;
      return CommandResult.executed();
    }, new Shortcut(UiKey.K, UiModifier.Control)), "focused");
    var globalRouted = 0;
    routingCommands.register(new Command("global.command", "Global command", () -> {
      globalRouted++;
    }, new Shortcut(UiKey.K, UiModifier.Control)));
    routingRoot.commandScope = "focused";
    var dispatcher = new EventDispatcher(focus, new InteractionStateStore(), routingCommands, commandContext);
    dispatcher.setRoot(routingRoot);
    dispatcher.key(UiEventKind.KeyDown, UiKey.K, UiModifier.Control);
    if (routed != 1 || globalRouted != 0
      || dispatcher.lastCommandResult == null || !dispatcher.lastCommandResult.succeeded) return false;
    routingRoot.commandScope = null;
    dispatcher.key(UiEventKind.KeyDown, UiKey.K, UiModifier.Control);
    if (routed != 1 || globalRouted != 1) return false;

    var surfaceRegistry = new CommandRegistry();
    var surfaceRuns = 0;
    surfaceRegistry.register(new Command("surface.run", "Run simulation", () -> {
      surfaceRuns++;
    }, new Shortcut(UiKey.R, UiModifier.Control)));
    surfaceRegistry.register(new Command("surface.stop", "Stop simulation", () -> {}));
    var toolbar = new Toolbar(["surface.run"], surfaceRegistry);
    var toolbarRoot = uiContext.submit(toolbar, new LayoutFrame(480.0, 48.0));
    var commandButton:Null<RenderNode> = null;
    toolbarRoot.walk(node -> {
      if (commandButton == null && node.styleType == "button" && node.semantics != null
        && node.semantics.label == "Run simulation") commandButton = node;
    });
    if (commandButton == null
      || commandButton.semantics == null || commandButton.semantics.label != "Run simulation") return false;
    if (!uiContext.accessibilityAction(commandButton.id.value,
      haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate,
      null,
      -1,
      -1,
      1) || surfaceRuns != 1) return false;
    var commandMenu = new CommandMenu(["surface.run", "surface.stop"], 24.0, 24.0, surfaceRegistry,
      selectFirstOnOpen: true);
    var menuRoot = uiContext.submit(commandMenu, new LayoutFrame(480.0, 320.0));
    if (menuRoot == null
      || menuRoot.semantics == null || menuRoot.semantics.role != AccessibilityRole.Menu) return false;
    var firstItem:Null<RenderNode> = null;
    menuRoot.walk(node -> {
      if (node.semantics != null && node.semantics.label == "Run simulation"
        && node.semantics.role == AccessibilityRole.MenuItem) firstItem = node;
    });
    var firstItemNode = firstItem;
    var firstItemStyle = firstItemNode == null ? null : firstItemNode.computedStyle;
    if (firstItemNode == null || firstItemStyle == null || firstItemStyle.getColor(StyleProperty.Background).red
      != uiContext.buildContext.theme.tokens.surfaceHover.red) return false;
    var settledMenu = uiContext.submit(commandMenu, new LayoutFrame(480.0, 320.0));
    var settledFirst:Null<RenderNode> = settledMenu.find(firstItemNode.id);
    var settledStyle = settledFirst == null ? null : settledFirst.computedStyle;
    if (settledStyle == null || settledStyle.getColor(StyleProperty.Background).red
      != firstItemStyle.getColor(StyleProperty.Background).red) return false;
    var sceneNudges = 0;
    uiContext.commands.register(new Command("scene.nudge", "Nudge scene", () -> {
      sceneNudges++;
    }, new Shortcut(UiKey.Down)));
    uiContext.key(UiEventKind.KeyDown, UiKey.Down);
    var focused = uiContext.focus.focusedNode();
    if (sceneNudges != 0
      || focused == null || focused.semantics == null
      || focused.semantics.label != "Stop simulation") return false;
    var palette = new CommandPalette(surfaceRegistry, null, 40.0, 40.0);
    var paletteRoot = uiContext.submit(palette, new LayoutFrame(640.0, 480.0));
    if (paletteRoot == null
      || paletteRoot.semantics == null || paletteRoot.semantics.label != "Command palette") return false;
    var resultRows = 0;
    var nestedButtons = 0;
    paletteRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem) {
        resultRows++;
        if (node.semantics.label == null || node.semantics.label.length == 0) nestedButtons++;
      }
      if (node.styleType == "button") nestedButtons++;
    });
    if (resultRows != 2 || nestedButtons != 0) return false;
    var centeredPalette = new CommandPalette(surfaceRegistry, centered: true);
    var centeredRoot = uiContext.submit(centeredPalette, new LayoutFrame(480.0, 360.0));
    var centeredPanel = centeredRoot.children[1];
    var centeredGeometry = centeredPanel.resolved;
    if (centeredRoot.children[0].style.zIndex != 1000 || centeredPanel.style.zIndex != 1001
      || centeredGeometry == null || centeredGeometry.x < 7.0
      || centeredGeometry.x + centeredGeometry.width > 473.0
      || centeredGeometry.y < 7.0 || centeredGeometry.y + centeredGeometry.height > 353.0) return false;
    var centeredSearch:Null<RenderNode> = null;
    centeredRoot.walk(node -> {
      if (node.semantics != null
        && node.semantics.label == "Search commands" && node.styleType == "text-field") centeredSearch = node;
    });
    if (centeredSearch == null) return false;
    var localCaretLayer = false;
    centeredSearch.walk(node -> {
      if (node.visualKind == LayoutVisualKind.Custom
        && node.style.zIndex == 2) localCaretLayer = true;
    });
    if (!localCaretLayer) return false;
    uiContext.key(UiEventKind.KeyDown, UiKey.Down);
    uiContext.key(UiEventKind.KeyDown, UiKey.R, UiModifier.Control);
    if (sceneNudges != 0 || surfaceRuns != 1) return false;
    uiContext.key(UiEventKind.KeyDown, UiKey.Up);
    uiContext.key(UiEventKind.KeyDown, UiKey.Enter);
    if (surfaceRuns != 2) return false;
    var disabledRuns = 0;
    surfaceRegistry.register(new Command("surface.disabled", "Unavailable", () -> {
      disabledRuns++;
    }, null, () -> false));
    var disabledPalette = new CommandPalette(surfaceRegistry, null, 0.0, 0.0, "Unavailable");
    var disabledRoot = uiContext.submit(disabledPalette, new LayoutFrame(480.0, 360.0));
    var disabledRow:Null<RenderNode> = null;
    disabledRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem) disabledRow = node;
    });
    if (disabledRow == null) return false;
    var disabledSemantics:Semantics = cast disabledRow.semantics;
    if (disabledSemantics.label != "Unavailable"
      || !disabledSemantics.states.contains(AccessibilityState.Disabled) || disabledRow.focusable) return false;
    uiContext.key(UiEventKind.KeyDown, UiKey.Enter);
    if (disabledRuns != 0) return false;
    var pointerResults = 0, pointerDismissals = 0;
    var pointerPalette = new CommandPalette(surfaceRegistry,
      null,
      0,
      0,
      "",
      () -> pointerDismissals++,
      _ -> pointerResults++);
    var pointerFrame = new LayoutFrame(640, 480);
    var pointerRoot = uiContext.submit(pointerPalette, pointerFrame);
    var runRow:Null<RenderNode> = null;
    pointerRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem
        && node.semantics.label == "Run simulation") runRow = node;
    });
    if (runRow == null) return false;
    var rowBounds = runRow.globalBounds();
    uiContext.pointerDown(rowBounds.x + 20, rowBounds.y + 18, 1);
    uiContext.pointerUp(rowBounds.x + 20, rowBounds.y + 18, 1);
    if (surfaceRuns != 2 || pointerResults != 0) return false;
    uiContext.pointerDown(rowBounds.x + 20, rowBounds.y + 18, 0);
    uiContext.submit(pointerPalette, pointerFrame);
    uiContext.pointerUp(rowBounds.x + 20, rowBounds.y + 18, 0);
    if (surfaceRuns != 3 || pointerResults != 1
      || pointerDismissals != 1)
      throw new Exception("A palette row primary click must execute exactly once and dismiss the palette");
    return true;
  }

  static function transientWidgetLifetimeValid(context:UiContext):Bool {
    var frame = new LayoutFrame(240, 80);
    context.submit(new Text("lifetime baseline"), frame);
    // The key caches are pruned as they grow (`BuildContext.pruneKeyCaches`): what was mounted before, and what the
    // transient widgets leave, all goes when they are, so both counts are taken from pruned caches.
    context.buildContext.pruneKeyCaches(@:privateAccess context.submitted.nodesById, true);
    var before = context.buildContext.stateStore.diagnosticCounts();
    var beforeKeys = context.buildContext.diagnosticKeyCounts();
    for (index in 0...40) {
      var content = new LayoutStyle();
      content.height = LayoutAxis.fixed(500);
      var label = haxeon.ui.widgets.text.MiddleEllipsisText("A long transient label");
      var children:Array<Keyed> = [new Keyed("label", label)];
      var scroll = new ScrollView(new Column(children, content));
      context.submit(scroll, frame);
      context.submit(new Text("lifetime baseline"), frame);
    }
    context.buildContext.pruneKeyCaches(@:privateAccess context.submitted.nodesById, true);
    var after = context.buildContext.stateStore.diagnosticCounts();
    var afterKeys = context.buildContext.diagnosticKeyCounts();
    return after.values == before.values && after.resources == before.resources
      && after.paths == before.paths && afterKeys.ids == beforeKeys.ids && afterKeys.paths == beforeKeys.paths;
  }

  static function externalScrollbarValid(context:UiContext):Bool {
    var controller = new ScrollController();
    var view = new ExternalScrollbarSmoke(controller);
    var frame = new LayoutFrame(240, 80);
    frame.deltaSeconds = 0;
    var root = context.submit(view, frame);
    var track = root.children[0], viewport = root.children[1], fixed = root.children[2];
    var bounds = track.globalBounds(), side = fixed.globalBounds();
    if (viewport.children.length != 1 || (bounds.x + bounds.width - 238).abs() > 0.01
      || bounds.x < side.x || (controller.viewportWidth - 160).abs() > 0.01) return false;
    context.pointerMove(bounds.x + bounds.width - 5, bounds.y + 40);
    context.scroll(bounds.x + bounds.width - 5, bounds.y + 40, 0, 20);
    if (controller.offsetY != 20) return false;
    root = context.submit(view, frame);
    track = root.children[0];
    var thumb = track.children[0];
    if (!context.focusWidget(thumb.id)) return false;
    context.key(UiEventKind.KeyDown, UiKey.PageDown);
    if (controller.offsetY <= 20) return false;
    frame.deltaSeconds = 0.3;
    root = context.submit(view, frame);
    track = root.children[0];
    thumb = track.children[0];
    var thumbBounds = thumb.globalBounds(), before = controller.offsetY;
    context.pointerDown(thumbBounds.x + 4, thumbBounds.y + thumbBounds.height / 2, 0);
    context.pointerMove(-20, thumbBounds.y + thumbBounds.height / 2 + 15);
    if (controller.offsetY <= before) return false;
    context.pointerUp(-20, thumbBounds.y + thumbBounds.height / 2 + 15, 0);
    frame.deltaSeconds = 0.8;
    root = context.submit(view, frame);
    var color = root.children[0].children[0].children[0].style.background;
    if (color == null || color.alpha != 0) return false;
    frame.deltaSeconds = 0;
    context.submit(new Text("external-unmounted"), frame);
    return context.animations.activeCount == 0;
  }

  static function scrollbarVisual(root:RenderNode):RenderNode {
    return root.children[1].children[0].children[0];
  }

  static function scrollbarAlpha(root:RenderNode):Float {
    var color = scrollbarVisual(root).style.background;
    return color == null ? -1.0 : color.alpha;
  }

  static function scrollbarCheck(value:Bool, message:String):Void {
    if (!value) throw new Exception("Scrollbar visibility: " + message);
  }

  static function scrollbarVisibilityValid(context:UiContext):Bool {
    var clock = new AnimationScheduler();
    var visibility = new haxeon.ui.widgets.scroll.ScrollbarVisibilityController();
    visibility.attach(clock);
    visibility.setAvailable(true);
    scrollbarCheck(visibility.opacity == 0, "new scrollbar is hidden");
    visibility.reveal();
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 1, "reveal schedules a fade");
    clock.advance(0.15);
    scrollbarCheck((visibility.opacity - 0.5).abs() < 0.001, "gradual fade-in");
    visibility.reveal();
    clock.advance(0.15);
    scrollbarCheck(visibility.opacity == 1, "repeated activity preserves fade progress");
    scrollbarCheck(!clock.needsFrame && (clock.waitSeconds() - 0.5).abs() < 0.001,
      "idle delay waits for a deadline instead of frames");
    clock.advance(0.01);
    scrollbarCheck((clock.waitSeconds() - 0.49).abs() < 0.001, "idle delay counts down");
    visibility.reveal();
    scrollbarCheck((clock.waitSeconds() - 0.5).abs() < 0.001, "activity restarts the idle delay");
    clock.advance(0.49);
    scrollbarCheck(visibility.opacity == 1, "idle delay follows completed fade-in");
    scrollbarCheck(!clock.needsFrame && clock.waitSeconds() > 0.0 && clock.waitSeconds() < 0.011,
      "idle delay ends at its deadline");
    clock.advance(0.11);
    scrollbarCheck((visibility.opacity - 0.5).abs() < 0.001, "gradual fade-out");
    clock.advance(0.11);
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 0, "idle animation stops");
    visibility.reveal();
    clock.advance(0.3);
    scrollbarCheck(!clock.needsFrame, "idle delay after a fade-in needs no frames");
    clock.advance(0.5);
    scrollbarCheck(clock.needsFrame && clock.waitSeconds() < 0.0, "fade-out needs frames");
    clock.advance(0.2);
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 0, "a late wake still fades out");

    visibility.setViewportHovered(true);
    clock.advance(0.15);
    visibility.setAvailable(true);
    scrollbarCheck((visibility.opacity - 0.5).abs() < 0.001, "layout does not interrupt the fade");
    clock.advance(0.15);
    clock.advance(2);
    scrollbarCheck(visibility.opacity == 1 && clock.activeCount == 0,
      "pane hover holds without continuous animation");
    visibility.setHovered(true);
    visibility.setViewportHovered(false);
    clock.advance(2);
    scrollbarCheck(visibility.opacity == 1, "external track hover holds visibility");
    visibility.setDragging(true);
    visibility.setHovered(false);
    clock.advance(2);
    scrollbarCheck(visibility.opacity == 1, "dragging holds visibility");
    visibility.setFocused(true);
    visibility.setDragging(false);
    clock.advance(2);
    scrollbarCheck(visibility.opacity == 1, "keyboard focus holds visibility");
    visibility.setFocused(false);
    clock.advance(0.1);
    var fading = visibility.opacity;
    visibility.setViewportHovered(true);
    scrollbarCheck(visibility.opacity == fading && fading > 0 && fading < 1,
      "re-entry reverses without an opacity jump");
    clock.advance(0.3);
    // Losing overflow changes the state, and what it shows, at once: the scrollbar is built again in the same frame.
    visibility.setAvailable(false);
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 0, "a lost overflow shows at once");
    clock.advance(0);
    scrollbarCheck(visibility.opacity == 0 && visibility.viewportHovered && clock.activeCount == 0,
      "overflow loss preserves pane hover");
    visibility.setAvailable(true);
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 1,
      "new overflow fades in under a stationary pointer");
    clock.advance(0.3);

    // The track hovered before its fade-in began, then the overflow lost: the hover the thumb's width shows is cleared,
    // and that is a change although the opacity stays 0.
    var styledClock = new AnimationScheduler();
    var styled = new haxeon.ui.widgets.scroll.ScrollbarVisibilityController();
    styled.attach(styledClock);
    styled.setAvailable(true);
    styled.setHovered(true);
    var styledChanges = styled.changes.value;
    styled.setAvailable(false);
    styledClock.advance(0);
    scrollbarCheck(styled.opacity == 0 && !styled.hovered && styled.changes.value > styledChanges,
      "a lost overflow shows the cleared track hover");
    styled.dispose();

    // The thumb losing focus while another scope builds (a rebuild moving focus away): writing the signal there would
    // invalidate that build, so it is written once that build is laid out (BuildContext.afterBuild), and is not lost.
    var inBuildClock = new AnimationScheduler(), afterBuild:Array<Void->Void> = [];
    var inBuild = new haxeon.ui.widgets.scroll.ScrollbarVisibilityController();
    inBuild.syncWithBuild(inBuildClock, new haxeon.ui.widgets.scroll.ScrollController(),
      haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Auto, false, false,
      callback -> afterBuild.push(callback));
    inBuild.setAvailable(true);
    inBuild.setFocused(true);
    inBuildClock.advance(1.0);
    var inBuildChanges = inBuild.changes.value;
    std.reactive.ReactiveRuntime.withTracking(new std.reactive.ReactiveDependencySet(true), () -> {
      inBuild.setFocused(false);
      return true;
    });
    scrollbarCheck(inBuild.changes.value == inBuildChanges && afterBuild.length == 1,
      "a change inside a build waits for the build to be laid out");
    for (callback in afterBuild)
      callback();
    scrollbarCheck(inBuild.changes.value > inBuildChanges, "a change inside a build shows once it is laid out");
    inBuild.dispose();

    visibility.configure(haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Auto, true);
    visibility.setViewportHovered(false);
    scrollbarCheck(visibility.opacity == 0, "reduced motion hides immediately on exit");
    visibility.setViewportHovered(true);
    scrollbarCheck(visibility.opacity == 1 && clock.activeCount == 0, "reduced motion reveals immediately");
    visibility.configure(haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Hidden, false);
    scrollbarCheck(visibility.opacity == 0 && clock.activeCount == 0, "hidden policy overrides hover");
    visibility.configure(haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Always, false);
    scrollbarCheck(visibility.opacity == 1 && clock.activeCount == 0, "always policy does not animate");
    visibility.setAvailable(false);
    scrollbarCheck(visibility.opacity == 0, "no scrollbar without overflow");
    visibility.setAvailable(true);
    scrollbarCheck(visibility.opacity == 1, "always policy restores on overflow");
    visibility.configure(haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Hidden, false);
    visibility.configure(haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Auto, false);
    scrollbarCheck(clock.activeCount == 1, "auto policy fades in while hovered");
    visibility.dispose();
    scrollbarCheck(clock.activeCount == 0, "unmount cancels animation");

    var coarseClock = new AnimationScheduler(), fineClock = new AnimationScheduler();
    var coarse = new haxeon.ui.widgets.scroll.ScrollbarVisibilityController();
    var fine = new haxeon.ui.widgets.scroll.ScrollbarVisibilityController();
    coarse.attach(coarseClock);
    fine.attach(fineClock);
    coarse.setAvailable(true);
    fine.setAvailable(true);
    coarse.reveal();
    fine.reveal();
    coarseClock.advance(0.9);
    for (_ in 0...9) fineClock.advance(0.1);
    scrollbarCheck((coarse.opacity - fine.opacity).abs() < 0.001, "frame-rate-independent phase timing");
    coarse.dispose();
    fine.dispose();

    var oldPolicy = context.buildContext.environment.scrollbarVisibility;
    context.buildContext.environment.scrollbarVisibility =
      haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Auto;
    context.pointerMove(-20, -20);
    var style = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(80)};
    var content = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(600)};
    var frame = new LayoutFrame(180, 80);
    frame.deltaSeconds = 0;
    var controller = new ScrollController();
    var view = new ScrollView(new Column([], content),
      style,
      ScrollAxis.Vertical,
      controller);
    var root = context.submit(view, frame);
    var restingAlpha = context.buildContext.theme.tokens.textSecondary.alpha * 0.4;
    var activeAlpha = context.buildContext.theme.tokens.textSecondary.alpha * 0.65;
    scrollbarCheck(scrollbarAlpha(root) == 0 && !root.children[1].children[0].hitTestSelf,
      "transparent thumb has no pointer target");
    context.pointerMove(20, 20);
    root = context.submit(view, frame);
    scrollbarCheck(scrollbarAlpha(root) == 0, "pane entry starts at zero opacity");
    frame.deltaSeconds = 0.15;
    root = context.submit(view, frame);
    scrollbarCheck(scrollbarAlpha(root) > 0 && scrollbarAlpha(root) < restingAlpha,
      "pane hover animates actual thumb paint: alpha=" + scrollbarAlpha(root) + " resting=" + restingAlpha);
    root = context.submit(view, frame);
    scrollbarCheck((scrollbarAlpha(root) - restingAlpha).abs() < 0.001
      && controller.offsetY == 0 && controller.viewportWidth == 180,
      "pane hover reveals without scrolling or reserving width");
    context.pointerMove(40, 40);
    frame.deltaSeconds = 1;
    root = context.submit(view, frame);
    scrollbarCheck((scrollbarAlpha(root) - restingAlpha).abs() < 0.001,
      "moving between descendants does not hide the scrollbar");
    var track:ResolvedLayoutItem = cast root.children[1].resolved;
    context.pointerMove(track.x + track.width - 5, track.y + 50);
    frame.deltaSeconds = 0;
    root = context.submit(view, frame);
    scrollbarCheck((scrollbarAlpha(root) - activeAlpha).abs() < 0.001, "track hover retains stronger styling");
    context.pointerMove(20, 20);
    frame.deltaSeconds = 1;
    root = context.submit(view, frame);
    scrollbarCheck((scrollbarAlpha(root) - restingAlpha).abs() < 0.001,
      "leaving the track inside the pane keeps it visible");
    context.pointerMove(220, 100);
    frame.deltaSeconds = 0.1;
    root = context.submit(view, frame);
    scrollbarCheck(scrollbarAlpha(root) > 0 && scrollbarAlpha(root) < restingAlpha,
      "pane exit fades out immediately");
    root = context.submit(view, frame);
    scrollbarCheck(scrollbarAlpha(root) == 0, "pane exit finishes hiding");

    context.scroll(20, 20, 0, 40);
    frame.deltaSeconds = 0.15;
    root = context.submit(view, frame);
    scrollbarCheck(controller.offsetY == 40 && scrollbarAlpha(root) > 0 && scrollbarAlpha(root) < restingAlpha,
      "scroll activity fades in without requiring pane hover");

    frame.deltaSeconds = 0;
    context.pointerMove(20, 20);
    root = context.submit(view, frame);
    content.height = LayoutAxis.fixed(20);
    view = new ScrollView(new Column([], content),
      style,
      ScrollAxis.Vertical,
      controller);
    root = context.submit(view, frame);
    // The scrollbar shows the overflow it lost at the next tick.
    root = context.submit(view, frame);
    var hiddenTrack = root.children[1].resolved;
    scrollbarCheck(hiddenTrack != null && !hiddenTrack.visible && context.animations.activeCount == 0,
      "no hover animation without overflow");
    content.height = LayoutAxis.fixed(600);
    view = new ScrollView(new Column([], content),
      style,
      ScrollAxis.Vertical,
      controller);
    root = context.submit(view, frame);
    frame.deltaSeconds = 0.15;
    root = context.submit(view, frame);
    scrollbarCheck(scrollbarAlpha(root) > 0 && scrollbarAlpha(root) < restingAlpha,
      "overflow restoration reveals under a stationary pointer");

    context.buildContext.environment.scrollbarVisibility =
      haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Hidden;
    frame.deltaSeconds = 0;
    root = context.submit(view, frame);
    scrollbarCheck(root.children.length == 1 && context.animations.activeCount == 0,
      "hidden policy removes track and animation");
    context.buildContext.environment.scrollbarVisibility =
      haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Always;
    root = context.submit(view, frame);
    root = context.submit(view, frame);
    scrollbarCheck((scrollbarAlpha(root) - restingAlpha).abs() < 0.001, "always policy paints immediately");
    context.submit(new Text("unmounted"), frame);
    context.buildContext.environment.scrollbarVisibility = oldPolicy;
    scrollbarCheck(context.animations.activeCount == 0, "view unmount cancels visibility animation");
    return true;
  }

  static function smoothScrollValid(context:UiContext):Bool {
    var motion = new ScrollController();
    motion.configureAnimation(true);
    motion.scrollBy(0, 100);
    motion.advance(1.0 / 60.0);
    if (motion.offsetY <= 40 || motion.offsetY >= 100) return false;
    for (_ in 0...7) motion.advance(1.0 / 60.0);
    if (motion.offsetY < 99) return false;
    motion.jumpTo(0, 0);
    motion.scrollBy(0, 100);
    motion.advance(1.0 / 60.0);
    var before = motion.offsetY;
    motion.scrollBy(0, -20);
    motion.advance(1.0 / 60.0);
    if (motion.offsetY >= before) return false;
    var slow = new ScrollController(), fast = new ScrollController();
    slow.configureAnimation(true);
    fast.configureAnimation(true);
    slow.scrollBy(1000, 1000);
    fast.scrollBy(1000, 1000);
    for (_ in 0...3) slow.advance(1.0 / 30.0);
    for (_ in 0...12) fast.advance(1.0 / 120.0);
    if ((slow.offsetY - fast.offsetY).abs() > 0.000001) return false;
    motion.jumpTo(0, 30);
    if (motion.advance(0.1) || motion.offsetY != 30) return false;
    motion.configureAnimation(true, 0);
    motion.scrollBy(0, 10);
    if (motion.offsetY != 40) return false;
    motion.configureAnimation(true);
    motion.scrollBy(0, 100);
    motion.configureAnimation(false);
    if (motion.offsetY != 140 || motion.advance(0.1)) return false;
    var style = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(100)};
    var content = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(1000)};
    var frame = new LayoutFrame(200, 100);
    frame.deltaSeconds = 0;
    context.events.cancelPointers();
    var mounted = new ScrollController();
    mounted.configureAnimation(true);
    context.submit(new Keyed("smooth-lifetime",
      new ScrollView(new Column([], content), style, ScrollAxis.Vertical,
      mounted)),
      frame);
    context.scroll(20, 20, 0, 100);
    if (mounted.offsetY != 0 || context.animations.activeCount != 2) return false;
    frame.deltaSeconds = 1.0 / 60.0;
    context.submit(new Keyed("smooth-lifetime",
      new ScrollView(new Column([], content), style, ScrollAxis.Vertical,
      mounted)),
      frame);
    if (mounted.offsetY <= 40 || mounted.offsetY >= 100) return false;
    // Keep the pointer outside while testing binding ownership; pane hover
    // legitimately schedules the replacement scrollbar's fade-in.
    context.pointerMove(-20, -20);
    var replacement = new ScrollController();
    replacement.configureAnimation(true);
    frame.deltaSeconds = 0;
    context.submit(new Keyed("smooth-lifetime",
      new ScrollView(new Column([], content), style, ScrollAxis.Vertical,
      replacement)),
      frame);
    if (context.animations.activeCount != 0) return false;
    replacement.scrollBy(0, 100);
    if (context.animations.activeCount != 2) return false;
    // Moving a supplied controller creates the new mount before retiring the old one.
    context.submit(new Keyed("smooth-moved", new ScrollView(new Column([], content), style, ScrollAxis.Vertical,
      replacement)),
      frame);
    if (context.animations.activeCount
      != 1) throw new Exception("old scroll mount detached replacement binding: animations="
      + context.animations.activeCount);
    context.animations.advance(1.0 / 60.0);
    if (replacement.offsetY <= 40) return false;
    context.submit(new Text("unmounted"), frame);
    return context.animations.activeCount == 0 && !replacement.advance(0.1);
  }

  static function sidebarValid(context:UiContext):Bool {
    var model = new haxeon.ui.sidebar.SidebarModel();
    var files = 0, search = 0;
    model.register("search", () -> {
      search++;
      return new Text("Search content");
    }, new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Search", 10, true));
    model.register("files", () -> {
      files++;
      return new Text("Files content");
    }, new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Files", 0, true));
    model.select("files");
    if (files != 0 || search != 0 || model.modes[0].id != "files") return false;
    var view = new haxeon.ui.sidebar.SidebarHost(model, id -> {
      model.select(id);
    });
    context.submit(view, new LayoutFrame(240, 240));
    if (files != 1 || search != 0) return false;
    model.select("search");
    context.submit(view, new LayoutFrame(320, 240));
    var filesMode = model.find("files");
    if (filesMode == null || files != 1 || search != 1 || model.width != 320) return false;
    model.setVisible(false);
    context.submit(view, new LayoutFrame(320, 240));
    if (files != 1 || search != 1) return false;
    var state = model.encode(), restored = new haxeon.ui.sidebar.SidebarModel();
    if (!restored.restore(state)) return false;
    restored.register("files",
      () -> new Text("Files"),
      new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Files"));
    restored.register("search",
      () -> new Text("Search"),
      new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Search"));
    var searchMode = restored.find("search");
    if (searchMode == null || restored.activeId != "search" || restored.visible
      || restored.width != 320) return false;
    var before = restored.encode();
    for (invalid in [
      "2|search|1|",
      "1|search|1|search,NaN,1",
      "1|search|1|search,320oops,1",
      "1|search|1|search,320,1;search,240,1"
    ]) if (restored.restore(invalid) || restored.encode() != before) return false;
    if (!restored.setModeVisible("search", false)) return false;
    var selected = restored.selected();
    if (selected == null || selected.id != "files") return false;
    var dock = new DockWorkspaceModel();
    dock.register(new DockPanelDescriptor("sidebar", "Sidebar"));
    dock.register(new DockPanelDescriptor("editor", "Editor"));
    dock.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal,
      0.25,
      DockNode.Panel("sidebar"),
      DockNode.Panel("editor")));
    if (!dock.setPanelWidth("sidebar", 320, 1000)) return false;
    switch dock.root {
      case Split(_, ratio, _, _):
        if (ratio != 0.32) return false;
      case _:
        return false;
    }
    if (!dock.setPanelWidth("editor", 500, 1000, 8)) return false;
    switch dock.root {
      case Split(_, ratio, _, _):
        if ((ratio - 0.492).abs() > 0.0001) return false;
      case _:
        return false;
    }
    dock.register(new DockPanelDescriptor("outer", "Outer"));
    dock.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal,
      0.6,
      DockNode.Split(DockSplitAxis.Horizontal, 0.2, DockNode.Panel("sidebar"), DockNode.Panel("editor")),
      DockNode.Panel("outer")));
    if (!dock.setPanelWidth("sidebar", 240, 1000, 8)) return false;
    switch dock.root {
      case Split(_, outerRatio, Split(_, innerRatio, _, _), _):
        if (outerRatio != 0.6 || (innerRatio - 0.4).abs() > 0.0001) return false;
      case _:
        return false;
    }
    if (!restored.unregister("search") || !restored.restore("1|future|1|future,360,1")) return false;
    restored.register("future",
      () -> new Text("Future"),
      new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Future"));
    var future = restored.selected();
    if (future == null || future.id != "future" || restored.width != 360) return false;
    trace("PASS: sidebar lazy providers, shared width, deferred registration and atomic persistence");
    return true;
  }

  /** Users reorder destinations; the order survives persistence, late registration and hiding. */
  static function sidebarOrder():Void {
    function make(names:Array<String>):haxeon.ui.sidebar.SidebarModel {
      var model = new haxeon.ui.sidebar.SidebarModel();
      var order = 0;
      for (name in names) model.register(name,
        () -> new Text(name),
        new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions(name, order++));
      return model;
    }
    function ids(model:haxeon.ui.sidebar.SidebarModel):String return [for (mode in model.modes) mode.id]
      .join(",");
    function require(value:Bool, message:String):Void if (!value) throw new Exception("sidebar order: " + message);
    var model = make(["files", "search", "scm", "agents"]);
    var changes = 0;
    model.onChange = () -> changes++;
    require(!model.customOrder && !model.moveMode("files", "search") && !model.moveMode("files", "files")
      && changes == 0,
      "a move to the same place changed the order");
    require(!model.moveMode("missing", null) && !model.moveMode("files", "missing"), "unknown ids moved");
    require(model.moveMode("agents", "files") && ids(model) == "agents,files,search,scm" && changes == 1
      && model.customOrder,
      "move before did not reorder");
    require(model.moveMode("files", null) && ids(model) == "agents,search,scm,files", "move to the end failed");
    var saved = model.encode();
    require(saved.startsWith("3|") && saved.endsWith("|agents,search,scm,files"),
      "order not encoded: " + saved);
    // Restoring before registration applies the order as destinations arrive; new ones keep their default slot.
    var restored = new haxeon.ui.sidebar.SidebarModel();
    require(restored.restore(saved), "saved order rejected");
    var order = 0;
    for (name in ["files", "search", "extra", "scm", "agents"]) restored.register(name,
      () -> new Text(name),
      new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions(name, order++));
    require(ids(restored) == "agents,search,extra,scm,files",
      "late registration ignored the saved order: " + ids(restored));
    require(restored.encode().endsWith("|agents,search,scm,files"),
      "untouched restore changed the saved order");
    // Restoring after registration reorders in place.
    var late = make(["files", "search", "scm", "agents"]);
    require(late.restore(saved) && ids(late) == "agents,search,scm,files",
      "restore after registration ignored the order");
    // A hidden destination keeps its place and returns to it.
    require(late.setModeVisible("search", false) && late.moveMode("files", "scm")
      && ids(late) == "agents,search,files,scm",
      "hidden destination lost its place");
    var hidden = make(["files", "search", "scm", "agents"]);
    var restoredHidden = hidden.restore(late.encode());
    var hiddenSearch = hidden.find("search");
    require(restoredHidden && hiddenSearch != null && !hiddenSearch.visible
      && ids(hidden) == "agents,search,files,scm",
      "hidden order did not round trip");
    require(hidden.setModeVisible("search", true) && ids(hidden) == "agents,search,files,scm",
      "re-added destination moved");
    // Unregistered destinations keep their saved place for later.
    require(hidden.unregister("agents") && hidden.moveMode("scm", "search")
      && hidden.encode().endsWith("|scm,search,files,agents"),
      "move dropped an unregistered destination from the order");
    // Version 2 layouts migrate to the default order.
    var legacy = make(["files", "search", "scm", "agents"]);
    var migrated = legacy.moveMode("agents", "files") && legacy.restore("2|search|1|300|search,0");
    var legacySearch = legacy.find("search");
    require(migrated && !legacy.customOrder && ids(legacy) == "files,search,scm,agents"
      && legacySearch != null && !legacySearch.visible && legacy.width == 300,
      "v2 layout did not migrate");
    var before = late.encode();
    for (invalid in [
      "3|files|1|240|",
      "3|files|1|240||files,files",
      "3|files|1|240||files,",
      "3|files|1|240||fi les",
      "3|files|1|240||files|x",
      "4|files|1|240||files"
    ]) require(!late.restore(invalid) && late.encode() == before && ids(late) == "agents,search,files,scm",
      "invalid order accepted: " + invalid);
    // Presets supply the default order; the user's order overrides them until reset.
    var preset = make(["files", "search", "scm", "agents"]);
    preset.setDefaultOrder(function(a:haxeon.ui.sidebar.SidebarModel.SidebarMode,
        b:haxeon.ui.sidebar.SidebarModel.SidebarMode):Int {
          var left = a.id == "agents" ? 0 : 1, right = b.id == "agents" ? 0 : 1;
          return left == right ? a.order - b.order : left - right;
        });
    require(ids(preset) == "agents,files,search,scm", "preset order not applied");
    require(preset.moveMode("scm", "agents") && ids(preset) == "scm,agents,files,search",
      "user move under a preset failed");
    preset.setDefaultOrder(null);
    require(ids(preset) == "scm,agents,files,search", "preset change overrode the user's order");
    require(preset.resetOrder() && ids(preset) == "files,search,scm,agents" && !preset.customOrder,
      "reset kept the user's order");
    trace("PASS: sidebar move, persisted order, late registration, hidden places, v2 migration and preset precedence");
  }

  /** A panel's state belongs to the panel, not to its place in the split tree: it survives its neighbour closing and
		the panel moving to another split, and goes when the panel closes. */
  static function dockPanelStateFollowsPanel(uiContext:UiContext):Bool {
    var created = 0, disposed = 0;
    var model = new DockWorkspaceModel();
    for (id in ["sidebar", "editor", "terminal"]) model.register(new DockPanelDescriptor(id, id));
    var editor = new DockPanelSmoke(() -> created++, () -> disposed++);
    var workspace = new DockWorkspace(model,
      [
        new DockPanelContent("sidebar", _ -> new Text("Sidebar")),
        new DockPanelContent("editor", _ -> editor),
        new DockPanelContent("terminal", _ -> new Text("Terminal"))
      ]);
    var submit = () -> uiContext.submit(workspace, new LayoutFrame(640.0, 480.0)) != null;
    model.setRoot(DockNode.Split(DockSplitAxis.Horizontal,
      0.25,
      DockNode.Panel("sidebar"),
      DockNode.Split(DockSplitAxis.Vertical, 0.7, DockNode.Panel("editor"), DockNode.Panel("terminal"))));
    if (!submit() || created != 1) return false;
    // The sidebar closes: the editor's split moves up to the root.
    model.setRoot(DockNode.Split(DockSplitAxis.Vertical, 0.7, DockNode.Panel("editor"),
      DockNode.Panel("terminal")));
    if (!submit() || created != 1 || disposed != 0) return false;
    // The editor moves to the other side of another split.
    model.setRoot(DockNode.Split(DockSplitAxis.Horizontal,
      0.3,
      DockNode.Panel("terminal"),
      DockNode.Split(DockSplitAxis.Vertical, 0.5, DockNode.Panel("sidebar"), DockNode.Panel("editor"))));
    if (!submit() || created != 1 || disposed != 0) return false;
    model.setRoot(DockNode.Split(DockSplitAxis.Horizontal, 0.3, DockNode.Panel("sidebar"),
      DockNode.Panel("terminal")));
    return submit() && created == 1 && disposed == 1;
  }

  /** Returning to a tab may reuse its old pane, including its updating callbacks and drop targets. */
  static function dockPaneVariantsValid(uiContext:UiContext):Bool return DockVariantRootMain.run(uiContext);

  static function dockWorkspaceValid(uiContext:UiContext):Bool {
    var hierarchyBuilds = 0;
    var viewportBuilds = 0;
    var viewportDockWidth = 0.0;
    var inspectorBuilds = 0;
    var consoleBuilds = 0;
    var model = new DockWorkspaceModel();
    model.register(new DockPanelDescriptor("hierarchy", "Hierarchy", false));
    model.register(new DockPanelDescriptor("viewport", "Viewport"));
    model.register(new DockPanelDescriptor("inspector", "Inspector"));
    model.register(new DockPanelDescriptor("console", "Console"));
    var panelContents = [new DockPanelContent("hierarchy", _ -> {
      hierarchyBuilds++;
      return new Text("Hierarchy");
    }), new DockPanelContent("viewport", _ -> {
      throw new Exception("Width-aware viewport builder was bypassed");
    }, (_, width) -> {
      viewportBuilds++;
      viewportDockWidth = width;
      return new Text("Viewport");
    }), new DockPanelContent("inspector", _ -> {
      inspectorBuilds++;
      return new Text("Inspector");
    }), new DockPanelContent("console", _ -> {
      consoleBuilds++;
      return new Text("Console");
    })];
    var defaultLayout = DockNode.Split(DockSplitAxis.Horizontal,
      0.3,
      DockNode.Panel("hierarchy"),
      DockNode.Tabs([
        "viewport",
        "inspector"
      ], "viewport"));
    model.setDefaultLayout(defaultLayout);
    var reorder = new DockWorkspaceModel();
    for (panelId in ["a", "b", "c"]) reorder.register(new DockPanelDescriptor(panelId, panelId, false));
    reorder.setDefaultLayout(DockNode.Tabs(["a", "b", "c"], "a"));
    if (!reorder.dock("a", "c", DockDropZone.TabAfter)) return failDock();
    switch (reorder.root) {
      case DockNode.Tabs(ids, active):
        if (ids.length != 3 || ids[0] != "b" || ids[1] != "c" || ids[2] != "a"
          || active != "a") return failDock();
      default:
        return failDock();
    }
    var singletonDock = new DockWorkspaceModel();
    var groupedDock = new DockWorkspaceModel();
    groupedDock.register(new DockPanelDescriptor("surface",
      "Surface",
      false,
      true,
      null,
      haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content,
      new haxeon.ui.docking.DockNode.DockPanelGrouping("surfaces", false)));
    groupedDock.register(new DockPanelDescriptor("tool-a",
      "Tool A",
      true,
      true,
      null,
      haxeon.ui.docking.DockNode.DockPanelHeaderMode.Dock,
      new haxeon.ui.docking.DockNode.DockPanelGrouping("tools")));
    groupedDock.register(new DockPanelDescriptor("tool-b",
      "Tool B",
      true,
      true,
      null,
      haxeon.ui.docking.DockNode.DockPanelHeaderMode.Dock,
      new haxeon.ui.docking.DockNode.DockPanelGrouping("tools")));
    groupedDock.setDefaultLayout(DockNode.Panel("surface"));
    if (groupedDock.canDock("tool-a", "surface", DockDropZone.Center) || groupedDock.dock("tool-a",
      "surface",
      DockDropZone.TabBefore) || !groupedDock.open("tool-a",
      "surface") || !groupedDock.open("tool-b",
      "surface")) return failDock();
    var groupedSnapshot = new haxeon.ui.docking.DockWorkspaceSnapshot(DockNode.Tabs(["surface", "tool-a", "tool-b"],
      "tool-b"),
      "tool-b");
    if (!groupedDock.restorePersisted(groupedSnapshot) || groupedDock.activePanelId != "tool-b") return failDock();
    switch groupedDock.root {
      case Split(Vertical, _, Panel("surface"), Tabs(ids, selected)):
        if (ids.length != 2 || ids[0] != "tool-a" || ids[1] != "tool-b"
          || selected != "tool-b") return failDock();
      default:
        return failDock();
    }
    var groupedJson = groupedDock.snapshotJson();
    if (!groupedDock.restoreJson(groupedJson) || groupedDock.snapshotJson() != groupedJson) return failDock();
    if (!groupedDock.canDock("tool-a", "surface", DockDropZone.Right) || !groupedDock.dock("tool-a",
      "surface",
      DockDropZone.Right)) return failDock();
    var contentHeaderDock = new DockWorkspaceModel();
    contentHeaderDock.register(new DockPanelDescriptor("content-header",
      "Content header",
      false,
      true,
      null,
      haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content));
    contentHeaderDock.register(new DockPanelDescriptor("tool-header", "Tool header"));
    contentHeaderDock.setDefaultLayout(DockNode.Panel("content-header"));
    var contentHeaderWorkspace = new DockWorkspace(contentHeaderDock);
    var contentHeaderRoot = uiContext.submit(contentHeaderWorkspace, new LayoutFrame(640.0, 480.0));
    var contentHeaderTabs = 0;
    if (contentHeaderRoot == null) return failDock();
    contentHeaderRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) contentHeaderTabs++;
    });
    if (contentHeaderTabs != 0) return failDock();
    if (!contentHeaderDock.dock("tool-header", "content-header", DockDropZone.Center)) return failDock();
    contentHeaderRoot = uiContext.submit(contentHeaderWorkspace, new LayoutFrame(640.0, 480.0));
    contentHeaderTabs = 0;
    if (contentHeaderRoot == null) return failDock();
    contentHeaderRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) contentHeaderTabs++;
    });
    if (contentHeaderTabs != 2) return failDock();
    if (!contentHeaderDock.close("tool-header")) return failDock();
    contentHeaderRoot = uiContext.submit(contentHeaderWorkspace, new LayoutFrame(640.0, 480.0));
    contentHeaderTabs = 0;
    if (contentHeaderRoot == null) return failDock();
    contentHeaderRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) contentHeaderTabs++;
    });
    if (contentHeaderTabs != 0) return failDock();
    for (panelId in ["single-source",
      "single-target"]) singletonDock.register(new DockPanelDescriptor(panelId, panelId));
    singletonDock.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal,
      0.5,
      DockNode.Panel("single-source"),
      DockNode.Panel("single-target")));
    var singletonWorkspace = new DockWorkspace(singletonDock);
    var singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    var singletonTabs:Array<RenderNode> = [];
    var singletonSourceTab:Null<RenderNode> = null;
    var singletonTargetTab:Null<RenderNode> = null;
    if (singletonRoot != null) singletonRoot.walk(node -> {
      if (node.styleType == "tabs") singletonTabs.push(node);
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) {
        if (node.semantics.label == "single-source") singletonSourceTab = node;
        if (node.semantics.label == "single-target") singletonTargetTab = node;
      }
    });
    var sourceTab = singletonSourceTab, targetTab = singletonTargetTab;
    if (singletonTabs.length != 2 || sourceTab == null || targetTab == null) return failDock();
    var singletonSourceId = sourceTab.id;
    var sourceBounds = sourceTab.globalBounds(), targetBounds = targetTab.globalBounds();
    var sourceX = sourceBounds.x + sourceBounds.width * 0.5;
    var sourceY = sourceBounds.y + sourceBounds.height * 0.5;
    var targetX = targetBounds.x + targetBounds.width * 0.5;
    var targetY = targetBounds.y + targetBounds.height * 0.5;
    var ownPaneBounds = singletonTabs[0].globalBounds();
    var ownPaneX = ownPaneBounds.x + ownPaneBounds.width * 0.5;
    var ownPaneY = ownPaneBounds.y + ownPaneBounds.height * 0.5;
    var tabPlatformCaptureStates:Array<Bool> = [];
    uiContext.setPointerCaptureHandler(captured -> tabPlatformCaptureStates.push(captured));
    uiContext.pointerDown(sourceX, sourceY, 0);
    if (tabPlatformCaptureStates.length != 0) return failDock();
    uiContext.pointerMove(ownPaneX, ownPaneY);
    if (dockInteraction(uiContext, singletonRoot).preview == null) return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    if (!uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    uiContext.pointerUp(ownPaneX, ownPaneY, 0);
    if (dockInteraction(uiContext, singletonRoot).preview != null
      || uiContext.events.hasPointerCapture(singletonSourceId)
      || tabPlatformCaptureStates.length != 0) return failDock();
    switch (singletonDock.root) {
      case DockNode.Split(_, _, DockNode.Panel("single-source"), DockNode.Panel("single-target")):
      default:
        return failDock();
    }
    uiContext.pointerDown(sourceX, sourceY, 0);
    if (!uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    uiContext.pointerMove(targetX, targetY);
    if (dockInteraction(uiContext, singletonRoot).preview == null) return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    if (!uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    uiContext.pointerUp(targetX, targetY, 0);
    if (dockInteraction(uiContext, singletonRoot).preview != null
      || uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    switch (singletonDock.root) {
      case DockNode.Tabs(ids, active):
        if (ids.length != 2 || !ids.contains("single-source")
          || !ids.contains("single-target") || active != "single-source") return failDock();
      default:
        return failDock();
    }
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    singletonTargetTab = null;
    if (singletonRoot != null) singletonRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab
        && node.semantics.label == "single-target") singletonTargetTab = node;
    });
    if (singletonTargetTab == null) return failDock();
    targetBounds = singletonTargetTab.globalBounds();
    uiContext.pointerDown(targetBounds.x + targetBounds.width * 0.5, targetBounds.y + targetBounds.height * 0.5, 0);
    uiContext.pointerUp(targetBounds.x + targetBounds.width * 0.5, targetBounds.y + targetBounds.height * 0.5, 0);
    if (singletonDock.activePanelId != "single-target") return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    singletonSourceTab = null;
    singletonTargetTab = null;
    if (singletonRoot != null) singletonRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) {
        if (node.semantics.label == "single-source") singletonSourceTab = node;
        if (node.semantics.label == "single-target") singletonTargetTab = node;
      }
    });
    sourceTab = singletonSourceTab;
    targetTab = singletonTargetTab;
    if (sourceTab == null || targetTab == null) return failDock();
    singletonSourceId = sourceTab.id;
    sourceBounds = sourceTab.globalBounds();
    targetBounds = targetTab.globalBounds();
    sourceX = sourceBounds.x + sourceBounds.width * 0.5;
    sourceY = sourceBounds.y + sourceBounds.height * 0.5;
    targetX = targetBounds.x + targetBounds.width * 0.5;
    targetY = targetBounds.y + targetBounds.height * 0.5;
    uiContext.pointerDown(sourceX, sourceY, 0);
    uiContext.pointerMove(targetX, targetY);
    if (dockInteraction(uiContext, singletonRoot).preview == null) return failDock();
    uiContext.pointerLeave();
    if (dockInteraction(uiContext, singletonRoot).preview != null
      || !uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    if (!uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    uiContext.pointerMove(targetX, targetY);
    if (dockInteraction(uiContext, singletonRoot).preview == null) return failDock();
    uiContext.pointerUp(targetX, targetY, 0);
    if (dockInteraction(uiContext, singletonRoot).preview != null
      || uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    switch (singletonDock.root) {
      case DockNode.Tabs(ids, active):
        if (ids.length != 2 || !ids.contains("single-source")
          || !ids.contains("single-target") || active != "single-source") return failDock();
      default:
        return failDock();
    }
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    singletonTargetTab = null;
    if (singletonRoot != null) singletonRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab
        && node.semantics.label == "single-target") singletonTargetTab = node;
    });
    if (singletonTargetTab == null) return failDock();
    targetBounds = singletonTargetTab.globalBounds();
    uiContext.pointerDown(targetBounds.x + targetBounds.width * 0.5, targetBounds.y + targetBounds.height * 0.5, 0);
    uiContext.pointerUp(targetBounds.x + targetBounds.width * 0.5, targetBounds.y + targetBounds.height * 0.5, 0);
    if (singletonDock.activePanelId != "single-target") return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    singletonSourceTab = null;
    singletonTargetTab = null;
    if (singletonRoot != null) singletonRoot.walk(node -> {
      if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab) {
        if (node.semantics.label == "single-source") singletonSourceTab = node;
        if (node.semantics.label == "single-target") singletonTargetTab = node;
      }
    });
    sourceTab = singletonSourceTab;
    targetTab = singletonTargetTab;
    if (sourceTab == null || targetTab == null) return failDock();
    singletonSourceId = sourceTab.id;
    sourceBounds = sourceTab.globalBounds();
    targetBounds = targetTab.globalBounds();
    sourceX = sourceBounds.x + sourceBounds.width * 0.5;
    sourceY = sourceBounds.y + sourceBounds.height * 0.5;
    targetX = targetBounds.x + targetBounds.width * 0.5;
    targetY = targetBounds.y + targetBounds.height * 0.5;
    uiContext.pointerDown(sourceX, sourceY, 0);
    uiContext.pointerMove(targetX, targetY);
    if (dockInteraction(uiContext, singletonRoot).preview == null
      || !uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    // A header needs a drop indicator only while it is the current tab drop target.
    var tabPreview = dockInteraction(uiContext, singletonRoot).preview;
    if (tabPreview == null || tabPreview.targetPanelId != "single-target"
      || (tabPreview.zone != DockDropZone.TabBefore && tabPreview.zone != DockDropZone.TabAfter))
      return failDock();
    singletonRoot = uiContext.submit(singletonWorkspace, new LayoutFrame(640.0, 480.0));
    var previewTab:Null<RenderNode> = null;
    singletonRoot.walk(node -> {
      if (node.semantics != null
        && node.semantics.role == AccessibilityRole.Tab
        && node.semantics.label == "single-target") previewTab = node;
    });
    if (previewTab == null) return failDock();
    var sawTabIndicator = false;
    // The indicator goes on the strip's header around the tab button, which the button does not own.
    var tabHeader:Null<RenderNode> = previewTab.parent;
    if (tabHeader != null) for (child in tabHeader.children) if (child.visualKind == LayoutVisualKind.Custom
      && child.style.zIndex == 2) sawTabIndicator = true;
    if (!sawTabIndicator) return failDock();
    uiContext.key(UiEventKind.KeyDown, UiKey.Escape);
    if (dockInteraction(uiContext, singletonRoot).draggingPanelId != null
      || dockInteraction(uiContext, singletonRoot).preview != null
      || uiContext.events.hasPointerCapture(singletonSourceId)) return failDock();
    uiContext.setPointerCaptureHandler(null);
    var changes = 0;
    model.listen(() -> changes++);
    var workspace = new DockWorkspace(model, panelContents);
    var workspaceRoot = uiContext.submit(workspace, new LayoutFrame(640.0, 480.0));
    if (workspaceRoot == null
      || hierarchyBuilds != 1 || viewportBuilds != 1 || viewportDockWidth < 300.0 || viewportDockWidth > 640.0
      || inspectorBuilds != 0 || consoleBuilds != 0 || model.activePanelId != "hierarchy") return failDock();
    if (!model.activate("inspector") || changes != 1) return failDock();
    workspaceRoot = uiContext.submit(workspace, new LayoutFrame(640.0, 480.0));
    if (workspaceRoot == null || inspectorBuilds != 1 || viewportBuilds != 1) return failDock();
    var dockedConsole = model.dock("console", "viewport", DockDropZone.Center);
    if (!dockedConsole || !model.isOpen("console") || model.activePanelId != "console") return failDock();
    var snapshot = model.snapshot();
    workspaceRoot = uiContext.submit(workspace, new LayoutFrame(640.0, 480.0));
    if (workspaceRoot == null || consoleBuilds != 1) return failDock();
    var tabsNode:Null<RenderNode> = null;
    workspaceRoot.walk(node -> {
      if (tabsNode == null && node.styleType == "tabs") tabsNode = node;
    });
    if (tabsNode == null) return failDock();
    var tabsBounds = tabsNode.globalBounds();
    var centerX = tabsBounds.x + tabsBounds.width * 0.5;
    var centerY = tabsBounds.y + tabsBounds.height * 0.5;
    if (!dockInteraction(uiContext, workspaceRoot).beginTabDrag("inspector", 11, centerX, centerY)
      || !dockInteraction(uiContext, workspaceRoot).moveTabDrag("inspector",
      11,
      centerX,
      centerY) || dockInteraction(uiContext, workspaceRoot).preview == null) return failDock();
    // The drag preview must submit while the pointer is held, including when
    // the target panel's own root is a Text or Box render node.
    workspaceRoot = uiContext.submit(workspace, new LayoutFrame(640.0, 480.0));
    var sawDropPreview = false;
    if (workspaceRoot != null) workspaceRoot.walk(node -> {
      if (node.styleType == "dock-drop-preview"
        && node.visualKind == LayoutVisualKind.Custom) sawDropPreview = true;
    });
    if (!sawDropPreview || !dockInteraction(uiContext, workspaceRoot).endTabDrag("inspector", 11, centerX, centerY))
      return failDock();
    if (!model.restore(snapshot)) return failDock();
    var snapshotJson = model.snapshotJson();
    if (snapshotJson == null || snapshotJson.length == 0 || !model.restoreJson(snapshotJson)) return failDock();
    var storage = new SmokeDockStorage();
    DockWorkspaceStorage.save(model, storage, "editor");
    if (!DockWorkspaceStorage.restore(model, storage, "editor") || DockWorkspaceStorage.restore(model,
      storage,
      "missing")) return failDock();
    var persisted = new DockWorkspaceModel();
    persisted.register(new DockPanelDescriptor("known", "Known", false));
    persisted.register(new DockPanelDescriptor("removed", "Removed"));
    persisted.setDefaultLayout(DockNode.Tabs(["known", "removed"], "removed"));
    var persistedJson = persisted.snapshotJson();
    persisted.unregister("removed");
    if (!persisted.restoreJson(persistedJson) || persisted.isOpen("removed")
      || !persisted.isOpen("known") || persisted.activePanelId != "known") return failDock();
    var transientTabs = ["start", "one", "two"],
      transientRoot = DockNode.Split(DockSplitAxis.Horizontal,
        0.72,
        DockNode.Tabs(transientTabs, "start"),
        DockNode.Panel("start")),
      filteredRoot = transientRoot.copyExcluding(["start"]),
      expectedFiltered = DockNode.Tabs([
        "one",
        "two"
      ],
        "one");
    if (!filteredRoot.same(expectedFiltered)) return failDock();
    var filteredSnapshot = new haxeon.ui.docking.DockWorkspaceSnapshot(transientRoot,
      "start",
      haxeon.ui.docking.DockWorkspaceSnapshot.CurrentVersion,
      ["start"]);
    transientTabs[1] = "changed";
    if (!filteredSnapshot.root.same(expectedFiltered)) return failDock();
    var fallback = new DockWorkspaceModel();
    fallback.register(new DockPanelDescriptor("fallback", "Fallback", false));
    fallback.setDefaultLayout(DockNode.Panel("fallback"));
    storage.save("broken", "not-json");
    if (DockWorkspaceStorage.restoreOrDefault(fallback,
      storage, "broken") || !fallback.isOpen("fallback")
      || fallback.activePanelId != "fallback") return failDock();
    workspaceRoot = uiContext.submit(workspace, new LayoutFrame(640.0, 480.0));
    var inspectorTab:Null<RenderNode> = null;
    workspaceRoot.walk(node -> {
      if (inspectorTab == null && node.styleType == "button" && node.semantics != null
        && node.semantics.label == "Inspector") inspectorTab = node;
    });
    if (inspectorTab == null) return failDock();
    var inspectorBounds = inspectorTab.globalBounds();
    var inspectorX = inspectorBounds.x + inspectorBounds.width * 0.5;
    var inspectorY = inspectorBounds.y + inspectorBounds.height * 0.5;
    uiContext.pointerDown(inspectorX, inspectorY, 0);
    uiContext.pointerMove(inspectorX + 12.0, inspectorY);
    uiContext.pointerUp(inspectorX + 12.0, inspectorY, 0);
    if (dockInteraction(uiContext, workspaceRoot).draggingPanelId != null
      || model.activePanelId != "inspector" || !model.restore(snapshot)) return failDock();
    if (!model.close("console") || model.isOpen("console") || !model.open("console", "viewport")) return failDock();
    if (!model.restore(snapshot) || !model.isOpen("console") || model.activePanelId != "console") return failDock();
    if (!model.setSplitRatio([], 0.6)) return failDock();
    switch (model.root) {
      case DockNode.Split(_, ratio, _, _):
        if (ratio != 0.6) return failDock();
      default:
        return failDock();
    }
    if (!model.dock("inspector", "hierarchy", DockDropZone.Left) || !model.isOpen("inspector")) return failDock();
    var commandRegistry = new CommandRegistry();
    DockWorkspaceCommands.install(model, commandRegistry, "workspace");
    var parameters = new CommandParameters();
    parameters.setString("panel", "console");
    var commandContext = new CommandContext(null, [], null, parameters, "dock-smoke");
    var closeResult = commandRegistry.executeContext("workspace.close", commandContext);
    if (!closeResult.succeeded || model.isOpen("console")) return failDock();
    var resetResult = commandRegistry.executeContext("workspace.reset", commandContext);
    if (!resetResult.succeeded || !model.isOpen("hierarchy")
      || !model.isOpen("viewport") || model.isOpen("console") || !model.isOpen("inspector")) return failDock();
    if (!model.restore(snapshot) || !model.isOpen("console")) return failDock();
    var retainedInteraction:Null<DockWorkspaceInteraction> = null;
    for (index in 0...20) {
      var rebuiltRoot = uiContext.submit(new DockWorkspace(model, panelContents),
        new LayoutFrame(640.0, 480.0));
      var mounted = uiContext.mountState(rebuiltRoot.id, DockWorkspaceState).interaction;
      if (index == 0) retainedInteraction = mounted;
      else if (mounted != retainedInteraction) return failDock();
    }
    if (model.listenerCount != 1 || retainedInteraction == null) return failDock();
    uiContext.submit(new Text("workspace unmounted"), new LayoutFrame(640.0, 480.0));
    return model.listenerCount == 1;
  }

  /** Covers the shared Haxe scene policy around transforms, clipping, order, and events. */
  /** Fail at the original assertion site instead of reporting the shared framework check number. */
  static function failDock(?position:SourceLocation):Bool {
    throw position
      == null
      ? "Dock workspace contract failed" : "Dock workspace contract failed at line " + position.lineNumber;
  }

  static function nestedSceneSemanticsValid():Bool {
    var broadClip = new Rect(-1000.0, -1000.0, 3000.0, 3000.0);
    var root = new RenderNode(new NodeId(910));
    var panel = new RenderNode(new NodeId(911));
    var target = new RenderNode(new NodeId(912));
    root.hitTestSelf = false;
    panel.hitTestSelf = false;
    root.add(panel);
    panel.add(target);
    var rootTransform = Transform2D.translation(100.0, 40.0);
    var panelTransform = rootTransform.multiply(Transform2D.rotation(0.21));
    var targetTransform = panelTransform.multiply(Transform2D.identity().skewed(0.08, -0.05));
    root.resolved = new ResolvedLayoutItem(910,
      1,
      0.0,
      0.0,
      400.0,
      300.0,
      broadClip,
      new Rect(0.0, 0.0, 0.0, 0.0),
      rootTransform,
      0.0);
    panel.resolved = new ResolvedLayoutItem(911,
      1,
      20.0,
      30.0,
      180.0,
      120.0,
      broadClip,
      new Rect(0.0, 0.0, 0.0, 0.0),
      panelTransform,
      0.0);
    target.resolved = new ResolvedLayoutItem(912,
      1,
      10.0,
      15.0,
      60.0,
      40.0,
      broadClip,
      new Rect(0.0, 0.0, 0.0, 0.0),
      targetTransform,
      0.0);
    var localPoint = new Point(8.0, 9.0);
    var globalPoint = target.localToGlobal(localPoint);
    var expectedRoot = root.globalToLocal(globalPoint);
    var expectedPanel = panel.globalToLocal(globalPoint);
    var order:Array<String> = [];
    var rootLocalX = 0.0;
    var panelLocalX = 0.0;
    var targetLocalX = 0.0;
    root.on(UiEventKind.PointerDown, event -> {
      order.push("root-capture");
      rootLocalX = event.localX;
    }, UiEventPhase.Capture);
    panel.on(UiEventKind.PointerDown, event -> {
      order.push("panel-capture");
      panelLocalX = event.localX;
    }, UiEventPhase.Capture);
    target.on(UiEventKind.PointerDown, event -> {
      order.push("target");
      targetLocalX = event.localX;
    });
    panel.on(UiEventKind.PointerDown, event -> {
      order.push("panel-bubble");
      if (!near(event.localX, expectedPanel.x)) order.push("panel-coordinate-error");
    });
    root.on(UiEventKind.PointerDown, event -> {
      order.push("root-bubble");
      if (!near(event.localX, expectedRoot.x)) order.push("root-coordinate-error");
    });
    var dispatcher = new EventDispatcher(new FocusManager(), new InteractionStateStore());
    dispatcher.setRoot(root);
    // Layout picks the target (LayoutSessionSmoke covers that); this checks the coordinates each phase sees.
    dispatcher.setHitTestProvider((_, _) -> HitTest.pathTo(target));
    dispatcher.pointerDown(globalPoint.x, globalPoint.y, 0);
    if (order.join(",") != "root-capture,panel-capture,target,panel-bubble,root-bubble" || !near(rootLocalX,
      expectedRoot.x) || !near(panelLocalX, expectedPanel.x) || !near(targetLocalX, localPoint.x)) return false;
    return true;
  }

  static inline function near(left:Float, right:Float):Bool return (left - right).abs() < 0.00001;

  /** Centered alike to within half a pixel: boxes' edges are on whole pixels, so an odd extent's center is off by half. */
  static inline function nearPixel(left:Float, right:Float):Bool return (left - right).abs() <= 0.50001;

  /**
	 * A transition's steps rebuild only what resolved the style they move: a hovered button's background moves across
	 * frames while the view around it is not built again.
	 */
  static function styleTransitionFrames():Bool {
    var fonts = FontCollection.create();
    fonts.addDefaultFonts();
    var ui = new UiContext(LayoutSession.create(), fonts);
    ui.diagnose(diagnostics);
    var sheet = new StyleSheet("TransitionFrames");
    sheet.rule(StyleSelector.widget(Button.Kind), [StyleValue.background(Color.rgba(0.0, 0.0, 0.0, 1.0))]);
    sheet.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered),
      [StyleValue.background(Color.rgba(1.0, 1.0, 1.0, 1.0))]);
    sheet.transition(StyleProperty.Background, 0.1, Easing.Linear);
    ui.setStyleSheet(sheet);
    var outerBuilds = 0;
    var view:View = new haxeon.ui.component.TrackedScope("transition-frames", () -> {
      outerBuilds++;
      return new Button("Hover me", null, () -> {});
    });
    var frame = new LayoutFrame(200.0, 80.0);
    var root = ui.submit(new KeyedRoot("transition-frames", () -> view), frame);
    function background():Float {
      var red = -1.0;
      var current = ui.root;
      if (current == null) return red;
      current.walk(node -> if (node.styleType == "button") red = node.style.background.red);
      return red;
    }
    var bounds = root.globalBounds();
    ui.pointerMove(bounds.x + 4.0, bounds.y + 4.0);
    var builds = outerBuilds;
    frame.deltaSeconds = 0.0;
    ui.submit(new KeyedRoot("transition-frames", () -> view), frame);
    var reds:Array<Float> = [background()];
    frame.deltaSeconds = 0.04;
    for (_ in 0...4) {
      ui.submit(new KeyedRoot("transition-frames", () -> view), frame);
      reds.push(background());
    }
    var steps = reds[1] > reds[0] && reds[2] > reds[1] && reds[1] > 0.0 && reds[1] < 1.0;
    var settled = reds[reds.length - 1] == 1.0 && ui.animations.activeCount == 0;
    ui.dispose();
    fonts.dispose();
    if (!steps || !settled || outerBuilds != builds)
      println("style transition frames: reds=" + reds + " outer builds " + builds + "->" + outerBuilds);
    return steps && settled && outerBuilds == builds;
  }
}

/** A canvas an animation moves: the animation sets `offset`, which the canvas's transform takes when it builds. */
private class TranslatedCanvas implements View {
  public var offset:Float = 0.0;

  final style:LayoutStyle;

  public function new(style:LayoutStyle)
    this.style = style;

  public function build(context:BuildContext):ViewRoot {
    var moved = style;
    if (offset != 0.0)
      moved.transform = Transform2D.translation(offset, 0.0);
    return CanvasView.simple("transform-animation", _ -> {}, moved).build(context);
  }
}

private class SmokeListModel implements ListViewModel {
  final itemCount:Int;
  final builtRows:Array<Int>;
  public var extentCalls:Int;
  /** The item whose extent changed; tracked, so the list measures it again. */
  final changedExtentIndex = new Signal(-1);

  public function new(itemCount:Int, builtRows:Array<Int>) {
    this.itemCount = itemCount;
    this.builtRows = builtRows;
    extentCalls = 0;
  }

  public function count():Int return itemCount;

  public function keyAt(index:Int):String return 'model-item:$index';

  public function estimatedExtent():Float return 24.0;

  public function extentIsUniform():Bool return false;

  public function extentAt(index:Int):Float {
    extentCalls++;
    return 20.0 + (index % 3) * 4.0 + (index == changedExtentIndex.value ? 4.0 : 0.0);
  }


  public function totalExtent():Null<Float> return null;

  public function bumpExtent(index:Int):Void {
    changedExtentIndex.value = index;
  }

  public function buildItem(index:Int):View {
    builtRows.push(index);
    return new Text('Model row $index');
  }


  public function offsetBefore(index:Int):Float {
    var result = 0.0;
    for (item in 0...index) result += 20.0 + (item % 3) * 4.0;
    return result;
  }
}

private class SmokeTreeModel implements TreeViewModel {
  final builtKeys:Array<String>;
  public var extentCalls:Int;
  public var childCalls:Int;

  public function new(builtKeys:Array<String>) {
    this.builtKeys = builtKeys;
    extentCalls = 0;
    childCalls = 0;
  }

  public function rootCount():Int return 100000;

  public function rootRange(start:Int, count:Int):Array<TreeRootMetadata> {
    var result:Array<TreeRootMetadata> = [];
    for (index in start...(start + count)) result.push(new TreeRootMetadata('root:$index', index == 0));
    return result;
  }

  public function rootKeyAt(index:Int):String return 'root:$index';

  public function childCount(parentKey:String):Int {
    childCalls++;
    return parentKey == "root:0" ? 3 : 0;
  }

  public function childKeyAt(parentKey:String, index:Int):String return '$parentKey:child:$index';

  public function initiallyExpanded(key:String):Bool return key == "root:0";

  public function estimatedExtent():Float return 24.0;

  public function extentIsUniform():Bool return false;

  public function extentAt(key:String):Float {
    extentCalls++;
    return key.indexOf(":child:") >= 0 ? 28.0 : 24.0;
  }

  public function buildItem(key:String):View {
    builtKeys.push(key);
    return new Text(key);
  }

  public function revision():Int return 1;
}

/** One collapsed branch of forty rows: collapsed, the tree fits its viewport. */
private class RevealTreeModel implements TreeViewModel {
  final builtKeys:Array<String>;

  public function new(builtKeys:Array<String>) this.builtKeys = builtKeys;

  public function rootCount():Int return 1;

  public function rootRange(start:Int, count:Int):Array<TreeRootMetadata>
    return [for (index in start...(start + count)) new TreeRootMetadata("branch", true)];

  public function rootKeyAt(index:Int):String return "branch";

  public function childCount(parentKey:String):Int return parentKey == "branch" ? 40 : 0;

  public function childKeyAt(parentKey:String, index:Int):String return '$parentKey:child:$index';

  public function initiallyExpanded(key:String):Bool return false;

  public function estimatedExtent():Float return 24.0;

  public function extentIsUniform():Bool return true;

  public function extentAt(key:String):Float return 24.0;

  public function buildItem(key:String):View {
    builtKeys.push(key);
    return new Text(key);
  }

  public function revision():Int return 1;
}

private class SmokeVector {
  public final x:Float;
  public final y:Float;
  public final z:Float;

  public function new(x:Float, y:Float, z:Float) {
    this.x = x;
    this.y = y;
    this.z = z;
  }
}

private class SmokeViewportContent implements ViewportContent {
  final contentWidth:Float;
  final contentHeight:Float;

  public function new(width:Float, height:Float) {
    contentWidth = width;
    contentHeight = height;
  }

  public function width():Float return contentWidth;

  public function height():Float return contentHeight;

  public function revision():Int return 1;

  public function paint(canvas:Canvas, destination:Rect):Void canvas.fillRect(destination,
    Color.rgba(0.08, 0.12, 0.18, 1.0));
}

private class SmokeDockStorage implements DockWorkspacePersistence {
  var values:Map<String, String>;

  public function new() values = new Map();

  public function load(key:String):Null<String> return values.get(key);

  public function save(key:String, value:String):Void values.set(key, value);
}

private class SmokeVectorExtension implements PropertyEditorExtension {
  public function new() {}

  public function typeId():String return "vec3";

  public function same(first:Dynamic, second:Dynamic):Bool {
    var left:SmokeVector = cast first;
    var right:SmokeVector = cast second;
    return left != null && right != null && left.x == right.x && left.y == right.y && left.z == right.z;
  }

  public function display(value:Dynamic):String {
    var vector:SmokeVector = cast value;
    return vector == null ? "" : vector.x + ", " + vector.y + ", " + vector.z;
  }

  public function editableText(value:Dynamic):String {
    var vector:SmokeVector = cast value;
    return vector == null ? "" : vector.x + "," + vector.y + "," + vector.z;
  }

  public function parse(text:String):Null<Dynamic> {
    var parts = (text == null ? "" : text).trim().split(",");
    if (parts.length != 3) return null;
    // `Float` here is EffectParameterType's case, from the CustomEffect import: Float's statics are named by their class.
    var x = FloatMethods.parse(parts[0].trim()).unwrapOr(FloatMethods.NaN);
    var y = FloatMethods.parse(parts[1].trim()).unwrapOr(FloatMethods.NaN);
    var z = FloatMethods.parse(parts[2].trim()).unwrapOr(FloatMethods.NaN);
    return !finite(x) || !finite(y) || !finite(z) ? null : new SmokeVector(x, y, z);
  }

  public function validate(context:CommandContext, descriptor:PropertyDescriptor, value:Dynamic):Null<String> {
    return value == null ? "A vec3 value is required" : null;
  }

  public function build(descriptor:PropertyDescriptor,
      value:PropertyValue,
      context:BuildContext,
      enabled:Bool,
      @:escaping apply:PropertyValue->Void):View {
    return new TextField(editableTextValue(value), _ -> {}, null, descriptor.label, enabled:,
      onSubmit: text -> {
        var parsed = parse(text);
        if (parsed != null) apply(PropertyValue.Custom(typeId(), parsed));
      });
  }

  function editableTextValue(value:PropertyValue):String {
    return switch (value) {
      case PropertyValue.Custom("vec3", data):
        editableText(data);
      default:
        "";
    };
  }

  static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class SmokeHostApplication implements UiApplication {
  public var disposeCalls(default, null):Int = 0;
  final throwOnDispose:Bool;
  final placeholder:Dynamic = {};

  public function new(throwOnDispose:Bool) this.throwOnDispose = throwOnDispose;
  public function context():UiContext return cast placeholder;
  public function submit(frame:LayoutFrame):RenderNode return cast placeholder;
  public function dispose():Void {
    disposeCalls++;
    if (throwOnDispose) throw new Exception("application dispose failure");
  }
}

/** Fixed sibling content shares the pane overlay, without becoming scroll content. */
/** A panel holding one resource in its mount's state, created and disposed with it like an editor's. */
private class DockPanelSmoke implements Stateful<SmokePanelResource> {
  public static final Kind = new StyleType("panel-resource");

  final create:Void->Void;
  final dispose:Void->Void;
  public function new(@:escaping create:Void->Void, @:escaping dispose:Void->Void) {
    this.create = create;
    this.dispose = dispose;
  }
  public function kind():StyleType
    return Kind;
  public function createState(context:BuildContext):SmokePanelResource {
    create();
    return new SmokePanelResource(dispose);
  }
  public function body(context:BuildContext, resource:SmokePanelResource):ViewRoot
    return new Text("Editor").build(context);
}

private class SmokePanelResource implements Disposable {
  final release:Void->Void;
  public function new(@:escaping release:Void->Void) this.release = release;
  public function dispose():Void release();
}

private class ExternalScrollbarSmoke implements View {
  final controller:ScrollController;
  public function new(controller:ScrollController) this.controller = controller;
  public function build(context:BuildContext):ViewRoot {
    return @:privateAccess context.withSlot(new haxeon.ui.core.Key("external-scrollbar-smoke"), () -> {
      var style = new LayoutStyle {
        width = LayoutAxis.fixed(240),
        height = LayoutAxis.fixed(80),
        direction = LayoutDirection.LeftToRight
      };
      var host = new RenderNode(context.id("host"), LayoutVisualKind.Box, style);
      var viewportStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
      var contentStyle = new LayoutStyle {width = LayoutAxis.stretch(), height = LayoutAxis.fixed(600)};
      var viewport = new ScrollView(new Column([], contentStyle),
        viewportStyle,
        ScrollAxis.Vertical,
        controller,
        scrollbarOverlayHost: host);
      host.add(viewport.build(context));
      var sideStyle = new LayoutStyle {width = LayoutAxis.fixed(80), height = LayoutAxis.grow()};
      host.add(new RenderNode(context.id("fixed-side"), LayoutVisualKind.Box, sideStyle));
      return host;
    });
  }
}

/** Builds `view` with a caller's modifier. */
private class ModifiedView implements View {
  final view:View;
  final modifier:RootModifier;

  public function new(view:View, modifier:RootModifier) {
    this.view = view;
    this.modifier = modifier;
  }

  public function build(context:BuildContext):ViewRoot return context.build(view, modifier);
}

private class DecoratedButtonSmoke implements View {
  final decorated:Bool;
  public function new(decorated:Bool) this.decorated = decorated;
  public function build(context:BuildContext):ViewRoot {
    // A plain focusable box the caller owns, so it may restyle it: a component's root belongs to its body.
    var boxStyle = new LayoutStyle {width = LayoutAxis.fixed(80), height = LayoutAxis.fixed(28)};
    var node = context.createNode(context.rootId("decoration-normalization"), LayoutVisualKind.Box, boxStyle);
    node.focusable = true;
    if (decorated) {
      var computed = context.resolveStyle(new StyleTarget(TestStyles.BoxType, "caller-decoration"), boxStyle);
      var edited = computed.edit();
      edited.setDecorations(DecorationChain.of([new BorderDecoration(Color.fromBytes(255, 0, 0), 2)]), null);
      node.computedStyle = edited.build();
    }
    return node;
  }
}


/** What the UI overlay check's frame callback last saw. */
private class OverlayFrames {
  public var width = 0;
  public var error:Null<Dynamic> = null;
  public var delivered = false;
  public var count = 0;
  public var completed = 0;
  public var lastFailure:Null<String> = null;
  public var lost = false;

  public function new() {}
}

private class OverlaySmokeView implements View {
  public var builds(default, null) = 0;

  public function new() {}

  public function build(context:BuildContext):ViewRoot {
    builds++;
    return new Text("Retained overlay").build(context);
  }
}

/** What the component root smoke check observes. */
private class SmokeRootState implements Observable {
  public var label:String = "Root";

  public function new() {}
}

/** How many times the component root's body ran, and how many resources it holds. */
private class SmokeBuildCount {
  public var count = 0;
  public var held = 0;

  public function new() {}
}

/** A component root over observed state, as an application's (UiApplication). */
private struct SmokeComponentRoot implements haxeon.ui.core.Component implements Equatable {
  public static final Kind = new StyleType("smoke-root");

  final state:haxeon.ui.core.Shared<SmokeRootState>;
  final builds:haxeon.ui.core.Shared<SmokeBuildCount>;

  public function new(state:SmokeRootState, builds:SmokeBuildCount) {
    this.state = new haxeon.ui.core.Shared(state);
    this.builds = new haxeon.ui.core.Shared(builds);
  }

  public function kind():StyleType
    return Kind;

  public function body(context:BuildContext):haxeon.ui.core.ViewRoot {
    builds.value.count++;
    return new Text(state.value.label).build(context);
  }
}

/** A component root holding a resource until its state's label reads "Released". */
private struct SmokeResourceRoot implements haxeon.ui.core.Component implements Equatable {
  public static final Kind = new StyleType("resource-root");

  final state:haxeon.ui.core.Shared<SmokeRootState>;
  final counts:haxeon.ui.core.Shared<SmokeBuildCount>;

  public function new(state:SmokeRootState, counts:SmokeBuildCount) {
    this.state = new haxeon.ui.core.Shared(state);
    this.counts = new haxeon.ui.core.Shared(counts);
  }

  public function kind():StyleType
    return Kind;

  public function body(context:BuildContext):haxeon.ui.core.ViewRoot {
    var counts = this.counts.value;
    counts.count++;
    if (state.value.label == "Released")
      return new Text("Released").build(context);
    return new DockPanelSmoke(() -> counts.held++, () -> counts.held--).build(context);
  }
}

/** A component root that writes, once it is laid out, the signal it read: it never settles. */
private struct UnsettledRoot implements haxeon.ui.core.Component implements Equatable {
  public static final Kind = new StyleType("unsettled-root");

  final count:haxeon.ui.core.Shared<std.reactive.Signal<Int>>;

  public function new(count:std.reactive.Signal<Int>)
    this.count = new haxeon.ui.core.Shared(count);

  public function kind():StyleType
    return Kind;

  public function body(context:BuildContext):haxeon.ui.core.ViewRoot {
    var signal = count.value, seen = signal.value;
    context.afterBuild(() -> signal.value = seen + 1);
    return new Text('$seen').build(context);
  }
}

@:test function modifiersAndHoverSelectors():Void
  FrameworkSmoke.checkModifiersAndHoverSelectors();

@:test function textAndGeometry():Void {
  var failed = FrameworkSmoke.checkTextAndGeometry();
  if (failed != 0)
    Expect.fail('check $failed failed');
}

@:test function framework():Void {
  var failed = FrameworkSmoke.checkFramework();
  if (failed != 0)
    Expect.fail('check $failed failed');
}
#end
