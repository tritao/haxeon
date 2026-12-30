package haxeon.ui.widgets.text;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.Text as Text;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;
import haxeon.ui.widgets.text.TextDecoration.TextInlineHint;

import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRangeRect;

import haxeon.ui.core.RenderNode;

import haxeon.ui.widgets.controls.ComboBox;

import haxeon.editor.TextDocument;
import haxeon.platform.input.TextEdit;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.ComponentScope;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.gestures.GestureRecognizer.VelocityTracker;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.theme.TextRole;
import nativekit.ffi.NativeKitTypes.TextEditAction;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.TextEditorState;
#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end
/**
 * A text editor composed from a Haxe box and a native text primitive. A component: its inputs are its
 * configuration, compared as its `equals` says, and its body also depends on its editor state, which wakes it on
 * every change (`TextEditorState.version`). Its callbacks are handlers, the caller's newest (`Handler`); providers it
 * calls while building are inputs, compared by identity.
 */
struct TextField implements Stateful<TextFieldState> implements Equatable {
	/** The style type of text fields, "text-field"; `TextInput` gives its root it too. */
	public static final Kind = StyleType("text-field");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The theme's rules for text fields, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), [
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		]),
		ThemeRules.textColor(Kind, \ThemeTokens.textDisabled, null, StyleState.Disabled),
		ThemeRules.rule(ThemeRules.select(Kind, null, StyleState.Focused), [
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.focusRing)
		])
	];

	/* A text color the field was given. */
	static final LocalTextColorSource = StyleSource("local", "text-field", -1, "local");

	/** Shared only by internal read-only selection paths. */
	static final NoAdditionalSelections:Array<TextSelection> = [];
	static final EmptyRangeRects:Array<TextRangeRect> = [];

	/** The text; kept in sync with the document when the field edits one. */
	public final value:String;
	/** Paint-only whitespace visibility: off, selection, or all. */
	public final renderWhitespace:String;

	/** The color whitespace is drawn in when `renderWhitespace` shows it; the theme's muted text color when null. */
	public final whitespaceColor:Null<Color>;

	/** The field's accessible name. */
	public final label:Null<String>;
	/** Muted visual hint shown only while the editor is empty. */
	public final placeholder:Null<String>;
	/** Show a trailing ellipsis while an overflowing single-line value is not being edited. */
	public final ellipsizeWhenUnfocused:Bool;

	/** Whether Enter inserts a line break rather than submitting. */
	public final multiline:Bool;
	/** What the on-screen keyboard's action key is (NativeKit text-input action: 0 default, 5 send); Enter reaches the field as a key either way. */
	public final imeAction:Int;

	/**
	 * The field's box: `defaultStyle(multiline)` when none is given. A given style replaces the default rather than refining it,
	 * so what it leaves unset comes from the theme, whose classes (`search-input`, `property-input`) size and pad the field; to
	 * change only some of the defaults, such as the width, start from `defaultStyle`.
	 */
	public final style:LayoutStyle;

	/** Its typography; the theme's body style when null. */
	public final textStyle:Null<TextStyle>;

	/** Its text color; the theme's when null. */
	public final textColor:Null<Color>;
	/** Tab stops in space advances; zero preserves the default layout behavior. */
	public final tabWidth:Null<Int>;
	/** Explicit wrapping policy; null retains the normal single/multiline defaults. */
	public final wrap:Null<TextWrap>;
	/** Use lexical identifier boundaries for code selection and word commands. */
	public final codeWordBoundaries:Bool;
	/** Show paragraph numbers in a fixed gutter for a multiline field. */
	public final lineNumbers:Bool;
	/** A document offset to reveal when it changes, independent of the caret and keyboard focus. */
	public final revealOffset:Null<Int>;
	/** Sorted, disjoint absolute codepoint foreground ranges for a visible chunk. */
	public final paintRunProvider:Null<Builder<(Int, Int) -> Array<TextPaintRun>>>;
	/** Backgrounds and underlines in absolute document codepoint coordinates. */
	public final decorationProvider:Null<Builder<(Int, Int) -> Array<TextDecoration>>>;
	/** Inline ghost annotations painted at the end of visible code lines (e.g. LSP inlay hints). */
	public final inlineHintProvider:Null<Builder<(Int, Int) -> Array<TextInlineHint>>>;
	/** Increment when state captured by presentation providers changes. */
	public final presentationRevision:Int;
	/**
	 * Optional controlled selection, read when the field builds (after shared-document synchronization) and after a
	 * delegated edit; null from it imposes none. The field follows a change only through a rebuild, so a provider whose
	 * selection changes on its own reads reactive state, which the field then depends on. Pair it with
	 * `onSelectionChange` to learn the user's moves.
	 */
	public final selectionProvider:Null<Builder<() -> Null<TextSelection>>>;
	/** Called with the selection after each user edit or caret move, once `onEdit` and `onChange` have run. */
	public final onSelectionChange:Null<Handler<(TextSelection) -> Void>>;

	/**
	 * Called when an edit or a caret move needs the caret scrolled into view, for a field inside a scroll view of its
	 * own.
	 */
	public final onCaretRevealRequest:Null<Handler<() -> Void>>;
	/** Additional owner-controlled selections; the primary stays in selectionProvider. */
	public final additionalSelectionProvider:Null<Builder<() -> Array<TextSelection>>>;
	/** Logical viewport height when an outer scroll container owns scrolling. */
	public final pageHeightProvider:Null<Handler<() -> Float>>;
	/** True when the application owns undo and redo, typically alongside `onEditIntent`; the field keeps no history. */
	public final historyManagedExternally:Bool;
	/** Optional external viewport scroll; delta uses application layout coordinates. */
	public final onSelectionDragScroll:Null<Handler<(Float) -> Bool>>;

	/**
	 * Offered each edit before the field makes it; returning true takes it over, for a document owner that applies
	 * edits itself. The field then re-reads `document` (or `value`) and `selectionProvider`; `onEdit` and `onChange`
	 * are not called for an edit taken over.
	 */
	public final onEditIntent:Null<Handler<(TextEditIntent, TextEditorLayout) -> Bool>>;
	/** Optional aggregate selected text for clipboard copy/cut. */
	public final selectionTextProvider:Null<Handler<() -> Null<String>>>;
	/** Optional pointer action at the text offset; true consumes normal selection handling. */
	public final onTextPointerDown:Null<Handler<(Int, UiEvent) -> Bool>>;
	/** Hit-tested pointer movement, independent of selection dragging. */
	public final onTextPointerMove:Null<Handler<(Int, UiEvent) -> Void>>;
	/** Optional pointer-down action when clicking a mid-line inline hint pill; true consumes handling. */
	public final onInlineHintPointerDown:Null<Handler<(TextInlineHint, UiEvent) -> Bool>>;
	/** Optional pointer-move notification reporting the inline hint pill under the pointer (or null). */
	public final onInlineHintPointerMove:Null<Handler<(Null<TextInlineHint>, UiEvent) -> Void>>;
	/** Optional normalized or raw collapsed code-folding ranges (`startLine` stays visible with a `…` pill). */
	public final foldedRanges:Null<Array<TextFoldRange>>;
	/** Optional callback invoked when clicking a fold pill or editing/navigating into a hidden line unfolds it. */
	public final onUnfoldRange:Null<Handler<(TextFoldRange) -> Void>>;
	/** Typed selector classes used by composite fields such as ComboBox. */
	public final classes:Array<StyleClass>;

	/** Whether the field accepts input and focus. */
	public final enabled:Bool;
	/** Selectable and copyable but not editable; multiline fields also scroll with the wheel. */
	public final readOnly:Bool;
	/** With readOnly, keeps the newest text in view until the user scrolls away from the end. */
	public final followTail:Bool;

	/**
	 * Called with the whole text after each edit the field makes. With a `document`, prefer `onEdit`: setting this as
	 * well makes the field rebuild the full text after every edit.
	 */
	public final onChange:Null<Handler<(String) -> Void>>;
	/** Called with each edit the field applies to `document`, before `onChange`; requires a `document`. */
	public final onEdit:Null<Handler<(TextEditTransaction) -> Void>>;
	/** The EditorKit document edited in place of `value`, which other editors may share. */
	public final document:Null<Shared<TextDocument>>;

	/** Called with the text when the user presses Enter in a single-line field. */
	public final onSubmit:Null<Handler<(String) -> Void>>;

	/** Called each frame with the editor's state, for an input method debugging panel. */
	public final onDiagnostics:Null<Handler<(TextEditorDiagnostics) -> Void>>;
	/**
	 * Called after each layout with the caret's bounds in logical screen coordinates, or null when it is clipped out.
	 * Unlike `onCaretRevealRequest`, it reports where the caret is, not that it should be scrolled to.
	 */
	public final onCaretRect:Null<Handler<(Null<Rect>) -> Void>>;
	/** Called after each layout with the text's geometry, borrowed for this call only, for aligned companion views. */
	public final onLayoutResolved:Null<Handler<(TextEditorLayout, ResolvedLayoutItem) -> Void>>;
	/** Semantic role override used by composite editable controls. */
	public final semanticRole:AccessibilityRole;
	/** Semantic action capabilities override used by composite editable controls. */
	public final semanticActions:AccessibilityAction;
	/** Semantic states a composite editable control adds, such as a combo box's popup. */
	public final semanticStates:AccessibilityState;
	/** Views the field builds over its content with its style as their parent, such as a combo box's frame. */
	public final overlays:Array<Child>;

	/**
	 * A view laid out before the text, inside the field's border and padding, such as a search icon. It is part of the
	 * field, and a press on it edits as a press on the text would, unless it is a `FieldControl`.
	 */
	public final leading:Null<Child>;

	/** A view laid out after the text, as `leading` is before it, such as a combo box's toggle. */
	public final trailing:Null<Child>;

	/**
	 * A field editing `value`, or `document` when given, which several editors may share; `onEdit` then receives each
	 * transaction. Throws when `key` is empty, or with `onEdit` and no document. Every input is given here, the later ones
	 * by name (`new TextField(placeholder: "Name", onSubmit: submit)`); none changes after.
	 */
	public function new(value:String = "",
			?onChange:(String) -> Void,
			?style:LayoutStyle,
			?label:String,
			?textStyle:TextStyle,
			?textColor:Color,
			multiline:Bool = false,
			?document:TextDocument,
			?onEdit:(TextEditTransaction) -> Void,
			?placeholder:String,
			enabled:Bool = true,
			readOnly:Bool = false,
			followTail:Bool = false,
			?classes:Array<StyleClass>,
			ellipsizeWhenUnfocused:Bool = false,
			imeAction:Int = 0,
			renderWhitespace:String = "off",
			?whitespaceColor:Color,
			?tabWidth:Int,
			?wrap:TextWrap,
			codeWordBoundaries:Bool = false,
			historyManagedExternally:Bool = false,
			presentationRevision:Int = 0,
			semanticRole:AccessibilityRole = AccessibilityRole.TextField,
			?semanticActions:AccessibilityAction,
			?semanticStates:AccessibilityState,
			?overlays:Array<View>,
			?onSubmit:(String) -> Void,
			?onSelectionChange:(TextSelection) -> Void,
			?onCaretRect:(Null<Rect>) -> Void,
			?onLayoutResolved:(TextEditorLayout, ResolvedLayoutItem) -> Void,
			?onDiagnostics:(TextEditorDiagnostics) -> Void,
			?onCaretRevealRequest:() -> Void,
			?onSelectionDragScroll:(Float) -> Bool,
			?onEditIntent:(TextEditIntent, TextEditorLayout) -> Bool,
			?onTextPointerDown:(Int, UiEvent) -> Bool,
			?onTextPointerMove:(Int, UiEvent) -> Void,
			?selectionProvider:() -> Null<TextSelection>,
			?additionalSelectionProvider:() -> Array<TextSelection>,
			?selectionTextProvider:() -> Null<String>,
			?paintRunProvider:(Int, Int) -> Array<TextPaintRun>,
			?decorationProvider:(Int, Int) -> Array<TextDecoration>,
			?inlineHintProvider:(Int, Int) -> Array<TextInlineHint>,
			?pageHeightProvider:() -> Float,
			?leading:View,
			?trailing:View, ?styleId:String, lineNumbers:Bool = false, ?revealOffset:Int,
			?onInlineHintPointerDown:(TextInlineHint, UiEvent) -> Bool,
			?onInlineHintPointerMove:(Null<TextInlineHint>, UiEvent) -> Void,
			?foldedRanges:Array<TextFoldRange>,
			?onUnfoldRange:(TextFoldRange) -> Void) {
		this.styleId = styleId;
		if (onEdit != null
			&& document == null) {
			throw Exception("Transaction callbacks require a shared EditorKit document");
		}
		this.value = value ?? "";
		this.onChange = onChange == null ? null : Handler(onChange);
		this.style = style ?? defaultStyle(multiline);
		this.label = label;
		this.textStyle = textStyle;
		this.textColor = textColor;
		this.multiline = multiline;
		this.document = document == null ? null : Shared(document);
		this.onEdit = onEdit == null ? null : Handler(onEdit);
		this.placeholder = placeholder;
		this.enabled = enabled;
		this.readOnly = readOnly;
		this.followTail = followTail;
		this.classes = classes == null ? [] : classes.copy();
		this.ellipsizeWhenUnfocused = ellipsizeWhenUnfocused;
		this.imeAction = imeAction;
		this.renderWhitespace = renderWhitespace;
		this.whitespaceColor = whitespaceColor;
		this.tabWidth = tabWidth;
		this.wrap = wrap;
		this.codeWordBoundaries = codeWordBoundaries;
		this.lineNumbers = lineNumbers;
		this.revealOffset = revealOffset;
		this.historyManagedExternally = historyManagedExternally;
		this.presentationRevision = presentationRevision;
		this.semanticRole = semanticRole;
		this.semanticActions = semanticActions ?? AccessibilityAction.SetValue | AccessibilityAction.SetSelection;
		this.semanticStates = semanticStates ?? AccessibilityState.empty();
		this.overlays = overlays == null ? [] : [for (overlay in overlays) Child(overlay)];
		this.leading = leading == null ? null : Child(leading);
		this.trailing = trailing == null ? null : Child(trailing);
		this.onSubmit = onSubmit == null ? null : Handler(onSubmit);
		this.onSelectionChange = onSelectionChange == null ? null : Handler(onSelectionChange);
		this.onCaretRect = onCaretRect == null ? null : Handler(onCaretRect);
		this.onLayoutResolved = onLayoutResolved == null ? null : Handler(onLayoutResolved);
		this.onDiagnostics = onDiagnostics == null ? null : Handler(onDiagnostics);
		this.onCaretRevealRequest = onCaretRevealRequest == null ? null : Handler(onCaretRevealRequest);
		this.onSelectionDragScroll = onSelectionDragScroll == null ? null : Handler(onSelectionDragScroll);
		this.onEditIntent = onEditIntent == null ? null : Handler(onEditIntent);
		this.onTextPointerDown = onTextPointerDown == null ? null : Handler(onTextPointerDown);
		this.onTextPointerMove = onTextPointerMove == null ? null : Handler(onTextPointerMove);
		this.onInlineHintPointerDown = onInlineHintPointerDown == null ? null : Handler(onInlineHintPointerDown);
		this.onInlineHintPointerMove = onInlineHintPointerMove == null ? null : Handler(onInlineHintPointerMove);
		this.foldedRanges = foldedRanges == null ? null : foldedRanges.copy();
		this.onUnfoldRange = onUnfoldRange == null ? null : Handler(onUnfoldRange);
		this.selectionProvider = selectionProvider == null ? null : Builder(selectionProvider);
		this.additionalSelectionProvider = additionalSelectionProvider == null
			? null : Builder(additionalSelectionProvider);
		this.selectionTextProvider = selectionTextProvider == null ? null : Handler(selectionTextProvider);
		this.paintRunProvider = paintRunProvider == null ? null : Builder(paintRunProvider);
		this.decorationProvider = decorationProvider == null ? null : Builder(decorationProvider);
		this.inlineHintProvider = inlineHintProvider == null ? null : Builder(inlineHintProvider);
		this.pageHeightProvider = pageHeightProvider == null ? null : Handler(pageHeightProvider);
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):TextFieldState
		return TextFieldState();

	public function body(context:BuildContext, state:TextFieldState):ViewRoot
		return buildField(context, context.rootId("field"), state);

	function buildField(context:BuildContext, id:NodeId, state:TextFieldState):RenderNode {
		var inherited = context.resolveStyle(Text.roleTarget(TextRole.Body), null);
		var resolvedTextStyle = textStyle ?? inherited.textStyle();
		var resolvedTextColor = textColor ?? inherited.getColor(StyleProperty.TextColor);
		// Typography is immutable; replace the complete paragraph value for this field.
		var paragraph = inherited.paragraphStyle();
		if (tabWidth != null) paragraph = paragraph.withTabWidth(tabWidth);
		paragraph = paragraph.withWrap(wrap ?? (multiline ? TextWrap.WordCharacter : TextWrap.None));
		var fonts = context.fonts;
		if (fonts == null
			|| fonts.isDisposed()) {
			throw Exception("Text fields require fonts on their build context");
		}
		var editor = syncEditor(context, id, state, fonts, resolvedTextStyle, paragraph);
		var additionalSelections = readAdditionalSelections(editor);
		var hasAdditionalCaret = containsAdditionalCaret(additionalSelections);
		editor.updateStyle(resolvedTextStyle, paragraph);
		editor.configurePresentation(paintRunProvider?.call, decorationProvider?.call, presentationRevision,
			inlineHintProvider?.call);

		var computed = resolveRootStyle(context, id);
		var node = buildRootNode(context, id, editor, computed);
		var editorContent = context.createNode(context.rootId("editor-content"), LayoutVisualKind.Box, LayoutStyle {
			width = LayoutAxis.grow(),
			height = multiline ? LayoutAxis.grow() : LayoutAxis.fit(),
			clipHorizontal = true,
			clipVertical = multiline
		});
		var textNode = populateEditorContent(context, id, editor, editorContent, computed, node.style.background,
			resolvedTextColor, additionalSelections, hasAdditionalCaret);

		var leadingView = leading?.view;
		if (leadingView != null) node.add(buildAccessory(context, computed, "leading", leadingView));
		if (lineNumbers && multiline)
			node.add(buildLineNumberGutter(context, state, fonts, editor, resolvedTextStyle));
		node.add(editorContent);
		var trailingView = trailing?.view;
		if (trailingView != null) node.add(buildAccessory(context, computed, "trailing", trailingView));
		if (overlays.length > 0) {
			context.withStyleParent(computed, () -> {
				for (overlay in overlays) node.add(overlay.view.build(context));
			});
		}

		var touchPan = readOnly && multiline ? state.touchPan() : null;
		wireLayoutResolution(context, id, state, editor, editorContent, textNode, touchPan);
		wireFocusHandlers(context, id, editor, textNode, node);
		wirePointerHandlers(context, state, editor, textNode, node, touchPan);
		wireKeyboardAndInputHandlers(context, id, editor, editorContent, textNode, node, touchPan);
		return node;
	}

	static function overlayLayerStyle(zIndex:Int):LayoutStyle
		return LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			zIndex
		};

	static function containsAdditionalCaret(selections:Array<TextSelection>):Bool {
		for (selection in selections) {
			if (selection.anchor == selection.focus) return true;
		}
		return false;
	}

	function syncEditor(context:BuildContext, id:NodeId, state:TextFieldState, fonts:haxeon.ui.FontCollection,
			resolvedTextStyle:TextStyle, paragraph:ParagraphStyle):TextEditorState {
		var sharedDocument = document?.value;
		var editor = state.editorFor(fonts, value, resolvedTextStyle, paragraph, sharedDocument);
		// The editor is a mutable resource: the body depends on its version, which every change below bumps.
		editor.version.value;
		editor.layout.codeWordBoundaries = codeWordBoundaries;
		editor.configureTail(followTail && readOnly);
		if ((!enabled || readOnly) && context.textInput.isOwner(id))
			context.textInput.deactivate(id);
		else if (!readOnly && enabled && editor.focused && !context.textInput.isOwner(id))
			context.textInput.activate(id);
		// A caller's value is adopted when it gives a new description; the body running again for its own state keeps
		// what the user typed.
		var documentChanged = sharedDocument != null ? editor.syncDocument(sharedDocument,
			true) : editor.adoptExternal(value, true);
		if (documentChanged) {
			editor.resetCaretBlink(PlatformClock.now());
			if (editor.tailFollowing) editor.scrollToEnd();
		}
		editor.onUnfoldRange = onUnfoldRange?.call;
		editor.setFoldedRanges(foldedRanges);
		var provider = selectionProvider?.call;
		var imposed = provider == null ? null : provider();
		if (imposed != null) editor.setAnchoredSelection(imposed, true);
		return editor;
	}

	function readAdditionalSelections(editor:TextEditorState):Array<TextSelection> {
		var provider = additionalSelectionProvider?.call;
		var selections = provider == null ? NoAdditionalSelections : provider();
		for (selection in selections) {
			if (selection.anchor > editor.documentLength()
				|| selection.focus > editor.documentLength()) {
				throw Exception("Additional selection is outside the document");
			}
		}
		return selections;
	}

	function resolveRootStyle(context:BuildContext, id:NodeId):ComputedStyle {
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = StyleIdentity(Kind, styleId, classes);
		var resolvedLocal = style;
		// Accessories sit in a row with the text, centred across it; single-line fields without accessories
		// centre their text vertically. Put these in the local style before resolveStyled so in-place
		// focus/hover restyles keep them instead of resetting to the framework defaults.
		if (leading != null || trailing != null || (lineNumbers && multiline)) {
			resolvedLocal.direction = LayoutDirection.LeftToRight;
			resolvedLocal.childAlignY = LayoutAlignmentY.Center;
			resolvedLocal.childGap = (lineNumbers
				&& multiline) ? 0.0 : context.pixels(context.theme.tokens.spacingMedium);
		} else if (!multiline) {
			resolvedLocal.childDistribution = LayoutDistribution.Center;
		}
		var computed = context.resolveStyled(id, identity, resolvedLocal, authored, null);
		if (textColor != null) {
			var edited = computed.edit();
			edited.setColor(StyleProperty.TextColor, textColor, LocalTextColorSource);
			computed = edited.build();
		}
		return computed;
	}

	function buildRootNode(context:BuildContext, id:NodeId, editor:TextEditorState,
			computed:ComputedStyle):RenderNode {
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = StyleIdentity(Kind, styleId, classes);
		var node = context.createResolvedNode(id, LayoutVisualKind.Box, computed.toNodeStyle());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var states = semanticStates;
		if (readOnly) states |= AccessibilityState.ReadOnly;
		if (!enabled) states |= AccessibilityState.Disabled;
		if (editor.focused) states |= AccessibilityState.Focused;
		if (multiline) states |= AccessibilityState.Multiline;
		// Every edit, focus change and selection runs the body again (editor.version), which describes them anew.
		node.semantics = editor.describeText(semanticRole, label ?? "", states,
			readOnly ? semanticActions.remove(AccessibilityAction.SetValue) : semanticActions);
		node.liveSemantics = editor.liveSemantics();
		return node;
	}

	function populateEditorContent(context:BuildContext, id:NodeId, editor:TextEditorState, editorContent:RenderNode,
			computed:ComputedStyle, fieldBackground:Color, resolvedTextColor:Color,
			additionalSelections:Array<TextSelection>, hasAdditionalCaret:Bool):RenderNode {
		var hasPaintRuns = paintRunProvider != null;
		var hasDecorations = decorationProvider != null;
		if (hasDecorations) editorContent.add(buildBackgroundLayer(context, editor));
		// Unfocused, unselected fields need only their text node. State changes
		// invalidate the frame before selection or caret decoration is painted.
		var showEllipsis = ellipsizeWhenUnfocused && !multiline
			&& !editor.focused && editor.documentLength() > 0 && !hasPaintRuns && !hasDecorations;
		if (!showEllipsis && (editor.selectionStart != editor.selectionEnd || additionalSelections.length > 0))
			editorContent.add(buildSelectionLayer(context, id, editor, additionalSelections));
		if (renderWhitespace != "off")
			editorContent.add(buildWhitespaceLayer(context, id, editor, fieldBackground, additionalSelections));

		var showsPlaceholder = editor.documentLength() == 0 && placeholder != null && !placeholder.isEmpty();
		// Single-line fields use the text node so their full value and theme
		// foreground update together as the editor content changes.
		var hasInlineHints = inlineHintProvider != null;
		var useTextNode = showsPlaceholder || (!multiline && !hasPaintRuns && !hasDecorations && !hasInlineHints);
		var textNode = buildTextNode(context, editor, computed, resolvedTextColor, showsPlaceholder, useTextNode,
			showEllipsis);
		editorContent.add(textNode);
		if (!useTextNode) {
			var measureNode = context.createNode(context.rootId("editor-measure"), LayoutVisualKind.Custom,
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()});
			measureNode.hitTestSelf = false;
			measureNode.intrinsicContent = editor.renderMeasurement;
			editorContent.add(measureNode);
		}
		if (editor.focused)
			editorContent.add(buildCaretLayer(context, id, editor, additionalSelections, hasAdditionalCaret));
		return textNode;
	}

	static function buildBackgroundLayer(context:BuildContext, editor:TextEditorState):RenderNode {
		var backgroundNode = context.createNode(context.rootId("editor-background"), LayoutVisualKind.Custom,
			overlayLayerStyle(0));
		backgroundNode.hitTestSelf = false;
		backgroundNode.onPaint((canvas, geometry) -> {
			if (!editor.isDisposed()) {
				var visible = geometry.visibleLocalBounds();
				canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
				editor.layout.paintDecorations(canvas,
					true,
					editor.scrollOffsetY + visible.y,
					editor.scrollOffsetY + visible.y + visible.height,
					editor.scrollOffsetX + visible.x,
					editor.scrollOffsetX + visible.x + visible.width);
			}
		});
		return backgroundNode;
	}

	static function buildSelectionLayer(context:BuildContext, id:NodeId, editor:TextEditorState,
			additionalSelections:Array<TextSelection>):RenderNode {
		var selectionNode = context.createNode(context.rootId("editor-selection"), LayoutVisualKind.Custom,
			overlayLayerStyle(0));
		selectionNode.hitTestSelf = false;
		selectionNode.onPaint((canvas, geometry) -> {
			if (!editor.isDisposed()) {
				var visible = geometry.visibleLocalBounds();
				paintSelection(canvas,
					editor,
					context.textInput.isOwner(id),
					context.theme,
					additionalSelections,
					editor.scrollOffsetY + visible.y,
					editor.scrollOffsetY + visible.y + visible.height);
			}
		});
		return selectionNode;
	}

	function buildWhitespaceLayer(context:BuildContext, id:NodeId, editor:TextEditorState, fieldBackground:Color,
			additionalSelections:Array<TextSelection>):RenderNode {
		final mode = renderWhitespace;
		final colorOverride = whitespaceColor;
		var whitespaceNode = context.createNode(context.rootId("editor-whitespace"), LayoutVisualKind.Custom,
			overlayLayerStyle(3));
		whitespaceNode.hitTestSelf = false;
		whitespaceNode.onPaint((canvas, geometry) -> {
			if (editor.isDisposed()) return;
			var visible = geometry.visibleLocalBounds();
			var selections = additionalSelections.copy();
			selections.push(TextSelection(editor.selectionAnchor, editor.selectionFocus));
			var normal = colorOverride ?? context.theme.tokens.textSecondary;
			var editorBackground = fieldBackground.compositeOver(context.theme.tokens.surface);
			var selectionFill = context.textInput.isOwner(id)
				? context.theme.textSelection : context.theme.textSelectionInactive;
			var background = selectionFill.compositeOver(editorBackground);
			var selected = haxeon.ui.theme.Theme.contrastingDecoration(normal, background);
			normal = haxeon.ui.theme.Theme.contrastingDecoration(normal, editorBackground);
			canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
			editor.layout.paintWhitespace(canvas,
				mode,
				selections,
				normal,
				selected,
				editor.scrollOffsetY + visible.y,
				editor.scrollOffsetY + visible.y + visible.height,
				editor.scrollOffsetX + visible.x,
				editor.scrollOffsetX + visible.x + visible.width);
		});
		return whitespaceNode;
	}

	function buildTextNode(context:BuildContext, editor:TextEditorState, computed:ComputedStyle,
			resolvedTextColor:Color, showsPlaceholder:Bool, useTextNode:Bool, showEllipsis:Bool):RenderNode {
		var textNodeStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = multiline ? LayoutAxis.grow() : LayoutAxis.fit(),
			zIndex = 1
		};
		// Absolute nodes paint in their own layers, after flow content: custom glyph content stays above decoration and
		// selection layers, while a separate measurement-only node supplies their shared intrinsic size.
		if (!showsPlaceholder && !useTextNode)
			textNodeStyle.positioning = LayoutPositioning.Absolute;
		var textNode = context.createNode(context.rootId("text"),
			useTextNode ? LayoutVisualKind.Text : LayoutVisualKind.Custom,
			textNodeStyle);
		if (showsPlaceholder && placeholder != null) textNode.text = placeholder;
		else if (useTextNode) textNode.text = editor.layoutText();
		else
			textNode.intrinsicContent = editor.renderContent;
		// The text node owns this style; it can also serve as the working copy for computed font overrides.
		var textNodeTextStyle = editor.textStyle;
		var fontSource = computed.source(StyleProperty.FontSize);
		var letterSource = computed.source(StyleProperty.LetterSpacing);
		if (textStyle == null && fontSource != null && fontSource.layer
			!= "framework") {
			textNodeTextStyle =
				textNodeTextStyle.withFontSize(computed.getNumber(StyleProperty.FontSize));
		}
		if (textStyle == null && letterSource != null && letterSource.layer != "framework") {
			textNodeTextStyle =
				textNodeTextStyle.withLetterSpacing(computed.getNumber(StyleProperty.LetterSpacing));
		}
		var colorSource = computed.source(StyleProperty.TextColor);
		var textNodeColor = showsPlaceholder ? context.theme.tokens.textSecondary : ((colorSource != null
			&& colorSource.layer != "framework") ? computed.getColor(StyleProperty.TextColor) : resolvedTextColor);
		if (showEllipsis) {
			textNode = MiddleEllipsisText(editor.text,
				false,
				TextStyleOverride(textNodeTextStyle.font,
				Length.px(textNodeTextStyle.fontSize),
				Length.px(textNodeTextStyle.letterSpacing),
				textNodeTextStyle.fontWeight,
				textNodeTextStyle.fontStyle,
				TextWrap.None,
				null,
				null,
				null,
				textNodeColor)).makeNode(context);
		}
		textNode.applyTextComponents(textNodeTextStyle, editor.paragraphStyle, textNodeColor);
		if (!showsPlaceholder) {
			editor.updateStyle(textNodeTextStyle, editor.paragraphStyle);
			editor.setRenderColor(textNodeColor);
		}
		return textNode;
	}

	static function buildCaretLayer(context:BuildContext, id:NodeId, editor:TextEditorState,
			additionalSelections:Array<TextSelection>, hasAdditionalCaret:Bool):RenderNode {
		var paintNode = context.createNode(context.rootId("editor-paint"), LayoutVisualKind.Custom,
			overlayLayerStyle(2));
		paintNode.hitTestSelf = false;
		paintNode.onPaint((canvas, _) -> {
			if (!editor.isDisposed()) {
				// Read so the caret paints again as it blinks.
				context.textInput.caretBlink.value;
				var now = PlatformClock.now();
				var active = context.textInput.isOwner(id);
				if (active && (editor.selectionStart == editor.selectionEnd
					|| hasAdditionalCaret)) {
					context.textInput.requestCaretFrameAt(editor.nextCaretBlinkTime(now));
				}
				paintEditorDecorations(canvas, editor, active, context.theme, now, true, additionalSelections);
			}
		});
		return paintNode;
	}

	static function buildLineNumberGutter(context:BuildContext, state:TextFieldState, fonts:haxeon.ui.FontCollection,
			editor:TextEditorState, resolvedTextStyle:TextStyle):RenderNode {
		final gutterFonts:haxeon.ui.FontCollection = fonts;
		var gutterWidth = 19.0 + '${editor.documentOffsets().paragraphCount()}'.codePointCount()
			* resolvedTextStyle.fontSize;
		var gutter = context.createNode(context.rootId("line-numbers"), LayoutVisualKind.Custom,
			LayoutStyle {
				width = LayoutAxis.fixed(gutterWidth),
				height = LayoutAxis.grow(),
				clipVertical = true
			});
		gutter.hitTestSelf = false;
		gutter.onPaint((canvas, geometry) -> {
			var offsets = editor.documentOffsets();
			var first = offsets.paragraphIndexAtOffset(editor.layout.hitTest(0.0, editor.scrollOffsetY).offset);
			var last = offsets.paragraphIndexAtOffset(editor.layout.hitTest(0.0,
				editor.scrollOffsetY + geometry.height).offset);
			canvas.fillRectIfPositive(Rect(0.0, 0.0, gutterWidth - 8.0, geometry.height),
				context.theme.tokens.surface);
			canvas.fillRectIfPositive(Rect(gutterWidth - 9.0, 0.0, 1.0, geometry.height),
				context.theme.tokens.border);
			for (line in first...last + 1) {
				var number = state.lineNumber(line - first, line + 1, gutterFonts, resolvedTextStyle);
				number.setColor(context.theme.tokens.textSecondary);
				var codeCaret = editor.layout.caretAt(offsets.paragraphRangeAtIndex(line).start, 0);
				var numberCaret = number.caret(TextPosition(0, 0));
				canvas.drawText(number, gutterWidth - 16.0 - number.measure().width,
					codeCaret.y - editor.scrollOffsetY - numberCaret.y);
			}
		});
		return gutter;
	}

	function refreshEditor(editor:TextEditorState, revealCaret:Bool = true):Void {
		if (revealCaret) {
			editor.requestCaretReveal();
			var reveal = onCaretRevealRequest?.call;
			if (reveal != null) reveal();
		} else {
			editor.preserveViewport();
		}
		editor.changed();
	}

	function updateEditorState(editor:TextEditorState, revealCaret:Bool = true):Void {
		publishSelection(editor);
		refreshEditor(editor, revealCaret);
	}

	function delegateEditIntent(editor:TextEditorState, intent:TextEditIntent):Bool {
		var handler = onEditIntent?.call;
		if (handler == null || !handler(intent, editor.layout)) return false;
		var shared = document?.value;
		if (shared != null) editor.syncDocument(shared);
		else editor.syncExternal(value);
		var provider = selectionProvider?.call;
		var selection = provider == null ? null : provider();
		if (selection != null) editor.setAnchoredSelection(selection);
		editor.resetCaretBlink(PlatformClock.now());
		updateEditorState(editor);
		return true;
	}

	function publishTextChange(editor:TextEditorState, previousRevision:Int):Void {
		var edited = onEdit?.call, changed = onChange?.call;
		if (editor.documentRevision() != previousRevision && editor.lastEditTransaction != null && edited != null)
			edited(editor.lastEditTransaction);
		if (editor.documentRevision() != previousRevision && changed != null) changed(editor.layoutText());
		publishSelection(editor);
		refreshEditor(editor);
	}

	function wireLayoutResolution(context:BuildContext, id:NodeId, state:TextFieldState, editor:TextEditorState,
			editorContent:RenderNode, textNode:RenderNode, touchPan:Null<ReadOnlyTouchPanController>):Void {
		var isMultiline = multiline;
		var isReadOnly = readOnly;
		var externalHistory = historyManagedExternally;
		editorContent.onResolved(geometry -> {
			editor.finishBuildSynchronization();
			editor.configureHistory(!externalHistory);
			if (isMultiline) {
				editor.updateLayout(geometry.width);
				editor.setViewportWidth(geometry.width);
				if (isReadOnly) {
					// A read-only view keeps what the user scrolled to instead of chasing the caret.
					editor.setViewportHeight(geometry.height);
					if (editor.tailFollowing && editor.scrollToEnd()) editor.changed();
				} else if (editor.resolveCaretReveal(geometry.height)) editor.changed();
			}
		});
		touchPan?.configure(context.animations, editor, () -> editor.changed());
		textNode.onResolved(geometry -> {
			editor.updateLayout(geometry.width);
			state.drag.layoutResolved();
			var resolvedHandler = onLayoutResolved?.call;
			if (resolvedHandler != null) resolvedHandler(editor.layout, geometry);
			var contentResolved = editorContent.resolved;
			if (isMultiline && !isReadOnly && contentResolved != null
				&& editor.resolveCaretReveal(contentResolved.height)) {
				editor.changed();
			}
			if (isMultiline && contentResolved != null && revealOffset != state.lastRevealOffset) {
				if (contentResolved.height > 0) {
					state.lastRevealOffset = revealOffset;
					if (revealOffset != null && editor.ensureOffsetVisible(revealOffset, contentResolved.height))
						editor.changed();
				}
			}
			// A call copies the description out of its box: make it only when the caret is used (see syncCursor).
			if (editor.focused || onCaretRect?.call != null || onDiagnostics?.call != null)
				syncCursor(editor, context, id, geometry);
		});
	}

	function wireFocusHandlers(context:BuildContext, id:NodeId, editor:TextEditorState, textNode:RenderNode,
			node:RenderNode):Void {
		node.on(UiEventKind.Focus, _ -> {
			if (!enabled) return;
			editor.focused = true;
			editor.resetCaretBlink(PlatformClock.now());
			editor.changed();
			if (!readOnly) context.textInput.activate(id);
			var geometry = textNode.resolved;
			if (geometry != null) syncCursor(editor, context, id, geometry);
			else publishDiagnostics(editor, context, id, null);
		});
		var blur = (event:UiEvent) -> {
			if (!editor.focused && !editor.draggingSelection) return;
			editor.breakHistoryGroup();
			editor.focused = false;
			editor.draggingSelection = false;
			editor.cancelPointerClick();
			if (editor.compositionEnd > editor.compositionStart) editor.clearComposition();
			editor.changed();
			context.textInput.deactivate(id);
			publishDiagnostics(editor, context, id, null);
		};
		node.on(UiEventKind.Blur, blur);
		node.on(UiEventKind.FocusLost, blur);
	}

	function wirePointerHandlers(context:BuildContext, state:TextFieldState, editor:TextEditorState,
			textNode:RenderNode, node:RenderNode, touchPan:Null<ReadOnlyTouchPanController>):Void {
		var drag = state.drag;
		drag.configure(context.animations, editor, () -> textNode.resolved,
			(x, y) -> extendPointerDrag(editor, textNode, x, y),
			delta -> {
				var dragScroll = onSelectionDragScroll?.call;
				var changed = dragScroll == null ? editor.scrollBy(delta) : dragScroll(delta);
				if (changed) editor.changed();
				return changed;
			});
		node.on(UiEventKind.PointerDown, event -> handlePointerDown(context, editor, textNode, touchPan, event));
		node.on(UiEventKind.PointerMove, event -> handlePointerMove(state, editor, textNode, touchPan, event));
		node.on(UiEventKind.PointerUp, event -> {
			if (touchPan != null && touchPan.tracking && touchPan.pointer == event.pointerId) {
				var wasPanning = touchPan.panning;
				touchPan.tracking = false;
				touchPan.panning = false;
				if (wasPanning) {
					var now = PlatformClock.now();
					touchPan.velocity.add(now, event.x, event.y);
					touchPan.velocity.compute(now);
					var allowX = editor.paragraphStyle.wrap == TextWrap.None;
					touchPan.startFling(allowX ? -touchPan.velocity.velocityX : 0.0, -touchPan.velocity.velocityY,
						allowX, true);
					event.preventDefault();
				}
				return;
			}
			drag.stop();
			editor.completePointerClick(event.x, event.y);
			editor.draggingSelection = false;
		});
		node.on(UiEventKind.PointerCancel, event -> {
			if (touchPan != null && touchPan.tracking && touchPan.pointer == event.pointerId) {
				touchPan.tracking = false;
				touchPan.panning = false;
				return;
			}
			drag.stop();
			editor.cancelPointerClick();
			editor.draggingSelection = false;
		});
	}

	function extendPointerDrag(editor:TextEditorState, textNode:RenderNode, x:Float, y:Float):Void {
		var geometry = textNode.resolved;
		if (geometry == null) return;
		var clip = geometry.clipBounds;
		var clampedY = clip.y.max((clip.y + clip.height).min(y));
		var point = geometry.viewportToLayout(x, clampedY);
		var pointer = geometry.viewportToLayout(x, y);
		var position = editor.hitTestSelectionDrag(point.x - geometry.x + editor.scrollOffsetX,
			pointer.y - geometry.y + editor.scrollOffsetY,
			point.y - geometry.y + editor.scrollOffsetY);
		if (editor.extendPointerSelection(position)) {
			editor.resetCaretBlink(PlatformClock.now());
			updateEditorState(editor, false);
		}
	}

	function handlePointerDown(context:BuildContext, editor:TextEditorState, textNode:RenderNode,
			touchPan:Null<ReadOnlyTouchPanController>, event:UiEvent):Void {
		touchPan?.stopFling();
		var geometry = textNode.resolved;
		if (enabled && geometry != null && editor.layout.foldedRanges().length > 0) {
			var point = geometry.viewportToLayout(event.x, event.y);
			var pill = editor.layout.foldedPillAt(point.x - geometry.x + editor.scrollOffsetX,
				point.y - geometry.y + editor.scrollOffsetY);
			if (pill != null) {
				editor.unfoldRange(pill);
				editor.changed();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
		}
		var inlineHintAction = onInlineHintPointerDown?.call;
		if (enabled && inlineHintAction != null && geometry != null) {
			var point = geometry.viewportToLayout(event.x, event.y);
			var hint = editor.layout.inlineHintAt(point.x - geometry.x + editor.scrollOffsetX,
				point.y - geometry.y + editor.scrollOffsetY);
			if (hint != null && inlineHintAction(hint, event)) {
				event.preventDefault();
				event.stopPropagation();
				return;
			}
		}
		var pointerAction = onTextPointerDown?.call;
		if (enabled && pointerAction != null && geometry != null) {
			var point = geometry.viewportToLayout(event.x, event.y);
			var hit = editor.hitTest(point.x - geometry.x + editor.scrollOffsetX,
				point.y - geometry.y + editor.scrollOffsetY);
			if (pointerAction(hit.offset, event)) {
				event.preventDefault();
				event.stopPropagation();
				return;
			}
		}
		if (!enabled || event.button != 0 || geometry == null) return;
		if (touchPan != null && event.data.match(Touch(_))) {
			if (touchPan.tracking && touchPan.panning && touchPan.pointer != event.pointerId) return;
			touchPan.begin(event.pointerId, event.x, event.y);
			return;
		}
		event.capturePointer();
		var point = geometry.viewportToLayout(event.x, event.y);
		var position = editor.hitTest(point.x - geometry.x + editor.scrollOffsetX,
			point.y - geometry.y + editor.scrollOffsetY);
		editor.resetCaretBlink(PlatformClock.now());
		var extend = event.modifiers.contains(UiModifier.Shift);
		if (extend) editor.cancelPointerClick();
		var clickCount = extend ? 1 : editor.registerPointerClick(position,
			context.gestures.timeSeconds(),
			event.x,
			event.y);
		var changed = editor.beginPointerSelection(position, clickCount, extend);
		if (changed) updateEditorState(editor, false);
		editor.draggingSelection = true;
		event.preventDefault();
	}

	function handlePointerMove(state:TextFieldState, editor:TextEditorState, textNode:RenderNode,
			touchPan:Null<ReadOnlyTouchPanController>, event:UiEvent):Void {
		var geometry = textNode.resolved;
		var inlineHintMove = onInlineHintPointerMove?.call;
		if (enabled && inlineHintMove != null && geometry != null) {
			var point = geometry.viewportToLayout(event.x, event.y);
			var hint = editor.layout.inlineHintAt(point.x - geometry.x + editor.scrollOffsetX,
				point.y - geometry.y + editor.scrollOffsetY);
			inlineHintMove(hint, event);
		}
		var pointerMove = onTextPointerMove?.call;
		if (enabled && pointerMove != null && geometry != null) {
			var point = geometry.viewportToLayout(event.x, event.y);
			var hit = editor.hitTest(point.x - geometry.x + editor.scrollOffsetX,
				point.y - geometry.y + editor.scrollOffsetY);
			pointerMove(hit.offset, event);
		}
		if (enabled && touchPan != null && touchPan.tracking && touchPan.pointer == event.pointerId) {
			var allowX = editor.paragraphStyle.wrap == TextWrap.None;
			if (!touchPan.panning) {
				if (event.defaultPrevented) {
					touchPan.tracking = false;
					return;
				}
				var movedX = event.x - touchPan.startX;
				var movedY = event.y - touchPan.startY;
				if (movedX * movedX + movedY * movedY < ReadOnlyTouchPanController.TouchSlop
					* ReadOnlyTouchPanController.TouchSlop) {
					return;
				}
				var canX = allowX && editor.maxScrollX() > 0.0;
				var canY = editor.maxScrollY() > 0.0;
				var absX = movedX.abs();
				var absY = movedY.abs();
				var claims = (canX && canY) || (canY && absY >= absX) || (canX && absX >= absY);
				if (!claims) {
					touchPan.tracking = false;
					return;
				}
				touchPan.panning = true;
				touchPan.lastX = event.x;
				touchPan.lastY = event.y;
				touchPan.velocity.reset();
				touchPan.velocity.add(PlatformClock.now(), event.x, event.y);
				event.capturePointer();
				event.preventDefault();
				return;
			}
			var deltaX = allowX ? touchPan.lastX - event.x : 0.0;
			var deltaY = touchPan.lastY - event.y;
			touchPan.lastX = event.x;
			touchPan.lastY = event.y;
			touchPan.velocity.add(PlatformClock.now(), event.x, event.y);
			var movedX = deltaX != 0.0 && editor.scrollByX(deltaX);
			var movedY = deltaY != 0.0 && scrollViewportY(editor, deltaY);
			if (movedX || movedY) editor.changed();
			event.preventDefault();
			return;
		}
		if (!enabled || !editor.draggingSelection || geometry == null) return;
		editor.cancelPointerClickIfMoved(event.x, event.y);
		extendPointerDrag(editor, textNode, event.x, event.y);
		state.drag.update(event.x, event.y);
	}

	function wireKeyboardAndInputHandlers(context:BuildContext, id:NodeId, editor:TextEditorState,
			editorContent:RenderNode, textNode:RenderNode, node:RenderNode,
			touchPan:Null<ReadOnlyTouchPanController>):Void {
		var handleKey = (event:UiEvent) -> handleKeyEvent(context, editor, editorContent, event);
		node.on(UiEventKind.KeyDown, handleKey);
		node.on(UiEventKind.KeyRepeat, handleKey);

		if (multiline) {
			node.on(UiEventKind.Scroll, event -> {
				touchPan?.stopFling();
				var movedX = editor.paragraphStyle.wrap == TextWrap.None && event.deltaX != 0.0
					&& editor.scrollByX(event.deltaX);
				var movedY = scrollViewportY(editor, event.deltaY);
				if (movedX || movedY) {
					editor.preserveViewport();
					editor.changed();
					event.stopPropagation();
				}
			});
		}

		node.on(UiEventKind.TextInput, event -> {
			var text = event.text;
			if (text == null || !enabled || readOnly) return;
			if (!delegateEditIntent(editor, Insert(text))) {
				var previousRevision = editor.documentRevision();
				if (!editor.insert(text)) return;
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(editor, previousRevision);
			}
			#if wasm
			// A character queued on the canvas may arrive after the focus event
			// activated the browser editor. Seed its caret before the next key.
			var geometry = textNode.resolved;
			if (geometry != null) syncCursor(editor, context, id, geometry);
			#end
		});
		node.on(UiEventKind.TextEdit, event -> handleTextEdit(editor, event));
		node.on(UiEventKind.AccessibilitySetValue, event -> {
			var previousRevision = editor.documentRevision();
			var text = event.text ?? "";
			if (enabled && !readOnly && editor.replace(0, editor.documentLength(), text)) {
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(editor, previousRevision);
			}
		});
		node.on(UiEventKind.AccessibilitySetSelection, event -> {
			var request = switch event.data {
				case Accessibility(action): action;
				default: null;
			};
			if (!enabled || request == null) return;
			if (editor.setSelection(request.selectionStart, request.selectionEnd)) {
				editor.resetCaretBlink(PlatformClock.now());
				updateEditorState(editor);
			}
		});
	}

	function handleKeyEvent(context:BuildContext, editor:TextEditorState, editorContent:RenderNode,
			event:UiEvent):Void {
		if (!enabled) return;
		// Ctrl+Alt arrows belong to application navigation, including its
		// Shift variant. Leave them unconsumed for the command route.
		if ((event.modifiers & (UiModifier.Control | UiModifier.Alt)) == (UiModifier.Control | UiModifier.Alt)
			&& (event.key == UiKey.Left
			|| event.key == UiKey.Right || event.key == UiKey.Up || event.key == UiKey.Down)) {
			return;
		}
		var extend = event.modifiers.contains(UiModifier.Shift);
		var command = (event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super));
		if (command && (event.key == UiKey.Z || event.key == UiKey.Y)) {
			if (historyManagedExternally) return;
			var previousRevision = editor.documentRevision();
			var changed = !readOnly && (event.key == UiKey.Y || extend ? editor.redo() : editor.undo());
			if (changed) publishTextChange(editor, previousRevision);
			editor.resetCaretBlink(PlatformClock.now());
			event.preventDefault();
			return;
		}
		var macWordNavigation =
		#if (mac || ios)
		event.modifiers.contains(UiModifier.Alt) && !event.modifiers.contains(UiModifier.Control);
		#else
		false;
		#end
		var wordNavigation =
		#if (mac || ios)
		macWordNavigation;
		#else
		event.modifiers.contains(UiModifier.Control);
		#end
		if (!readOnly) {
			var consumed = event.key == UiKey.Backspace
				? delegateEditIntent(editor, wordNavigation ? DeleteWordBackward(macWordNavigation) : DeleteBackward)
				: event.key == UiKey.Delete ? delegateEditIntent(editor,
				wordNavigation ? DeleteWordForward(macWordNavigation) : DeleteForward)
				: event.key == UiKey.Enter && multiline ? delegateEditIntent(editor, Insert("\n")) : false;
			if (consumed) {
				event.preventDefault();
				return;
			}
		}
		var handled = true;
		var changed = false;
		var textEdited = false;
		var previousRevision = editor.documentRevision();
		// Select-all is exactly Ctrl+A (Cmd+A on macOS); Shift/Alt variants belong to the application keymap.
		if (command && event.key == UiKey.A && (!event.modifiers.contains(UiModifier.Shift)
			&& !event.modifiers.contains(UiModifier.Alt))) {
			changed = editor.selectAll();
		}
		else if (command && event.key == UiKey.C) copyCurrentSelection(context, editor);
		else if (command && event.key == UiKey.X) {
			copyCurrentSelection(context, editor);
			if (!readOnly && delegateEditIntent(editor, Insert(""))) {
				event.preventDefault();
				return;
			}
			if (!readOnly) {
				changed = editor.replace(editor.selectionStart, editor.selectionEnd, "");
				textEdited = true;
			}
		} else if (command && event.key == UiKey.V) {
			if (readOnly) handled = false;
			else handlePaste(context, editor);
		}
		#if (mac || ios)
		else if (event.modifiers.contains(UiModifier.Super)
			&& event.key == UiKey.Left) {
			changed = editor.moveCaretToLineBoundary(false,
				extend);
		}
		else if (event.modifiers.contains(UiModifier.Super)
			&& event.key == UiKey.Right) {
			changed = editor.moveCaretToLineBoundary(true,
				extend);
		}
		#end
		else if (wordNavigation && event.key == UiKey.Left) {
			changed = editor.moveCaretByWord(
				-1,
				extend,
				macWordNavigation);
		}
		else if (wordNavigation && event.key == UiKey.Right) {
			changed = editor.moveCaretByWord(1,
				extend,
				macWordNavigation);
		}
		else if (wordNavigation && event.key == UiKey.Up) {
			changed = editor.moveCaretByParagraph(
				-1,
				extend,
				macWordNavigation);
		}
		else if (wordNavigation && event.key == UiKey.Down) {
			changed = editor.moveCaretByParagraph(1,
				extend,
				macWordNavigation);
		}
		else if (multiline
			&& event.key == UiKey.PageUp) {
			changed = editor.moveCaretVertically(pageStep(editor,
				editorContent, -1),
				extend);
		}
		else if (multiline
			&& event.key == UiKey.PageDown) {
			changed = editor.moveCaretVertically(pageStep(editor,
				editorContent, 1),
				extend);
		}
		#if (mac || ios)
		else if (event.modifiers.contains(UiModifier.Super) && event.key == UiKey.Up) {
			changed = editor.placeCaret(0,
				extend);
		}
		else if (event.modifiers.contains(UiModifier.Super)
			&& event.key == UiKey.Down) {
			changed = editor.placeCaret(editor.documentLength(),
				extend);
		}
		#end
		else if (multiline && event.key == UiKey.Up) changed = editor.moveCaretVertically(-1, extend);
		else if (multiline && event.key == UiKey.Down) changed = editor.moveCaretVertically(1, extend);
		else if (event.key == UiKey.Left) changed = editor.moveCaret(-1, extend);
		else if (event.key == UiKey.Right) changed = editor.moveCaret(1, extend);
		else if (event.key == UiKey.Home) {
			changed = multiline && !command ? editor.moveCaretToLineBoundary(false,
				extend) : editor.placeCaret(0,
				extend);
		}
		else if (event.key == UiKey.End) {
			changed = multiline && !command ? editor.moveCaretToLineBoundary(true,
				extend) : editor.placeCaret(editor.documentLength(),
				extend);
		}
		else if (event.key == UiKey.Backspace) {
			if (readOnly) {
				handled = false;
			}
			else {
				changed = wordNavigation ? editor.deleteWord(-1, macWordNavigation) : editor.deleteBackward();
				textEdited = true;
			}
		} else if (event.key == UiKey.Delete) {
			if (readOnly) {
				handled = false;
			}
			else {
				changed = wordNavigation ? editor.deleteWord(1, macWordNavigation) : editor.deleteForward();
				textEdited = true;
			}
		} else if (event.key == UiKey.Enter) {
			if (multiline) {
				if (readOnly) {
					handled = false;
				}
				else {
					changed = editor.insert("\n");
					textEdited = true;
				}
			} else {
				var submit = onSubmit?.call;
				if (submit != null) submit(editor.layoutText());
			}
		} else {
			handled = false;
		}
		if (changed) {
			if (textEdited) publishTextChange(editor, previousRevision);
			else updateEditorState(editor, !(command && event.key == UiKey.A));
		}
		if (handled) {
			editor.resetCaretBlink(PlatformClock.now());
			event.preventDefault();
		} else if (!readOnly && !command && event.key.rawValue >= 32 && event.key.rawValue <= 96) {
			// The character itself arrives through the separate text-input event.
			event.markHandled();
		}
	}

	function handlePaste(context:BuildContext, editor:TextEditorState):Void {
		context.clipboard.readText(answer -> {
			// Nothing pastes when the platform has no text for it, or refused.
			var pasted = switch answer {
				case Ok(text): text;
				case Err(_): return;
			};
			if (editor.isDisposed() || !editor.focused || !enabled || readOnly) return;
			if (!multiline) {
				var out = std.text.StringBuilder();
				for (cp in pasted.codePoints()) {
					if (cp != 10 && cp != 13) out.appendChar(cp);
				}
				pasted = out.toString();
			}
			if (delegateEditIntent(editor, Paste(pasted))) return;
			var beforePaste = editor.documentRevision();
			if (editor.insert(pasted, TextEditorHistoryKind.Paste)) {
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(editor, beforePaste);
			}
		});
	}

	function handleTextEdit(editor:TextEditorState, event:UiEvent):Void {
		var edit = switch event.data {
			case Composition(edit): edit;
			default: null;
		};
		if (!enabled || readOnly || edit == null) return;
		#if wasm
		if (edit.historyKind == nativekit.ffi.NativeKitTypes.TextEditHistoryKind.Paste
			&& edit.text != null && delegateEditIntent(editor, Paste(edit.text))) {
			return;
		}
		#end
		// Windows sends Backspace/Delete as both a key event and a text-edit
		// transaction. handleKey owns deletion; applying this transaction too
		// would delete a second character, potentially at a stale native caret.
		#if !wasm
		if (Environment.operatingSystem() == OperatingSystem.Windows
			&& edit.action == TextEditAction.Delete) {
			return;
		}
		#end
		var previousRevision = editor.documentRevision();
		if (editor.applyTextEdit(edit)) {
			editor.resetCaretBlink(PlatformClock.now());
			publishTextChange(editor, previousRevision);
		}
	}

	/** Publishes the focused caret and visible text-input geometry. */
	function syncCursor(editor:TextEditorState,
			context:BuildContext,
			id:NodeId,
			geometry:ResolvedLayoutItem):Void {
		// Resolved callbacks run on every frame: without a focused editor or a listener, nobody uses the caret.
		if (!editor.focused && onCaretRect == null && onDiagnostics == null) return;
		var caret = editor.layout.caretAt(editor.selectionFocusLayoutOffset, editor.selectionFocusAffinity);
		var topX = geometry.x + caret.x + caret.ascender * caret.slope - editor.scrollOffsetX;
		var topY = geometry.y + caret.y + caret.ascender - editor.scrollOffsetY;
		var bottomX = geometry.x + caret.x + caret.descender * caret.slope - editor.scrollOffsetX;
		var bottomY = geometry.y + caret.y + caret.descender - editor.scrollOffsetY;
		var transform:Transform2D = cast geometry.transform;
		var screenTopX = transform.a * topX + transform.c * topY + transform.tx;
		var screenTopY = transform.b * topX + transform.d * topY + transform.ty;
		var screenBottomX = transform.a * bottomX + transform.c * bottomY + transform.tx;
		var screenBottomY = transform.b * bottomX + transform.d * bottomY + transform.ty;
		var caretRect = Rect(screenTopX.min(screenBottomX),
			screenTopY.min(screenBottomY),
			absolute(screenBottomX - screenTopX).max(1.0),
			absolute(screenBottomY - screenTopY).max(1.0));
		var caretHandler = onCaretRect?.call;
		if (caretHandler != null) {
			var clip = geometry.clipBounds;
			var visible = geometry.visible && caretRect.x < clip.x + clip.width
				&& caretRect.x + caretRect.width > clip.x
				&& caretRect.y < clip.y + clip.height && caretRect.y + caretRect.height > clip.y;
			caretHandler(visible ? caretRect : null);
		}
		// Passing an optional value to a listener is an escape boundary; avoid it when no listener exists.
		if (onDiagnostics != null) publishDiagnostics(editor, context, id, caretRect);
		if (!editor.focused
			|| !context.textInput.isOwner(id) || context.platformSurface == null || context.platformSurface.isDisposed()
			|| (context.textInput.platformChecked && !context.textInput.platformSupported)) {
			return;
		}
		// The field can be document-sized inside an ancestor ScrollView. Its
		// content height is not the viewport: only publish geometry inside
		// the resolved ancestor clip, converted back into local text space.
		var visible = geometry.visibleLocalBounds();
		var visibleTop = editor.scrollOffsetY + visible.y;
		var visibleBottom = visibleTop + visible.height;
		// The selection is reported clamped into the text-input window, and its rectangles must lie within what
		// is reported: those reaching past a clamped edge are left out.
		var window = editor.surroundingText(2048, 2048);
		var selectionGeometry:Array<TextRangeRect> = EmptyRangeRects;
		if (window.selectionStart != window.selectionEnd) {
			var list:Array<TextRangeRect> = [];
			for (rect in editor.layout.selectionRangeRects(editor.anchorPosition(),
				editor.focusPosition(),
				visibleTop,
				visibleBottom)) {
				if (rect.start >= window.selectionStart
					&& rect.end <= window.selectionEnd) {
					list.push(transformTextRangeRect(rect,
						geometry,
						transform,
						editor.scrollOffsetY,
						editor.scrollOffsetX));
				}
			}
			if (list.length > 0) selectionGeometry = list;
		}
		var compositionGeometry:Array<TextRangeRect> = EmptyRangeRects;
		if (editor.compositionEnd > editor.compositionStart) {
			var list:Array<TextRangeRect> = [];
			for (rect in editor.compositionRangeRects(visibleTop,
				visibleBottom)) {
				list.push(transformTextRangeRect(rect,
					geometry,
					transform,
					editor.scrollOffsetY,
					editor.scrollOffsetX));
			}
			if (list.length > 0) compositionGeometry = list;
		}
		context.textInput.update(window,
			editor.documentLength(),
			window.selectionStart,
			window.selectionEnd,
			editor.compositionStart,
			editor.compositionEnd,
			nativekit.ffi.NativeKitWindowTypes.TextInputType.Text,
			multiline
			? nativekit.ffi.NativeKitWindowTypes.TextInputFlags.Multiline
			: nativekit.ffi.NativeKitWindowTypes.TextInputFlags.empty(),
			caretRect,
			selectionGeometry,
			compositionGeometry,
			imeAction);
	}

	function publishSelection(editor:TextEditorState):Void {
		var handler = onSelectionChange?.call;
		if (handler != null) {
			handler(TextSelection(editor.selectionAnchor,
				editor.selectionFocus,
				editor.selectionAnchorAffinity,
				editor.selectionFocusAffinity));
		}
	}

	function copyCurrentSelection(context:BuildContext, editor:TextEditorState):Bool {
		var provider = selectionTextProvider?.call;
		if (provider != null) {
			var selectedText = provider();
			if (selectedText == null) return false;
			context.clipboard.writeText(selectedText);
		} else {
			if (editor.selectionStart == editor.selectionEnd) return false;
			copySelection(context.clipboard, editor);
		}
		return true;
	}

	function publishDiagnostics(editor:TextEditorState, context:BuildContext, id:NodeId, caretRect:Null<Rect>):Void {
		// The handler is read once: building the report calls into the editor, which may replace it.
		var diagnostics = onDiagnostics?.call;
		if (diagnostics == null) return;
		var compositionText = (editor.compositionStart >= 0
			&& editor.compositionEnd >= editor.compositionStart)
			? editor.documentOffsets().sliceCodepoints(editor.compositionStart,
			editor.compositionEnd) : "";
		diagnostics(TextEditorDiagnostics(id,
			label ?? "",
			editor.focused,
			editor.selectionStart,
			editor.selectionEnd,
			editor.selectionFocus,
			editor.compositionStart,
			editor.compositionEnd,
			compositionText,
			caretRect,
			context.textInput.platformSupported,
			context.textInput.platformActive));
	}

	function pageStep(editor:TextEditorState, editorContent:RenderNode, direction:Int):Int {
		var pageHeight = pageHeightProvider?.call;
		var height = pageHeight != null ? pageHeight() : editorContent.resolved == null
			? 0.0 : (cast editorContent.resolved:ResolvedLayoutItem)
			.height;
		var caret = editor.layout.caretAt(editor.selectionFocusLayoutOffset, editor.selectionFocusAffinity);
		var lineHeight = editor.layout.paragraphStyle.lineHeight;
		var step = lineHeight ?? (caret.descender - caret.ascender).abs();
		// Keep one line of overlap between consecutive pages.
		return direction
			* (height.isFinite() && height > 0 ? ((height / step.max(1.0)).floor() - 1).max(1).toInt() : 1);
	}

	/** Applies a wheel delta and re-pins to the tail when the view reaches the end again. */
	static function scrollViewportY(editor:TextEditorState, deltaY:Float):Bool {
		var changed = editor.scrollBy(deltaY);
		if (changed) editor.updateTailFollowing();
		return changed;
	}

	static function copySelection(clipboard:haxeon.ui.core.ClipboardService, editor:TextEditorState):Void {
		if (editor.selectionStart != editor.selectionEnd) {
			clipboard.writeText(editor.documentOffsets().sliceCodepoints(editor.selectionStart,
				editor.selectionEnd));
		}
	}

	static function paintSelection(canvas:Canvas,
			editor:TextEditorState,
			active:Bool,
			theme:haxeon.ui.theme.Theme,
			additional:Array<TextSelection>,
			minY:Float,
			maxY:Float):Void {
		canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
		for (selection in additional) {
			for (rect in editor.layout.selectionRects(TextPosition(selection.anchor, selection.anchorAffinity),
				TextPosition(selection.focus, selection.focusAffinity),
				minY,
				maxY)) {
				canvas.fillRectIfPositive(rect,
					active ? theme.textSelection : theme.textSelectionInactive);
			}
		}
		if (editor.selectionStart != editor.selectionEnd) {
			for (rect in editor.layout.selectionRects(editor.anchorPosition(),
				editor.focusPosition(), minY, maxY)) {
				canvas.fillRectIfPositive(rect,
					active ? theme.textSelection : theme.textSelectionInactive);
			}
		}
	}

	static function paintEditorDecorations(canvas:Canvas,
			editor:TextEditorState,
			active:Bool,
			theme:haxeon.ui.theme.Theme,
			timeSeconds:Float,
			showCaret:Bool = true,
			?additional:Array<TextSelection>):Void {
		if (editor.scrollOffsetX != 0.0 || editor.scrollOffsetY != 0.0)
			canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
		if (active && editor.compositionStart >= 0 && editor.compositionStart != editor.compositionEnd) {
			for (rect in editor.compositionRects()) {
				canvas.fillRectIfPositive(Rect(rect.x,
					rect.y + rect.height - 1.0, rect.width, 1.0),
					Color.rgba(0.95, 0.75, 0.24, 1.0));
			}
		}
		if (showCaret && active && additional != null
			&& editor.isCaretVisible(timeSeconds)) {
			for (selection in additional) {
				if (selection.anchor
					== selection.focus) {
					var caret = editor.layout.caretAt(selection.focus, selection.focusAffinity);
					var topX = caret.x + caret.ascender * caret.slope;
					var bottomX = caret.x + caret.descender * caret.slope;
					canvas.fillRectIfPositive(Rect(topX.min(bottomX),
						caret.y + caret.ascender.min(caret.descender),
						absolute(bottomX - topX).max(1.0),
						absolute(caret.descender - caret.ascender).max(1.0)),
						theme.textCaret);
				}
			}
		}
		if (showCaret && active && editor.selectionStart == editor.selectionEnd && editor.isCaretVisible(timeSeconds)) {
			var caret = editor.layout.caretAt(editor.selectionFocusLayoutOffset, editor.selectionFocusAffinity);
			var topX = caret.x + caret.ascender * caret.slope;
			var topY = caret.y + caret.ascender;
			var bottomX = caret.x + caret.descender * caret.slope;
			var bottomY = caret.y + caret.descender;
			var x = topX.min(bottomX);
			var y = topY.min(bottomY);
			var height = absolute(bottomY - topY).max(1.0);
			canvas.fillRectIfPositive(Rect(x, y, absolute(bottomX - topX).max(1.0), height), theme.textCaret);
		}
	}

	static inline function absolute(value:Float):Float return value < 0.0 ? -value : value;

	static function transformTextRangeRect(rect:TextRangeRect,
			geometry:ResolvedLayoutItem,
			transform:Transform2D,
			scrollOffsetY:Float,
			scrollOffsetX:Float = 0.0):TextRangeRect {
		var left = geometry.x + rect.x - scrollOffsetX;
		var top = geometry.y + rect.y - scrollOffsetY;
		var right = left + rect.width;
		var bottom = top + rect.height;
		var x0 = transform.a * left + transform.c * top + transform.tx;
		var y0 = transform.b * left + transform.d * top + transform.ty;
		var x1 = transform.a * right + transform.c * top + transform.tx;
		var y1 = transform.b * right + transform.d * top + transform.ty;
		var x2 = transform.a * left + transform.c * bottom + transform.tx;
		var y2 = transform.b * left + transform.d * bottom + transform.ty;
		var x3 = transform.a * right + transform.c * bottom + transform.tx;
		var y3 = transform.b * right + transform.d * bottom + transform.ty;
		var minX = x0.min(x1).min(x2.min(x3));
		var minY = y0.min(y1).min(y2.min(y3));
		var maxX = x0.max(x1).max(x2.max(x3));
		var maxY = y0.max(y1).max(y2.max(y3));
		return TextRangeRect(rect.start, rect.end, minX, minY, maxX - minX, maxY - minY, rect.visualLeftIsStart);
	}

	/** Builds an accessory with the field's style as its parent. */
	static function buildAccessory(context:BuildContext, computed:ComputedStyle, slot:String, view:View):ViewRoot
		return context.withStyleParent(computed, () -> context.buildKeyed(Key(slot), view));

	/**
	 * The box a field has when it is given no style, a new one each call: 240 wide, 40 high (120 when `multiline`), padded,
	 * with rounded corners and clipped across. A caller changes what it means and passes the result as the field's `style`.
	 */
	public static function defaultStyle(multiline:Bool = false):LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.fixed(240.0),
			height = LayoutAxis.fixed(multiline ? 120.0 : 40.0),
			padding = Insets(10.0, 8.0, 10.0, 8.0)
		};
		result.radius = CornerRadii.all(5.0);
		result.clipHorizontal = true;
		return result;
	}
}

