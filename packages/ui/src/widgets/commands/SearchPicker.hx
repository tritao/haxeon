package haxeon.ui.widgets.commands;

import haxeon.ui.Length;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.text.TextField;

/** Search input and virtualized results with input-owned keyboard focus. Retain across builds. */
struct SearchPicker implements Stateful<SearchPickerState> implements Equatable {
	/** The kind of component it is, "search-picker". */
	public static final Kind = StyleType("search-picker");

	/** The results, query and selection. */
	public final model:SearchPickerModel;

	/**
	 * Builds a result row from the context, its index, whether it is selected and hovered, and a revision that changes
	 * when tooltips should close.
	 */
	public final buildRow:(BuildContext, Int, Bool, Bool, Int) -> View;

	/** Called when the user dismisses the picker, by Escape or a click outside. */
	public final onDismiss:() -> Void;

	/** Called after the query or selection changes, so the owner rebuilds. */
	public final onChanged:() -> Void;

	/** Its width, in logical pixels. */
	public final width:Float;

	/** The height of every result row. */
	public final rowHeight:Float;

	/** The tallest the result list grows before it scrolls. */
	public final maxListHeight:Float;

	/** Its left edge, unless `centered`. */
	public final x:Float;

	/** Its top edge. */
	public final y:Float;

	/** Whether it is centered horizontally in the viewport. */
	public final centered:Bool;

	/** The search field's accessible name. */
	public final label:String;

	/** The hint in the search field while it is empty. */
	public final placeholder:String;

	/** Text shown before the query in the search field, such as a mode marker. */
	public final prefix:String;

	/** Shown when there are no results. */
	public final emptyText:String;
	/** Keeps the whole query selected until the user edits it or moves the caret, so typing replaces a value the owner filled in. */
	public final selectQuery:Bool;

	/** Whether it keeps keyboard focus within itself. */
	public final modal:Bool;

	/** Whether the rest of the UI is dimmed behind it. */
	public final dimBackdrop:Bool;

	/** Whether it is drawn as a menu surface, with its border and shadow. */
	public final menuSurface:Bool;

	/** Its stacking order among overlays. */
	public final layerZIndex:Int;

	/**
	 * A picker over `model`'s results, `buildRow` building each. Throws when there is no model or
	 * row builder.
	 */
	public function new(model:SearchPickerModel,
			escaping buildRow:(BuildContext, Int, Bool, Bool, Int) -> View,
			escaping onDismiss:() -> Void,
			escaping onChanged:() -> Void,
			width:Float = 480,
			rowHeight:Float = 32,
			maxListHeight:Float = 360,
			x:Float = 0,
			y:Float = 10,
			centered:Bool = true,
			label:String = "Search",
			placeholder:String = "Search",
			prefix:String = "",
			emptyText:String = "No matching results",
			selectQuery:Bool = false,
			modal:Bool = true,
			dimBackdrop:Bool = false,
			menuSurface:Bool = true,
			layerZIndex:Int = 0) {
		if (model == null
			|| buildRow == null) {
			throw Exception("SearchPicker requires a model and a row builder");
		}
		this.model = model;
		this.buildRow = buildRow;
		this.onDismiss = onDismiss;
		this.onChanged = onChanged;
		this.width = width;
		this.rowHeight = rowHeight;
		this.maxListHeight = maxListHeight;
		this.x = x;
		this.y = y;
		this.centered = centered;
		this.label = label;
		this.placeholder = placeholder;
		this.prefix = prefix;
		this.emptyText = emptyText;
		this.selectQuery = selectQuery;
		this.modal = modal;
		this.dimBackdrop = dimBackdrop;
		this.menuSurface = menuSurface;
		this.layerZIndex = layerZIndex;
	}

	public function kind():StyleType
		return Kind;

	/** Never equal: its row builder reads the caller's state as it is now. */
	public function equals(other:SearchPicker):Bool
		return false;

	/** Never: the model may have changed in place, so each description builds the picker again. */
	public function createState(context:BuildContext):SearchPickerState
		return SearchPickerState(selectQuery);

