package haxeon.ui.widgets.navigation;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;


import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.WidgetId;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.scroll.ScrollView;

/** A searchable list of choices for a sheet (single or multi select); items are indented by `depth`. */
class ChoiceList implements Stateful<ChoiceListState> {
	/** The style type of its root, "choice-list". */
	public static final WidgetType = new StyleType("choice-list");

	/** The style type of its choice row, "choice-row". */
	public static final ChoiceRowType = new StyleType("choice-row");

	/** The style type of its search, "choice-list-search". */
	public static final SearchType = new StyleType("choice-list-search");

	/** The style type of its rows, "choice-list-rows". */
	public static final RowsType = new StyleType("choice-list-rows");

	/** The style type of its empty, "choice-list-empty". */
	public static final EmptyType = new StyleType("choice-list-empty");

	/** The style type of its choice row text, "choice-row-text". */
	public static final ChoiceRowTextType = new StyleType("choice-row-text");

	/** The style type of its choice checkbox, "choice-checkbox". */
	public static final ChoiceCheckboxType = new StyleType("choice-checkbox");

	/** The style type of its choice checkbox inner, "choice-checkbox-inner". */
	public static final ChoiceCheckboxInnerType = new StyleType("choice-checkbox-inner");

	static inline var RowHeight:Float = 52.0;
	static inline var IndentPerDepth:Float = 16.0;

	/** Identifies the list among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The choices, in order. */
	public final items:Array<ChoiceItem>;

	/** The keys of the chosen items. */
	public final selected:Array<String>;

	/** Whether several items can be chosen. */
	public final multi:Bool;

	/** Called with the chosen keys after each change. */
	public final onChange:Array<String>->Void;

	/** The hint in the search field while it is empty. */
	public final searchPlaceholder:String;