/**
 * An accessory of a text field that is a control of its own, such as a combo box's toggle: the events the field acts on
 * stop at it, so a press, a key or text on it does not place the caret, edit or submit, and its focus and activation are
 * not the editor's. A scroll still reaches the field.
 */
struct FieldControl implements View implements Equatable {
	static final STOPS = [
		UiEventKind.PointerDown, UiEventKind.PointerMove, UiEventKind.PointerUp, UiEventKind.PointerCancel,
		UiEventKind.KeyDown, UiEventKind.KeyRepeat, UiEventKind.TextInput, UiEventKind.TextEdit, UiEventKind.Activate,
		UiEventKind.AccessibilitySetValue, UiEventKind.AccessibilitySetSelection, UiEventKind.Focus, UiEventKind.Blur,
		UiEventKind.FocusLost
	];

	/** The control. */
	public final control:Child;

	/** `control` as an accessory of a text field. */
	public function new(control:View)
		this.control = Child(control);

	public function build(context:BuildContext):ViewRoot {
		var modifier = RootModifier();
		for (kind in STOPS)
			modifier.on(kind, event -> event.stopPropagation());
		return context.build(control.view, modifier);
	}
}

/** Single-finger touch pan and exponential inertial fling for read-only multiline text fields. */
internal class ReadOnlyTouchPanController implements Animation implements Disposable implements BuildCallbacks {
	public static inline final TouchSlop:Float = 8.0;