	public function body(context:BuildContext, state:SearchPickerState):ViewRoot {
		var tokens = context.theme.tokens;
		var actualWidth = width.min(context.viewportWidth - 24).max(1);
		var listHeight =
			rowHeight.max(model.count() * rowHeight).min(rowHeight.max(maxListHeight.min(context.viewportHeight - 80)));
		var query = model.query(), selected = model.selectedIndex();
		if (state.previousSelection != selected || state.previousQuery != query) state.tooltipDismissRevision++;
		var geometryChanged = state.previousRowHeight != rowHeight || state.previousListHeight != listHeight;
		if (state.previousQuery != query) {
			state.scroll.jumpTo(0, 0);
			state.hovered = -1;
		}
		// Layout scrolls the selected row into view against the list's height it then has.
		if (state.previousSelection != selected || state.previousQuery != query || geometryChanged)
			state.scroll.revealRange(true, selected * rowHeight, (selected + 1) * rowHeight);
		state.previousQuery = query;
		state.previousSelection = selected;
		state.previousRowHeight = rowHeight;
		state.previousListHeight = listHeight;
		var inputStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(34),
			padding = Insets(8, 4, 8, 4),
			background = tokens.surfaceSunken
		};
		// The field reads its selection provider again right after an edit, before the next build: the provider stops
		// imposing the selection at once, or the first typed character is selected and replaced by the second ("builds"
		// became "uilds").
		var release = () -> state.selectQuery = false;
		var end = query.codePointCount();
		var input = TextField(query, value -> {
			release();
			model.setQuery(value);
		}, inputStyle, placeholder, TextStyle(context.rootSize() * 0.9375), tokens.textPrimary, placeholder:,
			onSubmit: _ -> {
			model.navigate(UiKey.Enter, haxeon.ui.core.UiEvent.UiModifier.empty(), 1);
			onChanged();
		},
			onSelectionChange: state.selectQuery ? _ -> release() : null,
			selectionProvider: state.selectQuery ? () -> (state.selectQuery ? TextSelection(0, end) : null) : null);
		var focusedInput = SearchPickerInput(input, (ctx, node) -> {
			if (state.focusPending) {
				ctx.requestFocusAfterLayout(node.id);
				state.focusPending = false;
			}
		});
		var inputChildren:Array<Keyed> = [];
		if (!prefix.isEmpty()) {
			inputChildren.push(Keyed("prefix",
				Text(prefix, null, tokens.textSecondary, TextStyleOverride.text(Length.rem(0.9375)))));
		}
		inputChildren.push(Keyed("field", focusedInput));
		var inputRowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6
		};
		var rows = [Keyed("input", Row(inputChildren, inputRowStyle))];
		var listStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(listHeight)};
		if (model.count() == 0) {
			listStyle.padding = Insets(10, 6, 10, 6);
			rows.push(Keyed("empty",
				Text(emptyText, listStyle, tokens.textSecondary, TextStyleOverride.text(Length.rem(0.875)))));
		} else {
			var _ = state.interactionRevision.value;
			var hoveredIndex = state.hovered;
			var tooltipRevision = state.tooltipDismissRevision;
			rows.push(Keyed("list",
				VirtualList(model.count(), rowHeight, index -> {
					var isSelected = model.enabledAt(index) && index == model.selectedIndex();
					return SearchPickerRow(buildRow(context, index, isSelected, index == hoveredIndex,
						tooltipRevision), model.labelAt(index), isSelected, model.enabledAt(index),
						() -> {
							if (model.enabledAt(index)) model.activate(index);
							onChanged();
						}, value -> {
						var nextHovered = value ? index : (state.hovered == index ? -1 : state.hovered);
						if (nextHovered != state.hovered) {
							state.hovered = nextHovered;
							state.interactionRevision.value++;
							onChanged();
						}
					});
				}, listStyle, null, state.scroll, listHeight, null, model)));
		}
		var contentStyle = LayoutStyle {width = LayoutAxis.fixed((actualWidth - 12).max(1)), childGap = 6};
		var panelStyle = LayoutStyle {width = LayoutAxis.fixed(actualWidth), padding = Insets(6, 6, 6, 6)};
		var popup = Popup(Column(rows, contentStyle),
			centered ? ((context.viewportWidth - actualWidth) / 2).max(0) : x,
			y,
			panelStyle,
			onDismiss, label:, modal:, dimBackdrop:, layerZIndex:,
			menuSurface:);
		var modifier = haxeon.ui.core.RootModifier();
		modifier.on(UiEventKind.Scroll, _ -> {
			state.tooltipDismissRevision++;
			onChanged();
		}, UiEventPhase.Capture);
		var navigate = (event:UiEvent) -> {
			if (event.defaultPrevented) return;
			switch event.key {
				case UiKey.Up, UiKey.Down, UiKey.Enter, UiKey.Tab, UiKey.PageUp, UiKey.PageDown:
					model.navigate(event.key, event.modifiers, (listHeight / rowHeight).max(1).toInt());
					onChanged();
					event.preventDefault();
					event.stopPropagation();
				default:
			}
		};
		modifier.on(UiEventKind.KeyDown, navigate, UiEventPhase.Capture);
		modifier.on(UiEventKind.KeyRepeat, navigate, UiEventPhase.Capture);
		return context.build(popup, modifier);
	}
}

