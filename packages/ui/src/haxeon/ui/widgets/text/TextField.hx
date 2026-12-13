package haxeon.ui.widgets.text;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;

import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRangeRect;

import haxeon.ui.LayoutNode;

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
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderScope;
import haxeon.ui.core.State;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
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

import haxeon.platform.PlatformClock;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.TextEditorState;
#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end
/**
 * A text editor composed from a Haxe box and a native text primitive. A component: its inputs are its
 * configuration, compared as `inputsEqual` says, and its body also depends on its editor state, which wakes it on
 * every change (`TextEditorState.version`). Callbacks run through the newest description; providers it calls while
 * building are inputs, compared by identity.
 */
class TextField implements View {
	/* A text color the field was given. */
	static final LocalTextColorSource = new StyleSource("local", "text-field", -1, "local");

	/** Shared only by internal read-only selection paths. */
	static final NoAdditionalSelections:Array<TextSelection> = [];

	/**
	 * Identifies the field among its siblings, so its selection and history survive rebuilds: required, and never
	 * empty.
	 */
	public final key:String;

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
	/** Sorted, disjoint absolute codepoint foreground ranges for a visible chunk. */
	public final colorRangeProvider:Null<(Int, Int) -> Array<TextColorRange>>;
	/** Backgrounds and underlines in absolute document codepoint coordinates. */
	public final decorationProvider:Null<(Int, Int) -> Array<TextDecoration>>;
	/** Increment when state captured by presentation providers changes. */
	public final presentationRevision:Int;
	/**
	 * Optional controlled selection, read when the field builds (after shared-document synchronization) and after a
	 * delegated edit; null from it imposes none. The field follows a change only through a rebuild, so a provider whose
	 * selection changes on its own reads reactive state, which the field then depends on. Pair it with
	 * `onSelectionChange` to learn the user's moves.
	 */
	public final selectionProvider:Null<Void->Null<TextSelection>>;
	/** Called with the selection after each user edit or caret move, once `onEdit` and `onChange` have run. */
	public final onSelectionChange:Null<TextSelection->Void>;

	/**
	 * Called when an edit or a caret move needs the caret scrolled into view, for a field inside a scroll view of its
	 * own.
	 */
	public final onCaretRevealRequest:Null<Void->Void>;
	/** Additional owner-controlled selections; the primary stays in selectionProvider. */
	public final additionalSelectionProvider:Null<Void->Array<TextSelection>>;
	/** Logical viewport height when an outer scroll container owns scrolling. */
	public final pageHeightProvider:Null<Void->Float>;
	/** True when the application owns undo and redo, typically alongside `onEditIntent`; the field keeps no history. */
	public final historyManagedExternally:Bool;
	/** Optional external viewport scroll; delta uses application layout coordinates. */
	public final onSelectionDragScroll:Null<Float->Bool>;

	/**
	 * Offered each edit before the field makes it; returning true takes it over, for a document owner that applies
	 * edits itself. The field then re-reads `document` (or `value`) and `selectionProvider`; `onEdit` and `onChange`
	 * are not called for an edit taken over.
	 */
	public final onEditIntent:Null<(TextEditIntent, TextEditorLayout) -> Bool>;
	/** Optional aggregate selected text for clipboard copy/cut. */
	public final selectionTextProvider:Null<Void->Null<String>>;
	/** Optional pointer action at the text offset; true consumes normal selection handling. */
	public final onTextPointerDown:Null<Int->UiEvent->Bool>;
	/** Hit-tested pointer movement, independent of selection dragging. */
	public final onTextPointerMove:Null<Int->UiEvent->Void>;
	/** Typed selector classes used by composite fields such as ComboBox. */
	public final classes:Array<String>;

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
	public final onChange:Null<String->Void>;
	/** Called with each edit the field applies to `document`, before `onChange`; requires a `document`. */
	public final onEdit:Null<TextEditTransaction->Void>;
	/** The EditorKit document edited in place of `value`, which other editors may share. */
	public final document:Null<TextDocument>;

	/** Called with the text when the user presses Enter in a single-line field. */
	public final onSubmit:Null<String->Void>;

	/** Called each frame with the editor's state, for an input method debugging panel. */
	public final onDiagnostics:Null<TextEditorDiagnostics->Void>;
	/**
	 * Called after each layout with the caret's bounds in logical screen coordinates, or null when it is clipped out.
	 * Unlike `onCaretRevealRequest`, it reports where the caret is, not that it should be scrolled to.
	 */
	public final onCaretRect:Null<Null<Rect>->Void>;
	/** Called after each layout with the text's geometry, borrowed for this call only, for aligned companion views. */
	public final onLayoutResolved:Null<TextEditorLayout->ResolvedLayoutItem->Void>;
	/** Semantic role override used by composite editable controls. */
	public final semanticRole:AccessibilityRole;
	/** Semantic action capabilities override used by composite editable controls. */
	public final semanticActions:AccessibilityAction;
	/** Semantic states a composite editable control adds, such as a combo box's popup. */
	public final semanticStates:AccessibilityState;
	/** Views the field builds over its content with its style as their parent, such as a combo box's frame. */
	public final overlays:Array<View>;

	/**
	 * A view laid out before the text, inside the field's border and padding, such as a search icon. It is part of the
	 * field, and a press on it edits as a press on the text would, unless it is a `FieldControl`.
	 */
	public final leading:Null<View>;

	/** A view laid out after the text, as `leading` is before it, such as a combo box's toggle. */
	public final trailing:Null<View>;

	/**
	 * A field editing `value`, or `document` when given, which several editors may share; `onEdit` then receives each
	 * transaction. Throws when `key` is empty, or with `onEdit` and no document. Every input is given here, the later ones
	 * by name (`new TextField("name", placeholder: "Name", onSubmit: submit)`); none changes after.
	 */
	public function new(key:String,
			value:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			?label:String,
			?textStyle:TextStyle,
			?textColor:Color,
			multiline:Bool = false,
			?document:TextDocument,
			?onEdit:TextEditTransaction->Void,
			?placeholder:String,
			enabled:Bool = true,
			readOnly:Bool = false,
			followTail:Bool = false,
			?classes:Array<String>,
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
			?onSubmit:String->Void,
			?onSelectionChange:TextSelection->Void,
			?onCaretRect:Null<Rect>->Void,
			?onLayoutResolved:TextEditorLayout->ResolvedLayoutItem->Void,
			?onDiagnostics:TextEditorDiagnostics->Void,
			?onCaretRevealRequest:Void->Void,
			?onSelectionDragScroll:Float->Bool,
			?onEditIntent:(TextEditIntent, TextEditorLayout) -> Bool,
			?onTextPointerDown:Int->UiEvent->Bool,
			?onTextPointerMove:Int->UiEvent->Void,
			?selectionProvider:Void->Null<TextSelection>,
			?additionalSelectionProvider:Void->Array<TextSelection>,
			?selectionTextProvider:Void->Null<String>,
			?colorRangeProvider:(Int, Int) -> Array<TextColorRange>,
			?decorationProvider:(Int, Int) -> Array<TextDecoration>,
			?pageHeightProvider:Void->Float,
			?leading:View,
			?trailing:View) {
		if (key == null || key.isEmpty()) throw "Text fields require a stable key";
		if (onEdit != null && document == null) throw "Transaction callbacks require a shared EditorKit document";
		this.key = key;
		this.value = value == null ? "" : value;
		this.onChange = onChange;
		this.style = style ?? defaultStyle(multiline);
		this.label = label;
		this.textStyle = textStyle;
		this.textColor = textColor;
		this.multiline = multiline;
		this.document = document;
		this.onEdit = onEdit;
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
		this.historyManagedExternally = historyManagedExternally;
		this.presentationRevision = presentationRevision;
		this.semanticRole = semanticRole;
		this.semanticActions = semanticActions == null
			? AccessibilityAction.SetValue | AccessibilityAction.SetSelection : semanticActions;
		this.semanticStates = semanticStates == null ? AccessibilityState.empty() : semanticStates;
		this.overlays = overlays == null ? [] : overlays.copy();
		this.leading = leading;
		this.trailing = trailing;
		this.onSubmit = onSubmit;
		this.onSelectionChange = onSelectionChange;
		this.onCaretRect = onCaretRect;
		this.onLayoutResolved = onLayoutResolved;
		this.onDiagnostics = onDiagnostics;
		this.onCaretRevealRequest = onCaretRevealRequest;
		this.onSelectionDragScroll = onSelectionDragScroll;
		this.onEditIntent = onEditIntent;
		this.onTextPointerDown = onTextPointerDown;
		this.onTextPointerMove = onTextPointerMove;
		this.selectionProvider = selectionProvider;
		this.additionalSelectionProvider = additionalSelectionProvider;
		this.selectionTextProvider = selectionTextProvider;
		this.colorRangeProvider = colorRangeProvider;
		this.decorationProvider = decorationProvider;
		this.pageHeightProvider = pageHeightProvider;
	}