	public var tracking:Bool = false;
	public var panning:Bool = false;
	public var pointer:Int = 0;
	public var startX:Float = 0.0;
	public var startY:Float = 0.0;
	public var lastX:Float = 0.0;
	public var lastY:Float = 0.0;
	public final velocity:VelocityTracker = VelocityTracker();

	var flingX:Float = 0.0;
	var flingY:Float = 0.0;
	var scheduler:Null<AnimationScheduler> = null;
	var handle:Null<AnimationHandle> = null;
	var editor:Null<TextEditorState> = null;
	var onRefresh:Null<() -> Void> = null;

	public function new() {}

	public function configure(scheduler:AnimationScheduler, editor:TextEditorState,
			escaping onRefresh:() -> Void):Void {
		this.scheduler = scheduler;
		this.editor = editor;
		this.onRefresh = onRefresh;
	}

	public function begin(pointer:Int, x:Float, y:Float):Void {
		stopFling();
		this.pointer = pointer;
		tracking = true;
		panning = false;
		startX = lastX = x;
		startY = lastY = y;
		velocity.reset();
	}

	public function startFling(velocityX:Float, velocityY:Float, allowX:Bool, allowY:Bool):Void {
		stopFling();
		var ed = editor;
		var sched = scheduler;
		if (ed == null || ed.isDisposed()) return;
		flingX = allowX ? ScrollController.flingStartVelocity(velocityX, ed.scrollOffsetX, ed.maxScrollX()) : 0.0;
		flingY = allowY ? ScrollController.flingStartVelocity(velocityY, ed.scrollOffsetY, ed.maxScrollY()) : 0.0;
		if ((flingX != 0.0 || flingY != 0.0) && sched != null) handle = sched.track(this);
	}

