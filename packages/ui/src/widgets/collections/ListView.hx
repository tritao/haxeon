package haxeon.ui.widgets.collections;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Dependencies;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Component;
import std.reactive.Signal;
import haxeon.ui.core.View;
import haxeon.ui.core.NodeId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

/**
 * Model-backed variable-extent list that materializes only its viewport
 * window. Unmeasured rows use the model estimate until they enter that
 * window, so variable-height scroll positions can converge as rows are seen.
 */
struct ListView implements Stateful<ListViewState> implements Equatable {
	/** The kind of component it is, "list-view". */
	public static final Kind = new StyleType("list-view");

	/**
	 * Identifies the list among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */

	/** Where the items come from: their count, keys, heights and views. */
	public final model:ListViewModel;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/**
	 * The caller's scroll position, to read or move it. Without one the list keeps its own, which lives as long as its
	 * mount.
	 */
	public final controller:Null<ScrollController>;

	/**
	 * The caller's selection, and its way to select or scroll to an item. Without one the list keeps its own, which
	 * lives as long as its mount.
	 */
	public final listController:Null<ListController>;

	/**
	 * The item the caller selects, or -1 for none. The list takes it when the caller gives a different one; the user's
	 * selection lasts until then.
	 */
	public final selectedIndex:Int;

	/** Called with the newly selected index when the user selects an item. */
	public final onSelectionChanged:Null<Int->Void>;

	/**
	 * Called with an item's index when the user activates it, by Enter or Space, or by a primary click with
	 * `activateOnClick`.
	 */
	public final onItemActivated:Null<Int->Void>;
	/** Opt in for launcher lists whose primary click invokes the selected item. */
	public final activateOnClick:Bool;

	/** Called with each scroll event the list handles. */
	public final onScroll:Null<UiEvent->Void>;

	internal final fallbackViewportHeight:Float;
	final itemMetadata:Null<ListViewItemMetadata>;

