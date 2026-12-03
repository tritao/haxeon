package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Dependencies;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

/**
 * Model-backed variable-extent list that materializes only its viewport
 * window. Unmeasured rows use the model estimate until they enter that
 * window, so variable-height scroll positions can converge as rows are seen.
 */
class ListView implements View {
	/**
	 * Identifies the list among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */
	public final key:String;

	/** Where the items come from: their count, keys, heights and views. */
	public final model:ListViewModel;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(default, null):ScrollController;

	/** The index of the first item built in the last frame: the first visible one, less the overscan. */
	public var materializedFirst(default, null):Int;

	/** The index after the last item built in the last frame. */
	public var materializedLast(default, null):Int;
	/** Number of model extent measurements performed by this control. */
	public var extentMeasurements(default, null):Int;
	/** Number of cached extents reused after checking their item generation. */
	public var extentReuses(default, null):Int;

	/** The selected item's index, or -1 for none. */
	public var selectedIndex(default, null):Int;

	/** Called with the newly selected index when the user selects an item. */
	public final onSelectionChanged:Null<Int->Void>;

	/**
	 * Called with an item's index when the user activates it, by Enter or Space, or by a primary click with
	 * `activateOnClick`.
	 */
	public final onItemActivated:Null<Int->Void>;
	/** Opt in for launcher lists whose primary click invokes the selected item. */
	public final activateOnClick:Bool;
	/** Optional observed owner selection; -1 clears it. Only input notifies the owner. */
	public final selectionProvider:Null<Void->Int>;

	/** Called with each scroll event the list handles. */
	public final onScroll:Null<UiEvent->Void>;

	final fallbackViewportHeight:Float;
	var selectedState:Null<State<Int>>;
	var cachedCount:Int;
	var cachedUniform:Bool;
	var extentCache:Map<String, Float>;
	/** What measuring each item's extent read: the extent is kept while none of it changes. */
	var extentDependencies:Map<String, Dependencies>;
	var extentIndex:Null<VirtualExtentIndex>;
	var itemIds:Map<Int, WidgetId>;
	var itemKeys:Map<Int, String>;
	final modelDependencies:Dependencies = new Dependencies();
	/* Counts the body's runs: the window made by one run is not the one the next made. */
	var generation = 0;
	final itemMetadata:Null<ListViewItemMetadata>;

	/**
	 * A list of `model`'s items, `viewportHeight` pixels tall unless `viewportStyle` says otherwise, with
	 * `selectedIndex` selected. Throws when `key` is empty.
	 */
	public function new(key:String,
			model:ListViewModel,
			?viewportStyle:LayoutStyle,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			selectedIndex:Int = -1,
			?onSelectionChanged:Int->Void,
			?onItemActivated:Int->Void,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata,
			activateOnClick:Bool = false,
			?selectionProvider:Void->Int,
			?onScroll:UiEvent->Void) {
		if (key == null || key.isEmpty() || model == null || viewportHeight <= 0.0 || !finite(viewportHeight)
			|| selectedIndex < -1) throw "ListView requires a stable key, model, and valid viewport height";
		this.key = key;
		this.model = model;
		this.itemMetadata = itemMetadata;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller == null ? new ScrollController() : controller;
		this.controller.seedViewport(0.0,
			this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportHeight = viewportHeight;
		this.selectedIndex = selectedIndex;
		this.onSelectionChanged = onSelectionChanged;
		this.onItemActivated = onItemActivated;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		materializedFirst = 0;
		materializedLast = 0;
		extentMeasurements = 0;
		extentReuses = 0;
		selectedState = null;
		cachedCount = -1;
		cachedUniform = false;
		extentCache = new Map();
		extentDependencies = new Map();
		extentIndex = null;
		itemIds = new Map();
		itemKeys = new Map();
		this.activateOnClick = activateOnClick;
		this.selectionProvider = selectionProvider;
		this.onScroll = onScroll;
	}

	/** Selects an item, or clears selection with -1. */
	public function select(index:Int):Bool {
		ensureModelMetrics();
		if (index < -1 || index >= cachedCount) throw "ListView selection index is out of range";
		if (index >= 0 && !itemEnabled(index)) return false;
		if (index == selectedIndex) return false;
		selectedIndex = index;
		if (selectedState != null) {
			var state:State<Int> = cast selectedState;
			state.update(index);
		}
		if (onSelectionChanged != null) onSelectionChanged(index);
		return true;
	}

	/** Scrolls the requested item to the top of the viewport. */
	public function scrollTo(index:Int):Bool {
		ensureModelMetrics();
		if (index < 0 || index >= cachedCount) throw "ListView scroll index is out of range";
		var target = extentIndex == null ? 0.0 : extentOffset(index);
		return controller.jumpTo(controller.offsetX, target);
	}

	public function scopeKey():Null<String> return key;

	/** One instance is one list: what it shows changes only through the state, controller and model its body reads. */
	public function inputsEqual(previous:View):Bool return previous == this;


	public function body(context:BuildContext):ViewRoot {
		// A range revealed since the last frame moves the offset now, so the window is built where it lands.
		controller.revealBeforeBuild();
		ensureModelMetrics(context);
		var state:State<Int> = context.state(context.id("selected-index"), selectedIndex);
		selectedState = state;
		var provider = selectionProvider;
		if (provider == null) {
			var current = state.value;
			if (current < -1 || current >= cachedCount || current >= 0 && !itemEnabled(current)) current = -1;
			selectedIndex = current;
		} else {
			var desired = provider();
			if (desired < -1 || desired >= cachedCount || desired >= 0 && !itemEnabled(desired)) desired = -1;
			selectedIndex = desired;
		}
		itemKeys = new Map();
		context.retainDependencies(modelDependencies);
		generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var scroll = new ScrollView("viewport", new ListWindow(this, generation), viewportStyle, ScrollAxis.Vertical,
			controller, onScroll:);
		var root = context.createNode(context.rootId("list"), LayoutVisualKind.Box);
		var rootStyle = root.layout.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.layout.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Collection);
		semantics.setSize = cachedCount;
		semantics.orientation = AccessibilityOrientation.Vertical;
		semantics.actions = AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward;
		root.semantics = semantics;
		root.add(context.withScope(new Key("scroll-view"),
			() -> context.build(scroll)));
		return root;
	}