	public function advance(deltaSeconds:Float):Bool {
		var ed = editor;
		if (ed == null || ed.isDisposed() || (flingX == 0.0 && flingY == 0.0)) {
			handle = null;
			return false;
		}
		if (deltaSeconds <= 0.0) return true;
		var decay = ScrollController.flingDecay(deltaSeconds);
		var travel = ScrollController.flingTravel(decay);
		var movedX = flingX != 0.0 && ed.scrollByX(flingX * travel);
		var movedY = false;
		if (flingY != 0.0) {
			movedY = ed.scrollBy(flingY * travel);
			if (movedY) ed.updateTailFollowing();
		}
		flingX = movedX ? ScrollController.flingNextVelocity(flingX, decay) : 0.0;
		flingY = movedY ? ScrollController.flingNextVelocity(flingY, decay) : 0.0;
		var cb = onRefresh;
		if ((movedX || movedY) && cb != null) cb();
		var active = flingX != 0.0 || flingY != 0.0;
		if (!active) handle = null;
		return active;
	}

	public function stopFling():Void {
		flingX = 0.0;
		flingY = 0.0;
		var current = handle;
		current?.cancel();
		handle = null;
	}

	public function releaseBuild():Void {
		tracking = false;
		panning = false;
		stopFling();
		editor = null;
		onRefresh = null;
		scheduler = null;
	}