	public function scopeKey():Null<String> return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is TextField)) return false;
		var other:TextField = cast previous;
		if (key != other.key || value != other.value || renderWhitespace != other.renderWhitespace
			|| !haxeon.Equality.equals(whitespaceColor, other.whitespaceColor) || label != other.label
			|| placeholder != other.placeholder || ellipsizeWhenUnfocused != other.ellipsizeWhenUnfocused
			|| multiline != other.multiline || imeAction != other.imeAction || haxeon.Diff.mask(style, other.style) != 0
			|| textStyle != other.textStyle || !haxeon.Equality.equals(textColor, other.textColor)
			|| presentationRevision != other.presentationRevision
			|| historyManagedExternally != other.historyManagedExternally
			|| enabled != other.enabled || readOnly != other.readOnly || followTail != other.followTail
			|| document != other.document || semanticRole != other.semanticRole
			|| semanticActions != other.semanticActions
			|| semanticStates != other.semanticStates || tabWidth != other.tabWidth || wrap != other.wrap
			|| codeWordBoundaries != other.codeWordBoundaries || classes.length != other.classes.length
			|| overlays.length != other.overlays.length || leading != other.leading
			|| trailing != other.trailing) return false;
		for (index in 0...classes.length) if (classes[index] != other.classes[index]) return false;
		for (index in 0...overlays.length) if (overlays[index] != other.overlays[index]) return false;
		// Called while building: inputs, by identity.
		if (colorRangeProvider != other.colorRangeProvider || decorationProvider != other.decorationProvider
			|| selectionProvider != other.selectionProvider
			|| additionalSelectionProvider != other.additionalSelectionProvider) return false;
		// Called on events through the newest description: only whether there is one matters.
		return (onChange == null) == (other.onChange == null) && (onEdit == null) == (other.onEdit == null)
			&& (onSubmit == null) == (other.onSubmit == null)
			&& (onSelectionChange == null) == (other.onSelectionChange == null)
			&& (onCaretRevealRequest == null) == (other.onCaretRevealRequest == null)
			&& (onSelectionDragScroll == null) == (other.onSelectionDragScroll == null)
			&& (onEditIntent == null) == (other.onEditIntent == null)
			&& (selectionTextProvider == null) == (other.selectionTextProvider == null)
			&& (pageHeightProvider == null) == (other.pageHeightProvider == null)
			&& (onTextPointerDown == null) == (other.onTextPointerDown == null)
			&& (onTextPointerMove == null) == (other.onTextPointerMove == null)
			&& (onDiagnostics == null) == (other.onDiagnostics == null)
			&& (onCaretRect == null) == (other.onCaretRect == null)
			&& (onLayoutResolved == null) == (other.onLayoutResolved == null);
	}


	public function body(context:BuildContext):ViewRoot return buildField(context, context.rootId("field"));

	function buildField(context:BuildContext, id:haxeon.ui.core.WidgetId):RenderNode {
		var latest = context.latestOf(this);
		var resolved = context.resolveTextRole(TextRole.Body, TextStyleOverride.fromTextStyle(textStyle));
		var resolvedTextColor = textColor == null ? resolved.textColor : textColor;
		// Typography is immutable; replace the complete paragraph value for this field.
		var paragraph = resolved.paragraphStyle;
		if (tabWidth != null) paragraph = paragraph.withTabWidth(tabWidth);
		paragraph = paragraph.withWrap(wrap == null ? (multiline ? TextWrap.WordCharacter : TextWrap.None) : wrap);
		var stored:State<TextEditorState> = acquireState(context, id, value, resolved.textStyle, paragraph, document);
		var editor:TextEditorState = stored.value;
		// The editor is a mutable resource: the body depends on its version, which every change below bumps.
		editor.version.value;
		var refresh = () -> editor.changed();
		editor.layout.codeWordBoundaries = codeWordBoundaries;
		editor.configureTail(followTail && readOnly);
		if ((!enabled || readOnly) && context.textInput.isOwner(id))
			context.textInput.deactivate(id);
		else if (!readOnly && enabled && editor.focused && !context.textInput.isOwner(id))
			context.textInput.activate(id);
		// A caller's value is adopted when it gives a new description; the body running again for its own state keeps
		// what the user typed.
		var documentChanged = document != null ? editor.syncDocument(document,
			true) : editor.adoptExternal(value, true);
		if (documentChanged) {
			editor.resetCaretBlink(PlatformClock.now());
			if (editor.tailFollowing) editor.scrollToEnd();
		}
		var imposed = selectionProvider == null ? null : selectionProvider();
		if (imposed != null) editor.setAnchoredSelection(imposed, true);
		var additionalSelections = additionalSelectionProvider
			== null ? NoAdditionalSelections : additionalSelectionProvider();
		var hasAdditionalCaret = false;
		for (selection in additionalSelections) {
			if (selection.anchor == selection.focus) hasAdditionalCaret = true;
			if (selection.anchor > editor.documentLength()
				|| selection.focus > editor.documentLength()) throw "Additional selection is outside the document";
		}
		editor.updateStyle(resolved.textStyle, paragraph);
		editor.configurePresentation(colorRangeProvider, decorationProvider, presentationRevision);

		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = new StyleIdentity("text-field", key, key, classes, ["text-field"]);
		var computed = context.resolveStyled(id, identity, style, authored, null);
		if (textColor != null) {
			var edited = computed.edit();
			edited.setColor(StyleProperty.TextColor, textColor, LocalTextColorSource);
			computed = edited.build();
		}
		var nodeStyle = computed.toNodeStyle();
		// Accessories sit in a row with the text, centred across it.
		if (leading != null || trailing != null) {
			nodeStyle.direction = LayoutDirection.LeftToRight;
			nodeStyle.childAlignY = LayoutAlignmentY.Center;
			nodeStyle.childGap = context.theme.tokens.spacingMedium;
		}
		var node = context.createResolvedNode(id, LayoutVisualKind.Box, nodeStyle);
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(semanticRole, label == null ? key : label);
		semantics.setValueSource(editor, editor.documentLength());
		semantics.actions = readOnly ? semanticActions.remove(AccessibilityAction.SetValue) : semanticActions;
		semantics.states |= semanticStates;
		if (readOnly) semantics.states |= AccessibilityState.ReadOnly;
		semantics.textStart = 0;
		semantics.selectionStart = editor.selectionStart;
		semantics.selectionEnd = editor.selectionEnd;
		if (!enabled) semantics.states |= AccessibilityState.Disabled;
		if (editor.focused) semantics.states |= AccessibilityState.Focused;
		if (multiline) semantics.states |= AccessibilityState.Multiline;
		node.semantics = semantics;

		var textNodeStyle = new LayoutStyle {
			width = LayoutAxis.grow(), height = LayoutAxis.grow(), zIndex = 1
		};
		var editorContentStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			clipHorizontal = true,
			clipVertical = multiline
		};
		var editorContent = context.createNode(context.rootId("editor-content"), LayoutVisualKind.Box,
			editorContentStyle);
		var showsPlaceholder = editor.documentLength() == 0 && placeholder != null && !placeholder.isEmpty();
		// Resolve final typography before building custom-paint cache keys so geometryRevision is settled.
		var textNodeTextStyle = editor.textStyle;
		var fontSource = computed.source(StyleProperty.FontSize);
		var letterSource = computed.source(StyleProperty.LetterSpacing);
		if (textStyle == null && fontSource != null && fontSource.layer
			!= "framework") textNodeTextStyle =
			textNodeTextStyle.withFontSize(computed.getNumber(StyleProperty.FontSize));
		if (textStyle == null && letterSource != null && letterSource.layer != "framework") textNodeTextStyle =
			textNodeTextStyle.withLetterSpacing(computed.getNumber(StyleProperty.LetterSpacing));
		var colorSource = computed.source(StyleProperty.TextColor);
		var textNodeColor = showsPlaceholder ? context.theme.tokens.textSecondary : (colorSource != null
			&& colorSource.layer != "framework" ? computed.getColor(StyleProperty.TextColor) : resolvedTextColor);
		if (!showsPlaceholder) {
			editor.updateStyle(textNodeTextStyle, editor.paragraphStyle);
			editor.setRenderColor(textNodeColor);
		}
		var paintTracker = context.resourceState(context.id("paint-tracker"),
			() -> new TextFieldPaintTracker(),
			value -> value.dispose()).value;
		if (paintTracker.lastDecorationProvider != decorationProvider) {
			paintTracker.lastDecorationProvider = decorationProvider;
			paintTracker.decorationProviderVersion++;
		}
		var activeInput = context.textInput.isOwner(id);
		var docRevision = editor.documentRevision();
		var geoRevision = editor.layout.geometryRevision;
		var backgroundNode:Null<RenderNode> = null;
		if (decorationProvider != null) {
			var backgroundStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 0
			};
			var bgNode = context.createNode(context.rootId("editor-background"),
				LayoutVisualKind.Custom,
				backgroundStyle);
			bgNode.hitTestSelf = false;
			var backgroundKey =
				'bg:$docRevision:$geoRevision:$presentationRevision:${paintTracker.decorationProviderVersion}:${editor.scrollOffsetX}:${editor.scrollOffsetY}';
			bgNode.onPaint((canvas, geometry) -> {
				if (!editor.isDisposed()) {
					var visible = geometry.visibleLocalBounds();
					paintTracker.background.record(visible, editor.layout.geometryRevision, editor.scrollOffsetX,
						editor.scrollOffsetY, context.textInput.isOwner(id));
					canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
					editor.layout.paintDecorations(canvas,
						true,
						editor.scrollOffsetY + visible.y,
						editor.scrollOffsetY + visible.y + visible.height,
						editor.scrollOffsetX + visible.x,
						editor.scrollOffsetX + visible.x + visible.width);
				}
			}, backgroundKey);
			backgroundNode = bgNode;
			editorContent.add(bgNode);
		} else {
			paintTracker.background.clear();
		}
		// Unfocused, unselected fields need only their text node. State changes
		// invalidate the frame before selection or caret decoration is painted.
		var showEllipsis = ellipsizeWhenUnfocused && !multiline
			&& !editor.focused && editor.documentLength() > 0 && colorRangeProvider == null
			&& decorationProvider == null;
		var selectionNode:Null<RenderNode> = null;
		if (!showEllipsis && (editor.selectionStart != editor.selectionEnd || additionalSelections.length > 0)) {
			var selectionStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 0
			};
			var selNode = context.createNode(context.rootId("editor-selection"),
				LayoutVisualKind.Custom,
				selectionStyle);
			selNode.hitTestSelf = false;
			var selectionColor = activeInput ? context.theme.textSelection : context.theme.textSelectionInactive;
			var selectionKey =
				'sel:$docRevision:$geoRevision:${editor.scrollOffsetX}:${editor.scrollOffsetY}:${editor.selectionStart}:${editor.selectionEnd}:${editor.selectionAnchorLayoutOffset}:${editor.selectionAnchorAffinity}:${editor.selectionFocusLayoutOffset}:${editor.selectionFocusAffinity}:${colorKey(selectionColor)}:${selectionsKey(additionalSelections, true)}';
			selNode.onPaint((canvas, geometry) -> {
				if (!editor.isDisposed()) {
					var visible = geometry.visibleLocalBounds();
					var active = context.textInput.isOwner(id);
					paintTracker.selection.record(visible, editor.layout.geometryRevision, editor.scrollOffsetX,
						editor.scrollOffsetY, active);
					paintSelection(canvas,
						editor,
						active,
						context.theme,
						additionalSelections,
						editor.scrollOffsetY + visible.y,
						editor.scrollOffsetY + visible.y + visible.height);
				}
			}, selectionKey);
			selectionNode = selNode;
			editorContent.add(selNode);
		} else {
			paintTracker.selection.clear();
		}
		var whitespaceNode:Null<RenderNode> = null;
		if (renderWhitespace != "off") {
			// The painter retains the value independently of the rebuilt node.
			var fieldBackground = node.layout.style.background;
			var whitespaceStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 3
			};
			var wsNode = context.createNode(context.rootId("editor-whitespace"),
				LayoutVisualKind.Custom,
				whitespaceStyle);
			wsNode.hitTestSelf = false;
			var baseNormal = whitespaceColor == null ? context.theme.tokens.textSecondary : whitespaceColor;
			var editorBackground = fieldBackground.compositeOver(context.theme.tokens.surface);
			var selectionFill = activeInput ? context.theme.textSelection : context.theme.textSelectionInactive;
			var selectedWhitespace = haxeon.ui.theme.Theme.contrastingDecoration(baseNormal,
				selectionFill.compositeOver(editorBackground));
			var normalWhitespace = haxeon.ui.theme.Theme.contrastingDecoration(baseNormal, editorBackground);
			var primaryRangeKey = editor.selectionStart == editor.selectionEnd
				? "" : '${editor.selectionStart}-${editor.selectionEnd}';
			var whitespaceKey =
				'ws:$renderWhitespace:$docRevision:$geoRevision:${editor.textStyle.fontSize}:${editor.scrollOffsetX}:${editor.scrollOffsetY}:${colorKey(normalWhitespace)}:${colorKey(selectedWhitespace)}:$primaryRangeKey:${selectionsKey(additionalSelections, true)}';
			wsNode.onPaint((canvas, geometry) -> {
				if (editor.isDisposed()) return;
				var visible = geometry.visibleLocalBounds();
				var active = context.textInput.isOwner(id);
				paintTracker.whitespace.record(visible, editor.layout.geometryRevision, editor.scrollOffsetX,
					editor.scrollOffsetY, active);
				var selections = additionalSelections.copy();
				selections.push(new TextSelection(editor.selectionAnchor, editor.selectionFocus));
				var normal = whitespaceColor == null ? context.theme.tokens.textSecondary : whitespaceColor;
				var wsEditorBackground = fieldBackground.compositeOver(context.theme.tokens.surface);
				var wsSelectionFill = active ? context.theme.textSelection : context.theme.textSelectionInactive;
				var background = wsSelectionFill.compositeOver(wsEditorBackground);
				var selected = haxeon.ui.theme.Theme.contrastingDecoration(normal, background);
				normal = haxeon.ui.theme.Theme.contrastingDecoration(normal, wsEditorBackground);
				canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
				editor.layout.paintWhitespace(canvas,
					renderWhitespace,
					selections,
					normal,
					selected,
					editor.scrollOffsetY + visible.y,
					editor.scrollOffsetY + visible.y + visible.height,
					editor.scrollOffsetX + visible.x,
					editor.scrollOffsetX + visible.x + visible.width);
			}, whitespaceKey);
			whitespaceNode = wsNode;
			editorContent.add(wsNode);
		} else {
			paintTracker.whitespace.clear();
		}
		// Single-line fields use the text node so their full value and theme
		// foreground update together as the editor content changes.
		var useTextNode = showsPlaceholder || (!multiline && colorRangeProvider == null && decorationProvider == null);
		// Absolute nodes paint in their own layers, after flow content: custom glyph content stays above decoration and
		// selection layers, while a separate measurement-only node supplies their shared intrinsic size.
		if (!showsPlaceholder && !useTextNode)
			textNodeStyle.positioning = LayoutPositioning.Absolute;
		var textNode = context.createNode(context.rootId("text"),
			useTextNode ? LayoutVisualKind.Text : LayoutVisualKind.Custom,
			textNodeStyle);
		if (showsPlaceholder && placeholder != null) textNode.layout.text = placeholder;
		else if (useTextNode) textNode.layout.text = editor.layoutText();
		else
			textNode.layout.intrinsicContent = editor.renderContent;
		if (showEllipsis) textNode = new MiddleEllipsisText("inactive-value",
			editor.text,
			false,
			new TextStyleOverride(textNodeTextStyle.font,
			textNodeTextStyle.fontSize,
			textNodeTextStyle.letterSpacing,
			TextWrap.None,
			null,
			null,
			null,
			textNodeColor)).makeNode(context);
		textNode.applyTextComponents(textNodeTextStyle, editor.paragraphStyle, textNodeColor);
		editorContent.add(textNode);
		if (!useTextNode) {
			var measureStyle = new LayoutStyle {
				width = LayoutAxis.grow(), height = LayoutAxis.grow()
			};
			var measureNode = context.createNode(context.rootId("editor-measure"), LayoutVisualKind.Custom,
				measureStyle);
			measureNode.hitTestSelf = false;
			measureNode.layout.intrinsicContent = editor.renderMeasurement;
			editorContent.add(measureNode);
		}
		var paintNode:Null<RenderNode> = null;
		if (editor.focused) {
			var paintStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 2
			};
			var pNode = context.createNode(context.rootId("editor-paint"), LayoutVisualKind.Custom, paintStyle);
			pNode.hitTestSelf = false;
			// Blinking carets must re-run on timer wakeups (which reuse the submitted tree without rebuilding);
			// non-blinking states (read-only focus or non-empty selection without extra carets) cache cleanly.
			var blinksCaret = activeInput && (editor.selectionStart == editor.selectionEnd || hasAdditionalCaret);
			var paintCacheKey:Null<String> = blinksCaret
				? null
				: 'paint:${activeInput ? 1 : 0}:$docRevision:$geoRevision:${editor.scrollOffsetX}:${editor.scrollOffsetY}:${editor.compositionStart}:${editor.compositionEnd}:${colorKey(context.theme.textCaret)}';
			pNode.onPaint((canvas, geometry) -> {
				if (!editor.isDisposed()) {
					var now = PlatformClock.now();
					var active = context.textInput.isOwner(id);
					var visible = geometry.visibleLocalBounds();
					paintTracker.paint.record(visible, editor.layout.geometryRevision, editor.scrollOffsetX,
						editor.scrollOffsetY, active);
					var hasVisibleCaret = paintEditorDecorations(canvas, editor, active, context.theme, now, true,
						additionalSelections, visible);
					if (hasVisibleCaret)
						context.textInput.requestCaretFrameAt(editor.nextCaretBlinkTime(now));
				}
			}, paintCacheKey);
			paintNode = pNode;
			editorContent.add(pNode);
		} else {
			paintTracker.paint.clear();
		}
		var leading = this.leading, trailing = this.trailing;
		if (leading != null) node.add(buildAccessory(context, computed, "leading", leading));
		node.add(editorContent);
		if (trailing != null) node.add(buildAccessory(context, computed, "trailing", trailing));
		if (overlays.length > 0) context.withStyleParent(computed, () -> {
			for (overlay in overlays) node.add(overlay.build(context));
		});

		var refreshState = (revealCaret:Bool = true) -> {
			if (revealCaret) {
				editor.requestCaretReveal();
				var reveal = latest().onCaretRevealRequest;
				if (reveal != null) reveal();
			} else editor.preserveViewport();
			semantics.setValueSource(editor, editor.documentLength());
			semantics.selectionStart = editor.selectionStart;
			semantics.selectionEnd = editor.selectionEnd;
			refresh();
		};
		var updateState = (revealCaret:Bool = true) -> {
			latest().publishSelection(editor);
			refreshState(revealCaret);
		};
		var delegateEdit = function(intent:TextEditIntent):Bool {
			var handler = latest().onEditIntent;
			if (handler == null || !handler(intent, editor.layout)) return false;
			if (document != null) editor.syncDocument(document);
			else editor.syncExternal(latest().value);
			var provider = latest().selectionProvider;
			var imposed = provider == null ? null : provider();
			if (imposed != null) editor.setAnchoredSelection(imposed);
			editor.resetCaretBlink(PlatformClock.now());
			updateState();
			return true;
		};
		var publishTextChange = (previousRevision:Int) -> {
			var field = latest(), edited = field.onEdit, changed = field.onChange;
			if (editor.documentRevision() != previousRevision && editor.lastEditTransaction != null && edited != null)
				edited(editor.lastEditTransaction);
			if (editor.documentRevision() != previousRevision && changed != null) changed(editor.layoutText());
			latest().publishSelection(editor);
			refreshState();
		};

		editorContent.onResolved(geometry -> {
			editor.finishBuildSynchronization();
			editor.configureHistory(!historyManagedExternally);
			if (multiline) {
				editor.updateLayout(geometry.width);
				if (readOnly) {
					// A read-only view keeps what the user scrolled to instead of chasing the caret.
					editor.setViewportWidth(geometry.width);
					editor.setViewportHeight(geometry.height);
					if (editor.tailFollowing && editor.scrollToEnd()) refresh();
				} else if (editor.resolveCaretReveal(geometry.height)) refresh();
			}
			if (!editor.isDisposed()) {
				var resolvedGeoRevision = editor.layout.geometryRevision;
				var resolvedScrollX = editor.scrollOffsetX;
				var resolvedScrollY = editor.scrollOffsetY;
				var resolvedActive = context.textInput.isOwner(id);
				invalidateLayerIfStale(backgroundNode, paintTracker.background, resolvedGeoRevision, resolvedScrollX,
					resolvedScrollY, resolvedActive);
				invalidateLayerIfStale(selectionNode, paintTracker.selection, resolvedGeoRevision, resolvedScrollX,
					resolvedScrollY, resolvedActive);
				invalidateLayerIfStale(whitespaceNode, paintTracker.whitespace, resolvedGeoRevision, resolvedScrollX,
					resolvedScrollY, resolvedActive);
				invalidateLayerIfStale(paintNode, paintTracker.paint, resolvedGeoRevision, resolvedScrollX,
					resolvedScrollY, resolvedActive);
			}
		});
		var drag = context.resourceState(context.id("selection-drag"),
			() -> new SelectionDragController(),
			value -> value.dispose()).value;
		var touchPan:Null<ReadOnlyTouchPanController> = readOnly && multiline
			? context.resourceState(context.id("touch-pan"), () -> new ReadOnlyTouchPanController(),
			value -> value.dispose()).value : null;
		if (touchPan != null) touchPan.configure(context.animations, editor, refresh);
		textNode.onResolved(geometry -> {
			editor.updateLayout(geometry.width);
			drag.layoutResolved();
			var resolvedHandler = latest().onLayoutResolved;
			if (resolvedHandler != null) resolvedHandler(editor.layout, geometry);
			if (multiline && !readOnly
				&& editorContent.resolved != null
				&& editor.resolveCaretReveal((cast editorContent.resolved:ResolvedLayoutItem).height)) refresh();
			latest().syncCursor(editor, context, id, geometry);
		});
		node.on(UiEventKind.Focus, _ -> {
			if (!enabled) return;
			editor.focused = true;
			editor.resetCaretBlink(PlatformClock.now());
			semantics.states |= AccessibilityState.Focused;
			refresh();
			if (!readOnly) context.textInput.activate(id);
			if (textNode.resolved != null) latest().syncCursor(editor, context, id, cast textNode.resolved);
			else latest().publishDiagnostics(editor, context, null);
		});
		var blur = (event:UiEvent) -> {
			if (!editor.focused && !editor.draggingSelection) return;
			editor.breakHistoryGroup();
			editor.focused = false;
			editor.draggingSelection = false;
			editor.cancelPointerClick();
			semantics.states = semantics.states.remove(AccessibilityState.Focused);
			refresh();
			context.textInput.deactivate(id);
			latest().publishDiagnostics(editor, context, null);
		};
		node.on(UiEventKind.Blur, blur);
		node.on(UiEventKind.FocusLost, blur);

		var extendDrag = function(x:Float, y:Float):Void {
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
				updateState(false);
			}
		};
		drag.configure(context.animations, editor, () -> textNode.resolved, extendDrag, delta -> {
			var dragScroll = latest().onSelectionDragScroll;
			var changed = dragScroll == null ? editor.scrollBy(delta) : dragScroll(delta);
			if (changed) refresh();
			return changed;
		});
		node.on(UiEventKind.PointerDown, event -> {
			var pan = touchPan;
			if (pan != null) pan.stopFling();
			var pointerAction = latest().onTextPointerDown;
			if (enabled && pointerAction != null && textNode.resolved != null) {
				var geometry:ResolvedLayoutItem = cast textNode.resolved;
				var point = geometry.viewportToLayout(event.x, event.y);
				var hit = editor.hitTest(point.x - geometry.x + editor.scrollOffsetX,
					point.y - geometry.y + editor.scrollOffsetY);
				if (pointerAction(hit.offset, event)) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}
			if (!enabled || event.button != 0 || textNode.resolved == null) return;
			if (pan != null && (event.data is UiTouchData)) {
				if (pan.tracking && pan.panning && pan.pointer != event.pointerId) return;
				pan.begin(event.pointerId, event.x, event.y);
				return;
			}
			event.capturePointer();
			var geometry:ResolvedLayoutItem = cast textNode.resolved;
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
			if (changed) updateState(false);
			editor.draggingSelection = true;
			event.preventDefault();
		});
		node.on(UiEventKind.PointerMove, event -> {
			var pointerMove = latest().onTextPointerMove;
			if (enabled && pointerMove != null && textNode.resolved != null) {
				var geometry:ResolvedLayoutItem = cast textNode.resolved;
				var point = geometry.viewportToLayout(event.x, event.y);
				var hit = editor.hitTest(point.x - geometry.x + editor.scrollOffsetX,
					point.y - geometry.y + editor.scrollOffsetY);
				pointerMove(hit.offset, event);
			}
			var pan = touchPan;
			if (enabled && pan != null && pan.tracking && pan.pointer == event.pointerId) {
				var allowX = editor.paragraphStyle.wrap == TextWrap.None;
				if (!pan.panning) {
					if (event.defaultPrevented) {
						pan.tracking = false;
						return;
					}
					var movedX = event.x - pan.startX;
					var movedY = event.y - pan.startY;
					if (movedX * movedX + movedY * movedY < ReadOnlyTouchPanController.TouchSlop
						* ReadOnlyTouchPanController.TouchSlop) return;
					var canX = allowX && editor.maxScrollX() > 0.0;
					var canY = editor.maxScrollY() > 0.0;
					var absX = movedX.abs();
					var absY = movedY.abs();
					var claims = (canX && canY) || (canY && absY >= absX) || (canX && absX >= absY);
					if (!claims) {
						pan.tracking = false;
						return;
					}
					pan.panning = true;
					pan.lastX = event.x;
					pan.lastY = event.y;
					pan.velocity.reset();
					pan.velocity.add(PlatformClock.now(), event.x, event.y);
					event.capturePointer();
					event.preventDefault();
					return;
				}
				var deltaX = allowX ? pan.lastX - event.x : 0.0;
				var deltaY = pan.lastY - event.y;
				pan.lastX = event.x;
				pan.lastY = event.y;
				pan.velocity.add(PlatformClock.now(), event.x, event.y);
				var movedX = deltaX != 0.0 && editor.scrollByX(deltaX);
				var movedY = deltaY != 0.0 && scrollReadOnly(editor, deltaY);
				if (movedX || movedY) refresh();
				event.preventDefault();
				return;
			}
			if (!enabled || !editor.draggingSelection || textNode.resolved == null) return;
			editor.cancelPointerClickIfMoved(event.x, event.y);
			extendDrag(event.x, event.y);
			drag.update(event.x, event.y);
		});
		node.on(UiEventKind.PointerUp, event -> {
			var pan = touchPan;
			if (pan != null && pan.tracking && pan.pointer == event.pointerId) {
				var wasPanning = pan.panning;
				pan.tracking = false;
				pan.panning = false;
				if (wasPanning) {
					var now = PlatformClock.now();
					pan.velocity.add(now, event.x, event.y);
					pan.velocity.compute(now);
					var allowX = editor.paragraphStyle.wrap == TextWrap.None;
					pan.startFling(allowX ? -pan.velocity.velocityX : 0.0, -pan.velocity.velocityY,
						allowX,
						true);
					event.preventDefault();
				}
				return;
			}
			drag.stop();
			editor.completePointerClick(event.x, event.y);
			editor.draggingSelection = false;
		});
		node.on(UiEventKind.PointerCancel, event -> {
			var pan = touchPan;
			if (pan != null && pan.tracking && pan.pointer == event.pointerId) {
				pan.tracking = false;
				pan.panning = false;
				return;
			}
			drag.stop();
			editor.cancelPointerClick();
			editor.draggingSelection = false;
		});

		var handleKey = (event:UiEvent) -> {
			if (!enabled) return;
			// Ctrl+Alt arrows belong to application navigation, including its
			// Shift variant. Leave them unconsumed for the command route.
			if ((event.modifiers & (UiModifier.Control | UiModifier.Alt)) == (UiModifier.Control | UiModifier.Alt)
				&& (event.key == UiKey.Left
				|| event.key == UiKey.Right || event.key == UiKey.Up || event.key == UiKey.Down)) return;
			var extend = event.modifiers.contains(UiModifier.Shift);
			var command = (event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super));
			if (command && (event.key == UiKey.Z || event.key == UiKey.Y)) {
				if (historyManagedExternally) return;
				var previousRevision = editor.documentRevision();
				var changed = !readOnly && (event.key == UiKey.Y || extend ? editor.redo() : editor.undo());
				if (changed) publishTextChange(previousRevision);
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
				var consumed = event.key
					== UiKey.Backspace
					? delegateEdit(wordNavigation ? DeleteWordBackward(macWordNavigation) : DeleteBackward)
					: event.key == UiKey.Delete ? delegateEdit(wordNavigation ? DeleteWordForward(macWordNavigation)
					: DeleteForward) : event.key == UiKey.Enter && multiline ? delegateEdit(Insert("\n")) : false;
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
				&& !event.modifiers.contains(UiModifier.Alt))) changed = editor.selectAll();
			else if (command && event.key == UiKey.C) latest().copyCurrentSelection(context, editor);
			else if (command && event.key == UiKey.X) {
				latest().copyCurrentSelection(context, editor);
				if (!readOnly && delegateEdit(Insert(""))) {
					event.preventDefault();
					return;
				}
				if (!readOnly) {
					changed = editor.replace(editor.selectionStart, editor.selectionEnd, "");
					textEdited = true;
				}
			} else if (command && event.key == UiKey.V) {
				if (readOnly) handled = false;
				else context.clipboard.readText(answer -> {
					// Nothing pastes when the platform has no text for it, or refused.
					var pasted = switch answer {
						case Ok(text): text;
						case Err(_): return;
					};
					if (editor.isDisposed() || !editor.focused) return;
					if (delegateEdit(Paste(pasted))) return;
					var beforePaste = editor.documentRevision();
					if (editor.insert(pasted, TextEditorHistoryKind.Paste)) {
						editor.resetCaretBlink(PlatformClock.now());
						publishTextChange(beforePaste);
					}
				});
			}
			#if (mac || ios)
			else if (event.modifiers.contains(UiModifier.Super)
				&& event.key == UiKey.Left) changed = editor.moveCaretToLineBoundary(false,
				extend);
			else if (event.modifiers.contains(UiModifier.Super)
				&& event.key == UiKey.Right) changed = editor.moveCaretToLineBoundary(true,
				extend);
			#end
			else if (wordNavigation && event.key == UiKey.Left) changed = editor.moveCaretByWord(
				-1,
				extend,
				macWordNavigation);
			else if (wordNavigation && event.key == UiKey.Right) changed = editor.moveCaretByWord(1,
				extend,
				macWordNavigation);
			else if (wordNavigation && event.key == UiKey.Up) changed = editor.moveCaretByParagraph(
				-1,
				extend,
				macWordNavigation);
			else if (wordNavigation && event.key == UiKey.Down) changed = editor.moveCaretByParagraph(1,
				extend,
				macWordNavigation);
			else if (multiline
				&& event.key == UiKey.PageUp) changed = editor.moveCaretVertically(latest().pageStep(editor,
				editorContent, -1),
				extend);
			else if (multiline
				&& event.key == UiKey.PageDown) changed = editor.moveCaretVertically(latest().pageStep(editor,
				editorContent, 1),
				extend);
			else if (multiline && event.key == UiKey.Up) changed = editor.moveCaretVertically(-1, extend);
			else if (multiline && event.key == UiKey.Down) changed = editor.moveCaretVertically(1, extend);
			#if (mac || ios)
			else if (event.modifiers.contains(UiModifier.Super) && event.key == UiKey.Up) changed = editor.placeCaret(0,
				extend);
			else if (event.modifiers.contains(UiModifier.Super)
				&& event.key == UiKey.Down) changed = editor.placeCaret(editor.documentLength(),
				extend);
			#end
			else if (event.key == UiKey.Left) changed = editor.moveCaret(-1, extend);
			else if (event.key == UiKey.Right) changed = editor.moveCaret(1, extend);
			else if (event.key == UiKey.Home) changed = multiline && !command ? editor.moveCaretToLineBoundary(false,
				extend) : editor.placeCaret(0,
				extend);
			else if (event.key == UiKey.End) changed = multiline && !command ? editor.moveCaretToLineBoundary(true,
				extend) : editor.placeCaret(editor.documentLength(),
				extend);
			else if (event.key == UiKey.Backspace) {
				if (readOnly) handled = false;
				else {
					changed = wordNavigation ? editor.deleteWord(-1, macWordNavigation) : editor.deleteBackward();
					textEdited = true;
				}
			} else if (event.key == UiKey.Delete) {
				if (readOnly) handled = false;
				else {
					changed = wordNavigation ? editor.deleteWord(1, macWordNavigation) : editor.deleteForward();
					textEdited = true;
				}
			} else if (event.key == UiKey.Enter) {
				if (multiline) {
					if (readOnly) handled = false;
					else {
						changed = editor.insert("\n");
						textEdited = true;
					}
				} else {
					var submit = latest().onSubmit;
					if (submit != null) submit(editor.layoutText());
				}
			} else handled = false;
			if (changed) {
				if (textEdited) publishTextChange(previousRevision);
				else updateState(!(command && event.key == UiKey.A));
			}
			if (handled) {
				editor.resetCaretBlink(PlatformClock.now());
				event.preventDefault();
			} else if (!readOnly && !command && event.key.rawValue >= 32 && event.key.rawValue <= 96) {
				// The character itself arrives through the separate text-input event.
				event.markHandled();
			}
		};
		node.on(UiEventKind.KeyDown, handleKey);
		node.on(UiEventKind.KeyRepeat, handleKey);

		if (multiline && readOnly) node.on(UiEventKind.Scroll, event -> {
			var pan = touchPan;
			if (pan != null) pan.stopFling();
			var movedX = editor.paragraphStyle.wrap == TextWrap.None && event.deltaX != 0.0
				&& editor.scrollByX(event.deltaX);
			var movedY = scrollReadOnly(editor, event.deltaY);
			if (movedX || movedY) {
				refresh();
				event.stopPropagation();
			}
		});

		node.on(UiEventKind.TextInput, event -> {
			var text = event.text;
			if (text == null) return;
			if (enabled && !readOnly && delegateEdit(Insert(text))) return;
			var previousRevision = editor.documentRevision();
			if (enabled && !readOnly && editor.insert(text)) {
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(previousRevision);
			}
		});
		node.on(UiEventKind.TextEdit, event -> {
			if (!enabled || readOnly || event.data == null) return;
			var edit:TextEdit = cast event.data;
			// Windows sends Backspace/Delete as both a key event and a text-edit
			// transaction. handleKey owns deletion; applying this transaction too
			// would delete a second character, potentially at a stale native caret.
			#if !wasm
			if (Environment.operatingSystem() == OperatingSystem.Windows
				&& edit.action == TextEditAction.Delete) return;
			#end
			var previousRevision = editor.documentRevision();
			if (editor.applyTextEdit(edit)) {
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(previousRevision);
			}
		});
		node.on(UiEventKind.AccessibilitySetValue, event -> {
			var previousRevision = editor.documentRevision();
			var text = event.text ?? "";
			if (enabled && !readOnly && editor.replace(0, editor.documentLength(), text)) {
				editor.resetCaretBlink(PlatformClock.now());
				publishTextChange(previousRevision);
			}
		});
		node.on(UiEventKind.AccessibilitySetSelection, event -> {
			if (!enabled || event.data == null) return;
			var request:AccessibilityActionData = cast event.data;
			if (editor.setSelection(request.selectionStart, request.selectionEnd)) {
				editor.resetCaretBlink(PlatformClock.now());
				updateState();
			}
		});
		return node;
	}

	/** Publishes the focused caret and visible text-input geometry. */
	function syncCursor(editor:TextEditorState,
			context:BuildContext,
			id:haxeon.ui.core.WidgetId,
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
		var caretRect = new Rect(screenTopX.min(screenBottomX),
			screenTopY.min(screenBottomY),
			absolute(screenBottomX - screenTopX).max(1.0),
			absolute(screenBottomY - screenTopY).max(1.0));
		var caretHandler = onCaretRect;
		if (caretHandler != null) {
			var clip = geometry.clipBounds;
			var visible = geometry.visible && caretRect.x < clip.x + clip.width
				&& caretRect.x + caretRect.width > clip.x
				&& caretRect.y < clip.y + clip.height && caretRect.y + caretRect.height > clip.y;
			caretHandler(visible ? caretRect : null);
		}
		// Passing an optional value to a listener is an escape boundary; avoid it when no listener exists.
		if (onDiagnostics != null) publishDiagnostics(editor, context, caretRect);
		if (!editor.focused
			|| !context.textInput.isOwner(id) || context.platformSurface == null || context.platformSurface.isDisposed()
			|| (context.textInput.platformChecked && !context.textInput.platformSupported)) return;
		// The field can be document-sized inside an ancestor ScrollView. Its
		// content height is not the viewport: only publish geometry inside
		// the resolved ancestor clip, converted back into local text space.
		var visible = geometry.visibleLocalBounds();
		var visibleTop = editor.scrollOffsetY + visible.y;
		var visibleBottom = visibleTop + visible.height;
		// The selection is reported clamped into the text-input window, and its rectangles must lie within what
		// is reported: those reaching past a clamped edge are left out.
		var window = editor.surroundingText(2048, 2048);
		var selectionGeometry:Array<TextRangeRect> = [];
		if (window.selectionStart != window.selectionEnd)
			for (rect in editor.layout.selectionRangeRects(editor.anchorPosition(),
				editor.focusPosition(),
				visibleTop,
				visibleBottom)) if (rect.start >= window.selectionStart
				&& rect.end <= window.selectionEnd) selectionGeometry.push(transformTextRangeRect(rect,
				geometry,
				transform,
				editor.scrollOffsetY,
				editor.scrollOffsetX));
		var compositionGeometry:Array<TextRangeRect> = [];
		for (rect in editor.compositionRangeRects(visibleTop,
			visibleBottom)) compositionGeometry.push(transformTextRangeRect(rect,
			geometry,
			transform,
			editor.scrollOffsetY,
			editor.scrollOffsetX));
		context.textInput.update(window,
			editor.documentLength(),
			window.selectionStart,
			window.selectionEnd,
			editor.compositionStart,
			editor.compositionEnd,
			nativekit.ffi.NativeKitTypes.TextInputType.Text,
			multiline
			? nativekit.ffi.NativeKitTypes.TextInputFlags.Multiline
			: nativekit.ffi.NativeKitTypes.TextInputFlags.empty(),
			caretRect,
			selectionGeometry,
			compositionGeometry,
			imeAction);
	}

	function publishSelection(editor:TextEditorState):Void {
		var handler = onSelectionChange;
		if (handler != null) handler(new TextSelection(editor.selectionAnchor,
			editor.selectionFocus,
			editor.selectionAnchorAffinity,
			editor.selectionFocusAffinity));
	}

	function copyCurrentSelection(context:BuildContext, editor:TextEditorState):Bool {
		if (selectionTextProvider != null) {
			var selectedText = selectionTextProvider();
			if (selectedText == null) return false;
			context.clipboard.writeText(selectedText);
		} else {
			if (editor.selectionStart == editor.selectionEnd) return false;
			copySelection(context.clipboard, editor);
		}
		return true;
	}

	function publishDiagnostics(editor:TextEditorState, context:BuildContext, caretRect:Null<Rect>):Void {
		// The handler is read once: building the report calls into the editor, which may replace it.
		var diagnostics = onDiagnostics;
		if (diagnostics == null) return;
		var compositionText = editor.compositionStart >= 0
			&& editor.compositionEnd >= editor.compositionStart
			? editor.documentOffsets().sliceCodepoints(editor.compositionStart,
			editor.compositionEnd) : "";
		diagnostics(new TextEditorDiagnostics(key,
			label == null ? key : label,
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
		var height = pageHeightProvider
			!= null ? pageHeightProvider() : editorContent.resolved == null
			? 0.0 : (cast editorContent.resolved:ResolvedLayoutItem)
			.height;
		var caret = editor.layout.caretAt(editor.selectionFocusLayoutOffset, editor.selectionFocusAffinity);
		var lineHeight = editor.layout.paragraphStyle.lineHeight;
		var step = lineHeight == null ? (caret.descender - caret.ascender).abs() : lineHeight;
		// Keep one line of overlap between consecutive pages.
		return direction
			* (height.isFinite() && height > 0 ? ((height / step.max(1.0)).floor() - 1).max(1).toInt() : 1);
	}

	/** Applies a wheel delta and re-pins to the tail when the view reaches the end again. */
	static function scrollReadOnly(editor:TextEditorState, deltaY:Float):Bool {
		var changed = editor.scrollBy(deltaY);
		if (changed) editor.updateTailFollowing();
		return changed;
	}

	static function acquireState(context:BuildContext,
			id:haxeon.ui.core.WidgetId,
			value:String,
			textStyle:TextStyle,
			paragraphStyle:ParagraphStyle,
			document:Null<TextDocument>):State<TextEditorState> {
		if (context.fonts == null
			|| context.fonts.isDisposed()) throw "Text fields require fonts on their build context";
		if (context.stateStore.contains(id)) return context.existingState(id);
		var fonts = context.fonts;
		return context.resourceState(id, () -> {
			return new TextEditorState(cast fonts, value, textStyle, paragraphStyle, document);
		}, (editor:TextEditorState) -> {
			editor.dispose();
		});
	}

	static function copySelection(clipboard:haxeon.ui.core.ClipboardService, editor:TextEditorState):Void {
		if (editor.selectionStart != editor.selectionEnd)
			clipboard.writeText(editor.documentOffsets().sliceCodepoints(editor.selectionStart,
				editor.selectionEnd));
	}

	static function paintSelection(canvas:Canvas,
			editor:TextEditorState,
			active:Bool,
			theme:haxeon.ui.theme.Theme,
			additional:Array<TextSelection>,
			minY:Float,
			maxY:Float):Void {
		canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
		for (selection in additional)
			for (rect in editor.layout.selectionRects(new TextPosition(selection.anchor, selection.anchorAffinity),
				new TextPosition(selection.focus, selection.focusAffinity),
				minY,
				maxY)) canvas.fillRectIfPositive(rect,
				active ? theme.textSelection : theme.textSelectionInactive);
		if (editor.selectionStart != editor.selectionEnd) {
			for (rect in editor.layout.selectionRects(editor.anchorPosition(),
				editor.focusPosition(), minY, maxY)) canvas.fillRectIfPositive(rect,
				active ? theme.textSelection : theme.textSelectionInactive);
		}
	}

	static function paintEditorDecorations(canvas:Canvas,
			editor:TextEditorState,
			active:Bool,
			theme:haxeon.ui.theme.Theme,
			timeSeconds:Float,
			showCaret:Bool = true,
			?additional:Array<TextSelection>,
			?visibleLocal:Rect):Bool {
		var hasVisibleArea = visibleLocal == null || (visibleLocal.width > 0.0 && visibleLocal.height > 0.0);
		if (!hasVisibleArea) return false;
		var hasCull = visibleLocal != null;
		var minX = visibleLocal == null ? 0.0 : editor.scrollOffsetX + visibleLocal.x;
		var minY = visibleLocal == null ? 0.0 : editor.scrollOffsetY + visibleLocal.y;
		var maxX = visibleLocal == null ? 0.0 : minX + visibleLocal.width;
		var maxY = visibleLocal == null ? 0.0 : minY + visibleLocal.height;
		var translated = false;
		var ensureTranslated = () -> {
			if (!translated && (editor.scrollOffsetX != 0.0 || editor.scrollOffsetY != 0.0)) {
				canvas.translate(-editor.scrollOffsetX, -editor.scrollOffsetY);
				translated = true;
			}
		};
		if (active && editor.compositionStart >= 0 && editor.compositionStart != editor.compositionEnd) {
			for (rect in editor.compositionRects()) {
				var y = rect.y + rect.height - 1.0;
				if (!hasCull || rectsOverlap(rect.x, y, rect.width, 1.0, minX, minY, maxX, maxY)) {
					ensureTranslated();
					canvas.fillRectIfPositive(new Rect(rect.x, y, rect.width, 1.0),
						Color.rgba(0.95, 0.75, 0.24, 1.0));
				}
			}
		}
		var caretBlinkOn = showCaret && active && editor.isCaretVisible(timeSeconds);
		var anyCaretInView = false;
		if (showCaret && active && additional != null) {
			for (selection in additional) if (selection.anchor == selection.focus) {
				var caret = editor.layout.caretAt(selection.focus, selection.focusAffinity);
				var topX = caret.x + caret.ascender * caret.slope;
				var bottomX = caret.x + caret.descender * caret.slope;
				var x = topX.min(bottomX);
				var y = caret.y + caret.ascender.min(caret.descender);
				var width = absolute(bottomX - topX).max(1.0);
				var height = absolute(caret.descender - caret.ascender).max(1.0);
				if (!hasCull || rectsOverlap(x, y, width, height, minX, minY, maxX, maxY)) {
					anyCaretInView = true;
					if (caretBlinkOn) {
						ensureTranslated();
						canvas.fillRectIfPositive(new Rect(x, y, width, height), theme.textCaret);
					}
				}
			}
		}
		if (showCaret && active && editor.selectionStart == editor.selectionEnd) {
			var caret = editor.layout.caretAt(editor.selectionFocusLayoutOffset, editor.selectionFocusAffinity);
			var topX = caret.x + caret.ascender * caret.slope;
			var topY = caret.y + caret.ascender;
			var bottomX = caret.x + caret.descender * caret.slope;
			var bottomY = caret.y + caret.descender;
			var x = topX.min(bottomX);
			var y = topY.min(bottomY);
			var width = absolute(bottomX - topX).max(1.0);
			var height = absolute(bottomY - topY).max(1.0);
			if (!hasCull || rectsOverlap(x, y, width, height, minX, minY, maxX, maxY)) {
				anyCaretInView = true;
				if (caretBlinkOn) {
					ensureTranslated();
					canvas.fillRectIfPositive(new Rect(x, y, width, height), theme.textCaret);
				}
			}
		}
		return anyCaretInView;
	}

	static inline function rectsOverlap(x:Float, y:Float, width:Float, height:Float,
			minX:Float, minY:Float, maxX:Float, maxY:Float):Bool
		return x + width > minX && x < maxX && y + height > minY && y < maxY;

	static function invalidateLayerIfStale(node:Null<RenderNode>, snapshot:PaintLayerSnapshot,
			geometryRevision:Int, scrollOffsetX:Float, scrollOffsetY:Float, active:Bool):Void {
		if (node == null || !snapshot.hasSnapshot) return;
		var resolved = node.resolved;
		if (resolved == null) return;
		if (!snapshot.matches(resolved.visibleLocalBounds(), geometryRevision, scrollOffsetX, scrollOffsetY, active))
			node.invalidatePaint();
	}

	static function colorKey(color:Color):String
		return '${color.red},${color.green},${color.blue},${color.alpha}';

	static function selectionsKey(selections:Array<TextSelection>, nonEmptyOnly:Bool):String {
		if (selections.length == 0) return "";
		var buf = new StringBuf();
		for (selection in selections) {
			if (nonEmptyOnly) {
				if (selection.anchor == selection.focus) continue;
				buf.add(selection.anchor.min(selection.focus));
				buf.add("-");
				buf.add(selection.anchor.max(selection.focus));
				buf.add(",");
			} else {
				buf.add(selection.anchor);
				buf.add(":");
				buf.add(selection.anchorAffinity);
				buf.add("-");
				buf.add(selection.focus);
				buf.add(":");
				buf.add(selection.focusAffinity);
				buf.add(",");
			}
		}
		return buf.toString();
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
		return new TextRangeRect(rect.start, rect.end, minX, minY, maxX - minX, maxY - minY, rect.visualLeftIsStart);
	}

	/** Builds an accessory with the field's style as its parent. */
	static function buildAccessory(context:BuildContext, computed:ComputedStyle, slot:String, view:View):ViewRoot
		return context.withStyleParent(computed, () -> context.withScope(new Key(slot), () -> view.build(context)));

	/**
	 * The box a field has when it is given no style, a new one each call: 240 wide, 40 high (120 when `multiline`), padded,
	 * with rounded corners and clipped across. A caller changes what it means and passes the result as the field's `style`.
	 */
	public static function defaultStyle(multiline:Bool = false):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.fixed(240.0),
			height = LayoutAxis.fixed(multiline ? 120.0 : 40.0),
			padding = new Insets(10.0, 8.0, 10.0, 8.0)
		};
		result.radiusTopLeft = result.radiusTopRight = 5.0;
		result.radiusBottomLeft = result.radiusBottomRight = 5.0;
		result.clipHorizontal = true;
		return result;
	}
}

