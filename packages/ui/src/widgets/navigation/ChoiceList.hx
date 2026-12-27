package haxeon.ui.widgets.navigation;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.UiEvent;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.scroll.ScrollView;

/** A searchable list of choices for a sheet (single or multi select); items are indented by `depth`. */
struct ChoiceList implements Stateful<ChoiceListState> implements Equatable {
	/** The style type of its root, "choice-list". */
	public static final Kind = StyleType("choice-list");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its choice row, "choice-row". */
	public static final ChoiceRowType = StyleType("choice-row");

	/** The style type of its search, "choice-list-search". */
	public static final SearchType = StyleType("choice-list-search");

	/** The style type of its rows, "choice-list-rows". */
	public static final RowsType = StyleType("choice-list-rows");

	/** The style type of its empty, "choice-list-empty". */
	public static final EmptyType = StyleType("choice-list-empty");

	/** The style type of its choice row text, "choice-row-text". */
	public static final ChoiceRowTextType = StyleType("choice-row-text");

	/** The style type of its choice checkbox, "choice-checkbox". */
	public static final ChoiceCheckboxType = StyleType("choice-checkbox");

	/** The style type of its choice checkbox inner, "choice-checkbox-inner". */
	public static final ChoiceCheckboxInnerType = StyleType("choice-checkbox-inner");

	// In rems, so a row grows with its text.
	static inline final RowHeight:Float = 3.25;
	static inline final IndentPerDepth:Float = 16.0;

	/** The choices, in order. */
	public final items:Array<ChoiceItem>;

	/** The keys of the chosen items. */
	public final selected:Array<String>;

	/** Whether several items can be chosen. */
	public final multi:Bool;

	/** Called with the chosen keys after each change. */
	public final onChange:Handler<(Array<String>) -> Void>;

	/** The hint in the search field while it is empty. */
	public final searchPlaceholder:String;

	/** Optional maximum height for the scrollable choice list; defaults to 55% of viewport height. */
	public final maxListHeight:Null<Float>;

	/** A searchable list of `items` with `selected` chosen. */
	public function new(items:Array<ChoiceItem>, selected:Array<String>, multi:Bool,
			escaping onChange:(Array<String>) -> Void, ?searchPlaceholder:String, ?styleId:String,
			?maxListHeight:Float) {
		this.styleId = styleId;
		this.items = items == null ? [] : items.copy();
		this.selected = selected == null ? [] : selected.copy();
		this.multi = multi;
		this.onChange = Handler(onChange);
		this.searchPlaceholder = (searchPlaceholder == null
			|| searchPlaceholder.isEmpty()) ? "Search" : searchPlaceholder;
		this.maxListHeight = maxListHeight;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):ChoiceListState
		return ChoiceListState();

	public function body(context:BuildContext, state:ChoiceListState):ViewRoot {
		var id = context.rootId(Kind.name);
		return buildList(context, id, state);
	}

	function isSelected(itemId:String):Bool return selected.contains(itemId);

	function choose(itemId:String):Void {
		if (!multi) {
			onChange.call([itemId]);
			return;
		}
		var next = selected.copy();
		if (!next.remove(itemId)) next.push(itemId);
		onChange.call(next);
	}

	function buildList(context:BuildContext, id:NodeId, state:ChoiceListState):RenderNode {
		var query = state.query;
		var needle = query.toLowerCase();

		var rootStyle = LayoutStyle {width = LayoutAxis.grow(), direction = LayoutDirection.TopToBottom};
		var root = NavUi.box(context, id, Kind, styleId, rootStyle);
		root.semantics = Semantics(AccessibilityRole.Group, searchPlaceholder);

		var searchBox = LayoutStyle {width = LayoutAxis.grow(), padding = Insets(16.0, 6.0, 16.0, 8.0)};
		var searchWrap = NavUi.child(context, "search-wrap", SearchType, searchBox);
		var fieldStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			background = NavUi.chipFill,
			radius = CornerRadii.all(10.0)
		};
		var search = SearchField(query, (next:String) -> {
			state.query = next;
		}, fieldStyle, searchPlaceholder);
		searchWrap.add(context.buildKeyed(Key("search-field"), search));
		root.add(searchWrap);