	/**
	 * A list of `model`'s items, `viewportHeight` pixels tall unless `viewportStyle` says otherwise, with
	 * `selectedIndex` selected.
	 */
	public function new(model:ListViewModel,
			?viewportStyle:LayoutStyle,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			selectedIndex:Int = -1,
			?onSelectionChanged:Int->Void,
			?onItemActivated:Int->Void,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata,
			activateOnClick:Bool = false,
			?onScroll:UiEvent->Void,
			?listController:ListController) {
		if (model == null || viewportHeight <= 0.0 || !finite(viewportHeight)
			|| selectedIndex < -1)
			throw new Exception("ListView requires model, and valid viewport height");
		this.model = model;
		this.itemMetadata = itemMetadata;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller;
		this.listController = listController;
		this.fallbackViewportHeight = viewportHeight;
		this.selectedIndex = selectedIndex;
		this.onSelectionChanged = onSelectionChanged;
		this.onItemActivated = onItemActivated;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		this.activateOnClick = activateOnClick;
		this.onScroll = onScroll;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same ListView. */
	public function equals(other:ListView):Bool {
		return model == other.model && controller == other.controller
			&& listController == other.listController && selectedIndex == other.selectedIndex
			&& onSelectionChanged == other.onSelectionChanged && onItemActivated == other.onItemActivated
			&& activateOnClick == other.activateOnClick && onScroll == other.onScroll
			&& itemMetadata == other.itemMetadata && virtualization == other.virtualization
			&& fallbackViewportHeight == other.fallbackViewportHeight
			&& std.Diff.mask(viewportStyle, other.viewportStyle) == 0;
	}

	public function createState(context:BuildContext):ListViewState
		return new ListViewState();

	public function body(context:BuildContext, state:ListViewState):ViewRoot {
		var scroll = this.controller ?? state.scroll;
		scroll.seedViewport(0.0, viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		var list = state.attach(this, scroll, context);
		// A range revealed since the last frame moves the offset now, so the window is built where it lands.
		scroll.revealBeforeBuild();
		list.ensureModelMetrics(context);
		list.adopt(selectedIndex);
		list.itemKeys = new Map();
		context.retainDependencies(list.modelDependencies);
		list.generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var viewport = new ScrollView(new VirtualWindow(new ListRows(list, list.shownSelection()),
			list.generation), viewportStyle, ScrollAxis.Vertical, scroll, onScroll:);
		var root = context.createNode(context.rootId("list"), LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Collection,
			actions: AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward, setSize: list.cachedCount,
			orientation: AccessibilityOrientation.Vertical);
		root.semantics = semantics;
		root.add(context.withSlot(new Key("scroll-view"),
			() -> context.build(viewport)));
		return root;
	}

	internal function itemEnabled(index:Int):Bool return itemMetadata == null || itemMetadata.enabledAt(index);

	internal function itemLabel(index:Int):Null<String> return itemMetadata == null
		? null : itemMetadata.labelAt(index);

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** The state of one mounted `ListView` (ADR 0044): its own scroll position and list controller, used when the caller gives none. */
class ListViewState implements Disposable {
	internal final scroll:ScrollController = new ScrollController();
	var own:Null<ListController> = null;
	var attached:Null<ListController> = null;

	internal function new() {}

	/** Attaches the list's controller, the caller's or its own, to `view` and `scroll`. */
	internal function attach(view:ListView, scroll:ScrollController, context:BuildContext):ListController {
		var list = view.listController;
		if (list == null) {
			list = own;
			if (list == null) {
				list = new ListController();
				own = list;
			}
		}
		var previous = attached;
		if (previous != null && previous != list) previous.detach(this);
		attached = list;
		list.attach(this, view, scroll, context);
		return list;
	}

	public function dispose():Void {
		var list = attached;
		if (list != null) list.detach(this);
		attached = null;
	}
}

/**
 * The selection of a `ListView`, and the way to select or scroll to one of its items. A caller that gives one keeps
 * it: the selection outlives the list's mount, and a list mounted again with it shows it. It serves one mounted list
 * at a time, and `select` and `scrollTo` need that list mounted.
 */
class ListController {
	/** The selected item's index, or -1 for none. */
	public var selectedIndex(get, never):Int;

	/** How many item extents the list measured from its model. */
	public var extentMeasurements(default, null):Int = 0;

	/** How many measured extents it reused, their item's reads unchanged. */
	public var extentReuses(default, null):Int = 0;

	/** Changes when the user or the caller selects, outside a build: the list's body reads it. */
	final revision:Signal<Int> = new Signal(0);
	var selected:Int = -1;
	/** The selection the list's caller last gave, which only a different one replaces. */
	var given:Int = -2;
	var view:Null<ListView> = null;
	var mount:Null<ListViewState> = null;
	var attachedContext:Null<BuildContext> = null;
	var attachedFrame:Int = -1;
	var scroll:Null<ScrollController> = null;
	internal var cachedCount:Int = -1;
	var cachedUniform:Bool = false;
	final extentCache:Map<String, Float> = new Map();
	/** What measuring each item's extent read: the extent is kept while none of it changes. */
	final extentDependencies:Map<String, Dependencies> = new Map();
	var extentIndex:Null<VirtualExtentIndex> = null;
	final itemIds:Map<Int, NodeId> = new Map();
	internal var itemKeys:Map<Int, String> = new Map();
	internal final modelDependencies:Dependencies = new Dependencies();
	/* Counts the body's runs: the window made by one run is not the one the next made. */
	internal var generation:Int = 0;
	/** The window the rows were last built for. */
	var shownFirst:Int = 0;
	var shownLast:Int = 0;
	/** Whether this run measured a new extent for a row the last window showed. */
	var shownRowMeasured:Bool = false;
	var pendingFocusIndex:Int = -1;

	/** A controller with nothing selected, for one list to attach. */
	public function new() {}

	function get_selectedIndex():Int {
		revision.value;
		return selected;
	}

	/** Selects an item, or clears the selection with -1. Returns whether the selection changed. */
	public function select(index:Int):Bool {
		var list = required();
		ensureModelMetrics();
		if (index < -1 || index >= cachedCount) throw new Exception("ListView selection index is out of range");
		if (index >= 0 && !list.itemEnabled(index)) return false;
		if (index == shownSelection()) return false;
		selected = index;
		revision.value++;
		var changed = list.onSelectionChanged;
		if (changed != null) changed(index);
		return true;
	}

	/** Scrolls the item at `index` to the top of the viewport. Returns whether the offset changed. */
	public function scrollTo(index:Int):Bool {
		required();
		ensureModelMetrics();
		if (index < 0 || index >= cachedCount) throw new Exception("ListView scroll index is out of range");
		var scroll = requiredScroll();
		return scroll.jumpTo(scroll.offsetX, extentIndex == null ? 0.0 : requiredExtentIndex().startOffset(index));
	}

	internal function attach(mount:ListViewState, view:ListView, scroll:ScrollController, context:BuildContext):Void {
		// Another mount that attached in this frame shows the list too. One from an earlier frame is a list that moved:
		// it mounts in its new place before its old mount is released, and the new mount takes the controller over.
		var current = this.mount;
		var frame = context.frameSerial;
		if (current != null && current != mount && attachedContext == context && attachedFrame == frame)
			throw new Exception("A ListController serves one mounted list at a time");
		var previous = this.view;
		if (previous != null && previous.model != view.model) {
			// Another model's items: nothing measured for the old one holds.
			cachedCount = -1;
			extentIndex = null;
			extentCache.clear();
			extentDependencies.clear();
			itemIds.clear();
		}
		this.mount = mount;
		attachedContext = context;
		attachedFrame = frame;
		this.view = view;
		this.scroll = scroll;
	}

	internal function detach(mount:ListViewState):Void {
		if (this.mount != mount) return;
		this.mount = null;
		attachedContext = null;
		attachedFrame = -1;
		view = null;
		scroll = null;
		itemIds.clear();
		pendingFocusIndex = -1;
	}

	/** Takes the selection the caller gives where it differs from the last one it gave. */
	internal function adopt(index:Int):Void {
		revision.value;
		if (index == given) return;
		given = index;
		selected = index;
	}

	/** The selection as the list shows it: none when the item is gone or disabled. */
	internal function shownSelection():Int {
		var list = required();
		var current = selected;
		return current < -1 || current >= cachedCount || current >= 0 && !list.itemEnabled(current) ? -1 : current;
	}

	internal function rowBuilt(context:BuildContext, index:Int, id:NodeId):Void {
		itemIds.set(index, id);
		if (pendingFocusIndex == index) {
			pendingFocusIndex = -1;
			context.requestFocusAfterLayout(id);
		}
	}

	internal function activateItem(index:Int):Void {
		var activated = required().onItemActivated;
		if (activated != null) activated(index);
	}

	internal function activateOnClick():Bool return required().activateOnClick;

	internal function handleItemKey(context:BuildContext, index:Int, event:UiEvent):Void {
		var list = required();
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
		while (next >= 0 && next < cachedCount && !list.itemEnabled(next)) next += step;
		if (next < 0 || next >= cachedCount) return;
		if (next == index) return;
		event.preventDefault();
		select(next);
		scrollTo(next);
		var target = itemIds.get(next);
		if (target != null) {
			pendingFocusIndex = -1;
			context.requestFocus(target);
		} else {
			pendingFocusIndex = next;
		}
	}

	/** The rows the offset and viewport need, with spacers for the rest of the content. */
	internal function measureRows(context:BuildContext, range:VirtualRange):Void {
		var list = required(), controller = requiredScroll();
		var viewportStyle = list.viewportStyle;
		var viewportHeight = controller.hasMetrics ? controller.viewportHeight.max(1.0)
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : list.fallbackViewportHeight);
		var window = requiredExtentIndex();
		shownRowMeasured = false;
		window.measurePreservingAnchor(viewportHeight, controller, list.virtualization.leadingOverscan,
			list.virtualization.trailingOverscan, cachedUniform, (first, last) -> measureWindow(context, first, last));
		// Follow the offset as the measurement left it: a scroll runs the window again, but keeping the anchor row in
		// place does not.
		controller.follow();
		shownFirst = window.first;
		shownLast = window.last;
		// A kept row does not run again, so its node stays recorded; only rows that left the window are forgotten.
		for (index in [for (index in itemIds.keys()) index]) if (index < window.first || index >= window.last)
			itemIds.remove(index);
		range.first = window.first;
		range.last = window.last;
		range.before = window.count > 0 ? window.startOffset(window.first) : 0.0;
		range.after = window.count > 0 ? (window.totalExtent - window.startOffset(window.last)).max(0.0) : 0.0;
		range.contentStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(window.totalExtent)};
		// Only a row the last window showed can be described with an old extent; a row entering is built as measured.
		range.rowsChanged = shownRowMeasured;
	}

	internal function rowView(index:Int, selection:Int):View {
		var list = required();
		var window = requiredExtentIndex();
		return new ListViewRow(this, list.model, itemKeyAt(index), cachedCount, index, window.extentAt(index),
			selection == index, list.itemLabel(index), list.itemEnabled(index));
	}

	function visibleItemCount():Int {
		if (extentIndex == null) return 1;
		var viewport = requiredExtentIndex();
		if (viewport.count == 0) return 1;
		return (viewport.viewportExtent / viewport.extentAt(viewport.first).max(1.0)).ceil().toInt().max(1);
	}

	internal function ensureModelMetrics(?context:BuildContext):Void {
		if (modelDependencies.current() && cachedCount >= 0 && extentIndex != null) {
			if (context != null) context.retainDependencies(modelDependencies);
			return;
		}
		var list = required();
		var model = list.model;
		var dependencyMark = context == null ? -1 : context.dependencyMarker();
		var count = model.count();
		if (count < 0) throw new Exception("ListView model count must be non-negative");
		var estimatedExtent = model.estimatedExtent();
		if (estimatedExtent <= 0.0
			|| !finite(estimatedExtent)) throw new Exception("ListView estimated extent must be finite and positive");
		cachedUniform = model.extentIsUniform();
		cachedCount = count;
		extentIndex = new VirtualExtentIndex(count,
			estimatedExtent,
			list.fallbackViewportHeight,
			requiredScroll().offsetY,
			list.virtualization.leadingOverscan,
			list.virtualization.trailingOverscan,
			validatedTotalExtent(model));
		if (context != null && dependencyMark >= 0) context.dependenciesSince(dependencyMark, modelDependencies);
	}

	static function validatedTotalExtent(model:ListViewModel):Null<Float> {
		var total = model.totalExtent();
		if (total == null) return null;
		if (total < 0.0 || !finite(total)) throw new Exception("ListView total extent must be finite and non-negative");
		return total;
	}

	function measureWindow(context:BuildContext, first:Int, last:Int):Bool {
		if (extentIndex == null || cachedUniform) return false;
		var model = required().model;
		var indexMetrics = requiredExtentIndex();
		var changed = false;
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
			if (extent <= 0.0
				|| !finite(extent)) throw new Exception('ListView extent for index $index must be finite and positive');
			extentCache.set(itemKey, extent);
			if (indexMetrics.setExtent(index, extent)) {
				changed = true;
				if (index >= shownFirst && index < shownLast) shownRowMeasured = true;
			}
		}
		return changed;
	}