/**
 * An accessory of a text field that is a control of its own, such as a combo box's toggle: the events the field acts on
 * stop at it, so a press, a key or text on it does not place the caret, edit or submit, and its focus and activation are
 * not the editor's. A scroll still reaches the field.
 */
class FieldControl implements View {
	static final STOPS = [
		UiEventKind.PointerDown, UiEventKind.PointerMove, UiEventKind.PointerUp, UiEventKind.PointerCancel,
		UiEventKind.KeyDown, UiEventKind.KeyRepeat, UiEventKind.TextInput, UiEventKind.TextEdit, UiEventKind.Activate,
		UiEventKind.AccessibilitySetValue, UiEventKind.AccessibilitySetSelection, UiEventKind.Focus, UiEventKind.Blur,
		UiEventKind.FocusLost
	];

	/** The control. */
	public final control:View;

	/** `control` as an accessory of a text field. */
	public function new(control:View)
		this.control = control;

	public function body(context:BuildContext):ViewRoot {
		var modifier = new RootModifier();
		for (kind in STOPS)
			modifier.on(kind, event -> event.stopPropagation());
		return context.build(control, modifier);
	}
}

/** Single-finger touch pan and exponential inertial fling for read-only multiline text fields. */
private class ReadOnlyTouchPanController implements Animation implements Disposable implements BuildCallbacks {
	public static inline var TouchSlop:Float = 8.0;