	/** The rows the offset and viewport need, with spacers for the rest of the content. */
	function windowContent(context:BuildContext):ViewRoot {
		// Virtual content is built for where the offset is: a scroll runs it again.
		controller.follow();
		var viewportHeight = controller.hasMetrics ? controller.viewportHeight.max(1.0)
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var window = requiredExtentIndex();
		measureWindowPreservingAnchor(context, window, viewportHeight);
		materializedFirst = window.first;
		materializedLast = window.last;
		// A kept row does not run again, so its node stays recorded; only rows that left the window are forgotten.
		for (index in [for (index in itemIds.keys()) index]) if (index < window.first || index >= window.last)
			itemIds.remove(index);

		var rowViews:Array<KeyedView> = [];
		if (window.count > 0) {
			var seenItemKeys:Map<String, Bool> = new Map();
			rowViews.push(new KeyedView("before",
				new Spacer("before-spacer", LayoutAxis.grow(),
				LayoutAxis.fixed(window.startOffset(window.first)))));
			for (index in window.first...window.last) {
				var itemIndex = index;
				var itemKey = itemKeyAt(itemIndex);
				if (seenItemKeys.exists(itemKey)) throw 'ListView contains duplicate item key $itemKey';
				seenItemKeys.set(itemKey, true);
				var row = new ListViewRow(this, itemKey, cachedCount, itemIndex, window.extentAt(itemIndex),
					selectedIndex == itemIndex, itemMetadata == null ? null : itemMetadata.labelAt(itemIndex),
					itemEnabled(itemIndex));
				rowViews.push(new KeyedView('item:$itemKey', row));
			}
			rowViews.push(new KeyedView("after",
				new Spacer("after-spacer",
				LayoutAxis.grow(),
				LayoutAxis.fixed((window.totalExtent - window.startOffset(window.last)).max(0.0)))));
		}

		var contentStyle = new LayoutStyle();
		contentStyle.width = LayoutAxis.grow();
		contentStyle.height = LayoutAxis.fixed(window.totalExtent);
		return new Column("list-content", rowViews, contentStyle).build(context);
	}

	internal function rowBuilt(index:Int, id:WidgetId):Void itemIds.set(index, id);

	internal function activateItem(index:Int):Void {
		var activated = onItemActivated;
		if (activated != null) activated(index);
	}

	internal function handleItemKey(context:BuildContext, index:Int, event:UiEvent):Void {
		var next = index;
		switch (event.key) {
			case UiKey.Up:
				next--;
			case UiKey.Down:
				next++;
			case UiKey.Home:
				next = 0;
			case UiKey.End:
				next = cachedCount - 1;
			case UiKey.PageUp:
				next -= visibleItemCount();
			case UiKey.PageDown:
				next += visibleItemCount();
			default:
				return;
		}
		if (cachedCount == 0) return;
		next = (cachedCount - 1).min(next).max(0);
		var step = event.key == UiKey.Up || event.key == UiKey.End || event.key == UiKey.PageUp ? -1 : 1;
		while (next >= 0 && next < cachedCount && !itemEnabled(next)) next += step;
		if (next < 0 || next >= cachedCount) return;
		if (next == index) return;
		event.preventDefault();
		select(next);
		scrollTo(next);
		var target = itemIds.get(next);
		if (target != null) context.requestFocus(target);
	}