		var listStyle = LayoutStyle {width = LayoutAxis.grow(), direction = LayoutDirection.TopToBottom};
		var list = NavUi.child(context, "rows", RowsType, listStyle);
		list.semantics = Semantics(AccessibilityRole.List, "Choices");
		var shown = 0;
		for (item in items) {
			var detail = item.detail;
			var matches = needle.isEmpty() || item.label.toLowerCase().contains(needle)
				|| (detail != null && detail.toLowerCase().contains(needle));
			if (!matches) continue;
			shown++;
			list.add(context.withSlot(Key("item:" + item.id), () -> buildRow(context, item, shown)));
		}
		if (shown == 0) {
			var emptyStyle = LayoutStyle {width = LayoutAxis.grow(), padding = Insets(16.0, 16.0, 16.0, 16.0)};
			var empty = NavUi.child(context, "empty", EmptyType, emptyStyle);
			empty.add(NavUi.label(context, "text", "No matches", Length.rem(0.875), NavUi.secondary));
			list.add(empty);
		}
		var maxHeight = maxListHeight != null ? maxListHeight.max(60.0) : (context.viewportHeight * 0.55).max(160.0);
		var scrollStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(0.0, maxHeight)
		};
		root.add(context.buildKeyed(Key("scroll"),
			ScrollView(RenderNodeView(list), scrollStyle, ScrollAxis.Vertical, containScroll: true)));
		return root;
	}

	function buildRow(context:BuildContext, item:ChoiceItem, position:Int):RenderNode {
		var chosen = isSelected(item.id);
		var depth = item.depth.max(0);
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(context.rem(RowHeight), 0.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 12.0,
			padding = Insets(16.0 + IndentPerDepth * depth, 6.0, 16.0, 6.0)
		};
		var row = NavUi.box(context, context.rootId(ChoiceRowType.name), ChoiceRowType, item.id, rowStyle);
		row.focusable = true;
		row.enabled = true;
		row.semantics = Semantics(multi ? AccessibilityRole.Checkbox : AccessibilityRole.Button, item.label,
			states: !chosen ? AccessibilityState.empty() : multi
			? AccessibilityState.Checked : AccessibilityState.Selected,
			actions: AccessibilityAction.Activate, hierarchyLevel: depth + 1);
		var itemId = item.id;
		row.onActivate((_:UiEvent) -> choose(itemId));

		if (multi) row.add(buildCheckbox(context, chosen));

		var textStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 2.0
		};
		var texts = NavUi.child(context, "texts", ChoiceRowTextType, textStyle);
		texts.add(NavUi.label(context, "label", item.label, Length.rem(1.0),
			chosen && !multi ? NavUi.accent : NavUi.text));
		var detail = item.detail;
		if (detail != null && !detail.isEmpty())
			texts.add(NavUi.label(context, "detail", detail, Length.rem(0.8125), NavUi.secondary));
		row.add(texts);

		if (!multi && chosen)
			row.add(context.buildKeyed(Key("check"), Icon(IconName.Check, Length.rem(1.125), NavUi.accent)));
		return row;
	}

	function buildCheckbox(context:BuildContext, checked:Bool):RenderNode {
		var boxStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(1.25)),
			height = LayoutAxis.fixed(context.rem(1.25)),
			childAlignX = LayoutAlignmentX.Center,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.Center,
			background = checked ? NavUi.accent : NavUi.rgb(0xd0d3da),
			padding = Insets(checked ? 0.0 : 2.0, checked ? 0.0 : 2.0, checked ? 0.0 : 2.0,
				checked ? 0.0 : 2.0),
			radius = CornerRadii.all(5.0)
		};
		var node = NavUi.child(context, "checkbox", ChoiceCheckboxType, boxStyle);
		if (checked) {
			node.add(Icon(IconName.Check, Length.rem(0.875), NavUi.white).build(context));
		}
		else {
			var innerStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				background = NavUi.surface,
				radius = CornerRadii.all(3.0)
			};
			node.add(NavUi.child(context, "inner", ChoiceCheckboxInnerType, innerStyle));
		}
		return node;
	}
}

/** Lets an already built node serve as the content view of a ScrollView. */
private struct RenderNodeView implements View implements Equatable {
	final node:Shared<RenderNode>;

	public function new(node:RenderNode) this.node = Shared(node);

	public function build(context:BuildContext):ViewRoot return node.value;
}

/** One option in a ChoiceList; `depth` indents nested options. */
struct ChoiceItem implements Equatable {
	/** Identifies the option within its list; the chosen keys are these. */
	public final id:String;

	/** The text the list shows for it. */
	public final label:String;

	/** A second line under the label, which the search also matches; none by default. */
	public final detail:Null<String> = null;

	/** How far it is nested under the options before it; 0, the top, by default. */
	public final depth:Int = 0;
}

/** A choice list's state while it is mounted: the text its search filters by. */
class ChoiceListState implements Observable {
	internal var query:String = "";

	internal function new() {}
}