	public var tracking:Bool = false;
	public var panning:Bool = false;
	public var pointer:Int = 0;
	public var startX:Float = 0.0;
	public var startY:Float = 0.0;
	public var lastX:Float = 0.0;
	public var lastY:Float = 0.0;
	public final velocity:VelocityTracker = new VelocityTracker();

	var flingX:Float = 0.0;
	var flingY:Float = 0.0;
	var scheduler:Null<AnimationScheduler> = null;
	var handle:Null<AnimationHandle> = null;
	var editor:Null<TextEditorState> = null;
	var onRefresh:Null<Void->Void> = null;

	public function new() {}

	public function configure(scheduler:AnimationScheduler, editor:TextEditorState,
			@:escaping onRefresh:Void->Void):Void {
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
		if (current != null) current.cancel();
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

/** Last painted viewport and layout state for one custom-paint layer of a TextField. */
private class PaintLayerSnapshot {
	public var hasSnapshot:Bool = false;
	var visibleX:Float = 0.0;
	var visibleY:Float = 0.0;
	var visibleWidth:Float = 0.0;
	var visibleHeight:Float = 0.0;
	var geometryRevision:Int = -1;
	var scrollOffsetX:Float = 0.0;
	var scrollOffsetY:Float = 0.0;
	var active:Bool = false;

	public function new() {}

	public function record(visible:Rect, geometryRevision:Int, scrollOffsetX:Float, scrollOffsetY:Float,
			active:Bool):Void {
		hasSnapshot = true;
		visibleX = visible.x;
		visibleY = visible.y;
		visibleWidth = visible.width;
		visibleHeight = visible.height;
		this.geometryRevision = geometryRevision;
		this.scrollOffsetX = scrollOffsetX;
		this.scrollOffsetY = scrollOffsetY;
		this.active = active;
	}

	public function matches(visible:Rect, geometryRevision:Int, scrollOffsetX:Float, scrollOffsetY:Float,
			active:Bool):Bool {
		return !hasSnapshot
			|| (visibleX == visible.x && visibleY == visible.y && visibleWidth == visible.width
			&& visibleHeight == visible.height && this.geometryRevision == geometryRevision
			&& this.scrollOffsetX == scrollOffsetX && this.scrollOffsetY == scrollOffsetY
			&& this.active == active);
	}

	public function clear():Void {
		hasSnapshot = false;
	}
}

/** Persistent paint-invalidation state across TextField rebuilds. */
private class TextFieldPaintTracker implements Disposable implements BuildCallbacks {
	public var lastDecorationProvider:Null<(Int, Int) -> Array<TextDecoration>> = null;
	public var decorationProviderVersion:Int = 0;
	public final background = new PaintLayerSnapshot();
	public final selection = new PaintLayerSnapshot();
	public final whitespace = new PaintLayerSnapshot();
	public final paint = new PaintLayerSnapshot();

	public function new() {}

	public function releaseBuild():Void {
		lastDecorationProvider = null;
		background.clear();
		selection.clear();
		whitespace.clear();
		paint.clear();
	}

	public function dispose():Void {
		releaseBuild();
	}
}