private struct SearchPickerInput implements View implements Equatable {
	final resolved:Builder<(BuildContext, ViewRoot) -> Void>;
	public function new(final input:TextField, escaping resolved:(BuildContext, ViewRoot) -> Void) {
		this.resolved = Builder(resolved);
	}
	public function build(context:BuildContext):ViewRoot {
		var node = input.build(context);
		resolved.call(context, node);
		return node;
	}
}

private struct SearchPickerRow implements View implements Equatable {
	final child:Child;
	final activate:Handler<() -> Void>;
	final hover:Handler<(Bool) -> Void>;
	public function new(child:View,
			final label:String, final selected:Bool, final enabled:Bool, escaping activate:() -> Void,
			escaping hover:(Bool) -> Void) {
		this.child = Child(child);
		this.activate = Handler(activate);
		this.hover = Handler(hover);
	}
	public function build(context:BuildContext):ViewRoot {
		var states = selected
			? haxeon.ui.semantics.Semantics.AccessibilityState.Selected
			: haxeon.ui.semantics.Semantics.AccessibilityState.empty();
		if (!enabled) states |= haxeon.ui.semantics.Semantics.AccessibilityState.Disabled;
		var semantics = haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Button,
			label, states:,
			actions: enabled
			? haxeon.ui.semantics.Semantics.AccessibilityAction.Activate
			: haxeon.ui.semantics.Semantics.AccessibilityAction.empty());
		var modifier = haxeon.ui.core.RootModifier {semantics, enabled};
		// The handlers run after the build, when the row's root, and so its ID, is known.
		var rowId:Null<haxeon.ui.core.NodeId> = null;
		modifier.on(UiEventKind.Click, event -> {
			if (event.button != 0) return;
			activate.call();
			event.stopPropagation();
		});
		modifier.on(UiEventKind.Activate, event -> {
			activate.call();
			event.stopPropagation();
		});
		// Descendant hover transitions bubble too; only the row boundary changes
		// whether its hover controls are visible.
		modifier.on(UiEventKind.HoverEnter, event -> {
			var id = rowId;
			if (id != null && event.target.equals(id)) hover.call(true);
		});
		modifier.on(UiEventKind.HoverLeave, event -> {
			var id = rowId;
			if (id != null && event.target.equals(id)) hover.call(false);
		});
		var node = context.build(child.view, modifier);
		rowId = node.id;
		return node;
	}
}

/** Application-owned results and selection; the picker owns focus and scrolling. */
interface SearchPickerModel extends haxeon.ui.widgets.collections.ListView.ListViewItemMetadata {
	/** The search text. */
	public function query():String;
	/** The selected result's index, or -1 for none. */
	public function selectedIndex():Int;
	/** How many results there are. */
	public function count():Int;
	public function labelAt(index:Int):String;
	public function enabledAt(index:Int):Bool;
	/** The user changed the search text to `value`. */
	public function setQuery(value:String):Void;
	/** Normalized UiKey/UiModifier values; pageSize is the visible row count. */
	public function navigate(key:UiKey, modifiers:UiModifier, pageSize:Int):Void;
	/** The user chose the result at `index`. */
	public function activate(index:Int):Void;
}

/** What a picker keeps between builds: its list's scroll, focus, hover, and what it last showed. */
/**
 * A picker's state while it is mounted: its list's scroll and hovered row, whether its field still has to take focus,
 * and what it last showed.
 */
class SearchPickerState {
	internal final scroll = ScrollController();
	internal final interactionRevision = std.reactive.Signal<Int>(0);
	internal var focusPending:Bool = true;
	internal var previousQuery:String = "";
	internal var previousSelection:Int = -1;
	internal var previousRowHeight:Float = 0;
	internal var previousListHeight:Float = 0;
	internal var hovered:Int = -1;
	internal var tooltipDismissRevision:Int = 0;
	/** Whether the query is still selected, as the picker opens with `selectQuery`; the first edit clears it. */
	internal var selectQuery:Bool;

	internal function new(selectQuery:Bool) this.selectQuery = selectQuery;
}