	public function dispose():Void {
		releaseBuild();
	}
}

/** A text field's state while it is mounted: its editor, made by its first build, and its pointer gestures. */
class TextFieldState implements Disposable implements BuildCallbacks {
	/** The field's editor, with its text, selection, history and layout; null until the field's first build. */
	public private(set) var editor:Null<TextEditorState> = null;

	@:allow(haxeon.ui.widgets.text.TextField) final drag = SelectionDragController();
	var pan:Null<ReadOnlyTouchPanController> = null;
	@:allow(haxeon.ui.widgets.text.TextField) var lastRevealOffset:Null<Int>;
	final lineNumbers:Array<haxeon.ui.TextLayout> = [];

	@:allow(haxeon.ui.widgets.text.TextField)
	function lineNumber(slot:Int, line:Int, fonts:haxeon.ui.FontCollection, style:TextStyle):haxeon.ui.TextLayout {
		var text = '$line';
		var paragraph = haxeon.ui.TextStyle.ParagraphStyle(TextWrap.None);
		if (slot == lineNumbers.length)
			lineNumbers.push(haxeon.ui.TextLayout.create(fonts, text, 256.0, style, paragraph));
		var layout = lineNumbers[slot];
		if (layout.textStyle != style) layout.update(text, 256.0, style, paragraph);
		else if (layout.text != text) layout.setText(text);
		return layout;
	}

	@:allow(haxeon.ui.widgets.text.TextField) function new() {}

	/** The editor, made from the first build's text and style. */
	@:allow(haxeon.ui.widgets.text.TextField)
	function editorFor(fonts:haxeon.ui.FontCollection, value:String, textStyle:TextStyle, paragraph:ParagraphStyle,
			document:Null<TextDocument>):TextEditorState {
		var current = editor;
		if (current != null) return current;
		var made = TextEditorState(fonts, value, textStyle, paragraph, document);
		editor = made;
		return made;
	}

	/** The touch pan of a read-only multiline field, made when one first asks. */
	@:allow(haxeon.ui.widgets.text.TextField)
	function touchPan():ReadOnlyTouchPanController {
		var current = pan;
		if (current != null) return current;
		var made = ReadOnlyTouchPanController();
		pan = made;
		return made;
	}

	public function releaseBuild():Void {
		drag.releaseBuild();
		var current = pan;
		current?.releaseBuild();
	}

	public function dispose():Void {
		var current = editor;
		current?.dispose();
		editor = null;
		drag.dispose();
		for (number in lineNumbers) number.dispose();
		lineNumbers.truncate(0);
		var touch = pan;
		touch?.dispose();
		pan = null;
	}
}