	/** A searchable list of `items` with `selected` chosen. Throws when `key` is empty. */
	public function new(key:String, items:Array<ChoiceItem>, selected:Array<String>, multi:Bool,
			@:escaping onChange:Array<String>->Void, ?searchPlaceholder:String) {
		if (key == null || key.isEmpty()) throw new Exception("Choice lists require a stable key");
		this.key = key;
		this.items = items == null ? [] : items.copy();
		this.selected = selected == null ? [] : selected.copy();
		this.multi = multi;
		this.onChange = onChange;
		this.searchPlaceholder = searchPlaceholder == null
			|| searchPlaceholder.isEmpty() ? "Search" : searchPlaceholder;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ChoiceList)) return false;
		var other:ChoiceList = cast previous;
		if (key != other.key || multi != other.multi || onChange != other.onChange
			|| searchPlaceholder != other.searchPlaceholder || items.length != other.items.length
			|| selected.length != other.selected.length) return false;
		for (index in 0...items.length) {
			var a = items[index];
			var b = other.items[index];
			if (a.id != b.id || a.label != b.label || a.detail != b.detail || a.depth != b.depth) return false;
		}
		for (index in 0...selected.length) if (selected[index] != other.selected[index]) return false;
		return true;
	}

	public function createState(context:BuildContext):ChoiceListState
		return new ChoiceListState();

	public function body(context:BuildContext, state:ChoiceListState):ViewRoot {
		var id = context.rootId(WidgetType.name);
		return buildList(context, id, state);
	}


	function isSelected(itemId:String):Bool return selected.indexOf(itemId) >= 0;

	function choose(itemId:String):Void {
		if (onChange == null) return;
		if (!multi) {
			onChange([itemId]);
			return;
		}
		var next = selected.copy();
		if (!next.remove(itemId)) next.push(itemId);
		onChange(next);
	}

	function buildList(context:BuildContext, id:WidgetId, state:ChoiceListState):RenderNode {
		var query = state.query;
		var needle = query.toLowerCase();

		var rootStyle = new LayoutStyle {width = LayoutAxis.grow(), direction = LayoutDirection.TopToBottom};
		var root = NavUi.box(context, id, WidgetType, key, rootStyle);
		root.semantics = new Semantics(AccessibilityRole.Group, searchPlaceholder);

		var searchBox = new LayoutStyle {width = LayoutAxis.grow(), padding = new Insets(16.0, 4.0, 16.0, 8.0)};
		var searchWrap = NavUi.child(context, "search-wrap", SearchType, searchBox);
		var fieldStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(NavUi.touchTarget),
			padding = new Insets(12.0, 0.0, 8.0, 0.0),
			childGap = 8.0,
			background = NavUi.chipFill,
			radiusTopLeft = 10.0,
			radiusTopRight = 10.0,
			radiusBottomLeft = 10.0,
			radiusBottomRight = 10.0
		};
		var search = new SearchField("search", query, (next:String) -> {
			state.query = next;
		}, fieldStyle, searchPlaceholder);
		searchWrap.add(context.withScope(new Key("search-field"), () -> search.build(context)));
		root.add(searchWrap);

		var listStyle = new LayoutStyle {width = LayoutAxis.grow(), direction = LayoutDirection.TopToBottom};
		var list = NavUi.child(context, "rows", RowsType, listStyle);
		list.semantics = new Semantics(AccessibilityRole.List, "Choices");
		var shown = 0;
		for (item in items) {
			var matches = needle.isEmpty() || item.label.toLowerCase().contains(needle)
				|| (item.detail != null && item.detail.toLowerCase().contains(needle));
			if (!matches) continue;
			shown++;
			list.add(context.withScope(new Key("item:" + item.id), () -> buildRow(context, item, shown)));
		}
		if (shown == 0) {
			var emptyStyle = new LayoutStyle {width = LayoutAxis.grow(), padding = new Insets(16.0, 16.0, 16.0, 16.0)};
			var empty = NavUi.child(context, "empty", EmptyType, emptyStyle);
			empty.add(NavUi.label(context, "text", "No matches", 14.0, NavUi.secondary));
			list.add(empty);
		}
		var scrollStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(0.0, (context.viewportHeight * 0.55).max(160.0))
		};
		root.add(new ScrollView("scroll", new RenderNodeView(list), scrollStyle, ScrollAxis.Vertical).build(context));
		return root;
	}

	function buildRow(context:BuildContext, item:ChoiceItem, position:Int):RenderNode {
		var chosen = isSelected(item.id);
		var depth = item.depth == null || item.depth < 0 ? 0 : item.depth;
		var rowStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(RowHeight, 0.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 12.0,
			padding = new Insets(16.0 + IndentPerDepth * depth, 6.0, 16.0, 6.0)
		};
		var row = NavUi.box(context, context.rootId(ChoiceRowType.name), ChoiceRowType, item.id, rowStyle);
		row.focusable = true;
		row.enabled = true;
		var semantics = new Semantics(multi ? AccessibilityRole.Checkbox : AccessibilityRole.Button, item.label);
		semantics.actions = AccessibilityAction.Activate;
		if (chosen) semantics.states |= multi ? AccessibilityState.Checked : AccessibilityState.Selected;
		semantics.hierarchyLevel = depth + 1;
		row.semantics = semantics;
		var itemId = item.id;
		row.onActivate((_:UiEvent) -> choose(itemId));

		if (multi) row.add(buildCheckbox(context, chosen));

		var textStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 2.0
		};
		var texts = NavUi.child(context, "texts", ChoiceRowTextType, textStyle);
		texts.add(NavUi.label(context, "label", item.label, 16.0, chosen && !multi ? NavUi.accent : NavUi.text));
		var detail = item.detail;
		if (detail != null && !detail.isEmpty())
			texts.add(NavUi.label(context, "detail", detail, 13.0, NavUi.secondary));
		row.add(texts);

		if (!multi && chosen)
			row.add(context.withScope(new Key("check"),
				() -> new Icon("check", IconName.Check, 18.0, NavUi.accent).build(context)));
		return row;
	}

	function buildCheckbox(context:BuildContext, checked:Bool):RenderNode {
		var boxStyle = new LayoutStyle {
			width = LayoutAxis.fixed(20.0),
			height = LayoutAxis.fixed(20.0),
			childAlignX = LayoutAlignmentX.Center,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.Center,
			background = checked ? NavUi.accent : NavUi.rgb(0xd0d3da),
			padding = new Insets(checked ? 0.0 : 2.0, checked ? 0.0 : 2.0, checked ? 0.0 : 2.0,
				checked ? 0.0 : 2.0),
			radiusTopLeft = 5.0,
			radiusTopRight = 5.0,
			radiusBottomLeft = 5.0,
			radiusBottomRight = 5.0
		};
		var node = NavUi.child(context, "checkbox", ChoiceCheckboxType, boxStyle);
		if (checked) node.add(new Icon("tick", IconName.Check, 14.0, NavUi.white).build(context));
		else {
			var innerStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				background = NavUi.surface,
				radiusTopLeft = 3.0,
				radiusTopRight = 3.0,
				radiusBottomLeft = 3.0,
				radiusBottomRight = 3.0
			};
			node.add(NavUi.child(context, "inner", ChoiceCheckboxInnerType, innerStyle));
		}
		return node;
	}
}

/** Lets an already built node serve as the content view of a ScrollView. */
private class RenderNodeView implements haxeon.ui.core.View {
	final node:RenderNode;

	public function new(node:RenderNode) this.node = node;

	public function build(context:BuildContext):ViewRoot return node;
}

/** One option in a ChoiceList; `depth` indents nested options. */
typedef ChoiceItem = {
	id:String,
	label:String,
	?detail:String,
	?depth:Int
};

/** A choice list's state while it is mounted: the text its search filters by. */
class ChoiceListState implements Observable {
	internal var query:String = "";

	internal function new() {}
}