	function itemEnabled(index:Int):Bool return itemMetadata == null || itemMetadata.enabledAt(index);

	function visibleItemCount():Int {
		if (extentIndex == null) return 1;
		var viewport = requiredExtentIndex();
		if (viewport.count == 0) return 1;
		return (viewport.viewportExtent / viewport.extentAt(viewport.first).max(1.0)).ceil().toInt().max(1);
	}

	function ensureModelMetrics(?context:BuildContext):Void {
		if (modelDependencies.current() && cachedCount >= 0 && extentIndex != null) {
			if (context != null) context.retainDependencies(modelDependencies);
			return;
		}
		var dependencyMark = context == null ? -1 : context.dependencyMarker();
		var count = model.count();
		if (count < 0) throw "ListView model count must be non-negative";
		var estimatedExtent = model.estimatedExtent();
		if (estimatedExtent <= 0.0
			|| !finite(estimatedExtent)) throw "ListView estimated extent must be finite and positive";
		cachedUniform = model.extentIsUniform();
		cachedCount = count;
		extentIndex = new VirtualExtentIndex(count,
			estimatedExtent,
			fallbackViewportHeight,
			controller.offsetY,
			virtualization.leadingOverscan,
			virtualization.trailingOverscan,
			validatedTotalExtent());
		if (selectedIndex >= cachedCount) selectedIndex = -1;
		if (context != null && dependencyMark >= 0) context.dependenciesSince(dependencyMark, modelDependencies);
	}

	function validatedTotalExtent():Null<Float> {
		var total = model.totalExtent();
		if (total == null) return null;
		if (total < 0.0 || !finite(total)) throw "ListView total extent must be finite and non-negative";
		return total;
	}

	function measureWindow(context:BuildContext, first:Int, last:Int):Void {
		if (extentIndex == null || cachedUniform) return;
		for (index in first...last) {
			var itemKey = itemKeyAt(index);
			var dependencies = extentDependencies.get(itemKey);
			var cachedExtent = extentCache.get(itemKey);
			var extent:Float;
			if (cachedExtent != null && dependencies != null && dependencies.current()) {
				extent = cachedExtent;
				extentReuses++;
				context.retainDependencies(dependencies);
			} else {
				var mark = context.dependencyMarker();
				extent = model.extentAt(index);
				extentMeasurements++;
				if (dependencies == null) {
					dependencies = new Dependencies();
					extentDependencies.set(itemKey, dependencies);
				}
				context.dependenciesSince(mark, dependencies);
			}
			if (extent <= 0.0 || !finite(extent)) throw 'ListView extent for index $index must be finite and positive';
			extentCache.set(itemKey, extent);
			var indexMetrics = requiredExtentIndex();
			indexMetrics.setExtent(index, extent);
		}
	}

	function measureWindowPreservingAnchor(context:BuildContext, window:VirtualExtentIndex, viewportHeight:Float):Void {
		window.update(viewportHeight, controller.offsetY, virtualization.leadingOverscan,
			virtualization.trailingOverscan);
		if (window.itemCount == 0) return;

		var anchorOffset = window.offset;
		var anchorIndex = window.indexAtOffset(anchorOffset);
		var anchorLocalOffset = anchorOffset - window.startOffset(anchorIndex);
		measureWindow(context, window.first, window.last);
		window.update(viewportHeight, controller.offsetY, virtualization.leadingOverscan,
			virtualization.trailingOverscan);
		measureWindow(context, window.first, window.last);
		window.update(viewportHeight, controller.offsetY, virtualization.leadingOverscan,
			virtualization.trailingOverscan);

		var correctedOffset = window.startOffset(anchorIndex) + anchorLocalOffset;
		if ((correctedOffset - controller.offsetY).abs() > 0.00001) controller.jumpTo(controller.offsetX,
			correctedOffset);
		window.update(viewportHeight, controller.offsetY, virtualization.leadingOverscan,
			virtualization.trailingOverscan);
	}

	function itemKeyAt(index:Int):String {
		var cached = itemKeys.get(index);
		if (cached != null) return cached;
		var itemKey = model.keyAt(index);
		if (itemKey == null || itemKey.isEmpty()) throw 'ListView item $index has an empty key';
		itemKeys.set(index, itemKey);
		return itemKey;
	}

	function extentOffset(index:Int):Float {
		if (extentIndex == null) return 0.0;
		var viewport = requiredExtentIndex();
		return viewport.startOffset(index);
	}

	function requiredExtentIndex():VirtualExtentIndex {
		var result = extentIndex;
		if (result == null) throw "ListView extent metrics are not initialized";
		return result;
	}

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.grow();
		result.height = LayoutAxis.fixed(height);
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** A list's window: the rows its offset and viewport need, run again for a scroll and for each run of the list. */
private class ListWindow implements View {
	final list:ListView;
	final generation:Int;