	internal function itemKeyAt(index:Int):String {
		var cached = itemKeys.get(index);
		if (cached != null) return cached;
		var itemKey = required().model.keyAt(index);
		if (itemKey == null || itemKey.isEmpty()) throw new Exception('ListView item $index has an empty key');
		itemKeys.set(index, itemKey);
		return itemKey;
	}

	function required():ListView {
		var result = view;
		if (result == null) throw new Exception("The ListController's list is not mounted");
		return result;
	}

	function requiredScroll():ScrollController {
		var result = scroll;
		if (result == null) throw new Exception("The ListController's list is not mounted");
		return result;
	}

	function requiredExtentIndex():VirtualExtentIndex {
		var result = extentIndex;
		if (result == null) throw new Exception("ListView extent metrics are not initialized");
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** A list's rows, as its window asks for them. */
private class ListRows implements VirtualRows {
	final list:ListController;
	final selection:Int;

	public function new(list:ListController, selection:Int) {
		this.list = list;
		this.selection = selection;
	}

	public function measureRows(context:BuildContext, range:VirtualRange):Void list.measureRows(context, range);

	public function rowKey(index:Int):String return list.itemKeyAt(index);

	public function rowView(index:Int, scopeKey:String):View return list.rowView(index, selection);
}

/**
 * One row, a scope of its own: it holds what it shows and calls its list for the rest, so a row that stays in the
 * window with the same item, place and state is kept, and only rows that come into view build.
 */
private struct ListViewRow implements Component implements Equatable {
	/** The kind of component it is, "list-view-row". */
	public static final Kind = new StyleType("list-view-row");

	final list:ListController;
	final model:ListViewModel;
	final itemKey:String;
	final setSize:Int;
	final index:Int;
	final extent:Float;
	final selected:Bool;
	final label:Null<String>;
	final enabled:Bool;

	public function new(list:ListController, model:ListViewModel, itemKey:String, setSize:Int, index:Int, extent:Float,
			selected:Bool, label:Null<String>, enabled:Bool) {
		this.list = list;
		this.model = model;
		this.itemKey = itemKey;
		this.setSize = setSize;
		this.index = index;
		this.extent = extent;
		this.selected = selected;
		this.label = label;
		this.enabled = enabled;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same ListViewRow. */
	public function equals(other:ListViewRow):Bool {
		return other.list == list && other.model == model && other.itemKey == itemKey && other.setSize == setSize
			&& other.index == index
			&& other.extent == extent && other.selected == selected && other.label == label
			&& other.enabled == enabled;
	}


	public function body(context:BuildContext):ViewRoot {
		// Built here, so what the item reads reruns this row alone.
		var child = model.buildItem(index);
		if (child == null) throw new Exception('ListView model returned null for index $index');
		var style = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(extent),
			background = selected ? context.theme.tokens.selection : Color.rgba(0.0, 0.0, 0.0, 0.0)
		};
		var node = context.createNode(context.rootId("list-item"), LayoutVisualKind.Box, style);
		node.focusable = enabled;
		node.enabled = enabled;
		var states = enabled ? AccessibilityState.Focusable : AccessibilityState.Disabled;
		if (selected) states |= AccessibilityState.Selected;
		node.semantics = new Semantics(AccessibilityRole.CollectionItem, label, states:,
			actions: enabled ? AccessibilityAction.Activate | AccessibilityAction.Select : AccessibilityAction.empty(),
			setSize:, positionInSet: index + 1);
		if (enabled) {
			var row = index, owner = list;
			var onKey = (event:UiEvent) -> owner.handleItemKey(context, row, event);
			node.on(UiEventKind.Click, event -> {
				owner.select(row);
				if (event.button == 0 && owner.activateOnClick()) owner.activateItem(row);
			});
			node.on(UiEventKind.Activate, _ -> {
				owner.select(row);
				owner.activateItem(row);
			});
			node.on(UiEventKind.KeyDown, onKey);
			node.on(UiEventKind.KeyRepeat, onKey);
		}
		node.add(context.buildKeyed(new Key('item:$itemKey'), child));
		list.rowBuilt(context, index, node.id);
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