	public function new(list:ListView, generation:Int) {
		this.list = list;
		this.generation = generation;
	}

	public function scopeKey():Null<String> return "window";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ListWindow)) return false;
		var other:ListWindow = cast previous;
		return other.list == list && other.generation == generation;
	}

	public function body(context:BuildContext):ViewRoot return @:privateAccess list.windowContent(context);
}

/**
 * One row, a scope of its own: it holds what it shows and calls its list for the rest, so a row that stays in the
 * window with the same item, place and state is kept, and only rows that come into view build.
 */
private class ListViewRow implements View {
	final list:ListView;
	final itemKey:String;
	final setSize:Int;
	final index:Int;
	final extent:Float;
	final selected:Bool;
	final label:Null<String>;
	final enabled:Bool;

	public function new(list:ListView, itemKey:String, setSize:Int, index:Int, extent:Float, selected:Bool,
			label:Null<String>, enabled:Bool) {
		this.list = list;
		this.itemKey = itemKey;
		this.setSize = setSize;
		this.index = index;
		this.extent = extent;
		this.selected = selected;
		this.label = label;
		this.enabled = enabled;
	}

	public function scopeKey():Null<String> return "row";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ListViewRow)) return false;
		var other:ListViewRow = cast previous;
		return other.list == list && other.itemKey == itemKey && other.setSize == setSize && other.index == index
			&& other.extent == extent && other.selected == selected && other.label == label
			&& other.enabled == enabled;
	}


	public function body(context:BuildContext):ViewRoot {
		// Built here, so what the item reads reruns this row alone.
		var child = list.model.buildItem(index);
		if (child == null) throw 'ListView model returned null for index $index';
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(extent);
		style.background = selected ? context.theme.tokens.selection : Color.rgba(0.0, 0.0, 0.0, 0.0);
		var node = context.createNode(context.rootId("list-item"), LayoutVisualKind.Box, style);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(AccessibilityRole.CollectionItem, label);
		if (enabled) {
			semantics.actions = AccessibilityAction.Activate | AccessibilityAction.Select;
			semantics.states |= AccessibilityState.Focusable;
		} else semantics.states |= AccessibilityState.Disabled;
		if (selected) semantics.states |= AccessibilityState.Selected;
		semantics.setSize = setSize;
		semantics.positionInSet = index + 1;
		node.semantics = semantics;
		if (enabled) {
			var row = index, owner = list;
			var onKey = (event:UiEvent) -> owner.handleItemKey(context, row, event);
			node.on(UiEventKind.Click, event -> {
				owner.select(row);
				if (owner.activateOnClick && event.button == 0) owner.activateItem(row);
			});
			node.on(UiEventKind.Activate, _ -> {
				owner.select(row);
				owner.activateItem(row);
			});
			node.on(UiEventKind.KeyDown, onKey);
			node.on(UiEventKind.KeyRepeat, onKey);
		}
		node.add(new KeyedView('item:$itemKey', child).build(context));
		list.rowBuilt(index, node.id);
		return node;
	}
}

/** Optional row metadata for lists whose items need names or disabled states. */
interface ListViewItemMetadata {
	/** The item's name, which type-ahead matches and assistive technology announces. */
	function labelAt(index:Int):String;
	/** Whether the item can be selected. */
	function enabledAt(index:Int):Bool;
}

/**
 * Application-owned data source for ListView.
 *
 * Keys must remain stable for an item while it is present in the model. The list
 * is a render scope of its own and runs again only when something it read
 * changed, so a model whose data changes keeps it in tracked state (implement
 * Observable, or hold signals): the count, keys, extents and item content are
 * then read again when they change, and an item's extent is measured again only
 * when what `extentAt` read for it changed. `estimatedExtent` is used for
 * unmeasured items; declare `extentIsUniform` when it is exact for every item
 * so the list can skip all extent callbacks. `totalExtent` may return an
 * exact content height when the model can provide one cheaply; return null
 * when only the sparse estimate is available. Variable-height models should
 * expect anchor corrections as rows are seen.
 */
interface ListViewModel {
	/** How many items there are. */
	function count():Int;
	/** The key of the item at `index`: stable while the item is in the model. */
	function keyAt(index:Int):String;
	/** The height to assume for an item not measured yet. */
	function estimatedExtent():Float;
	/** Whether every item is `estimatedExtent` tall, so the list need not ask. */
	function extentIsUniform():Bool;
	/** The height of the item at `index`. */
	function extentAt(index:Int):Float;
	/** The exact total height, when the model knows it cheaply; null otherwise. */
	function totalExtent():Null<Float>;
	/** The view of the item at `index`. */
	function buildItem(index:Int):View;
}
