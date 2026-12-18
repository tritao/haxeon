package haxeon.ui.widgets.collections;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.core.RenderNode;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.Component;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;

/** Fixed-height virtual list composed from ordinary rows inside ScrollView. */
class VirtualList implements Stateful<VirtualListState> {
	/** The kind of component it is, "virtual-list". */
	public static final Kind = new StyleType("virtual-list");


	/** How many items the list has. */
	public final itemCount:Int;

	/** The height of every item, in logical pixels. */
	public final itemHeight:Float;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/**
	 * The caller's scroll position, to read or move it. Without one the list keeps its own, which lives as long as its
	 * mount.
	 */
	public final controller:Null<ScrollController>;

	final itemBuilder:Null<Int->View>;
	final slotBuilder:Null<Signal<Int>->View>;
	final itemMetadata:Null<ListViewItemMetadata>;
	final keyForIndex:Null<Int->String>;
	final fallbackViewportHeight:Float;
	final rowNodeStyle:NodeStyle;
	final contentStyle:LayoutStyle;
	static final GrowAxis:LayoutAxis = LayoutAxis.grow();

	/**
	 * A fixed-height virtual list whose pooled row slots stay mounted and update in place through a reactive
	 * `Signal<Int>` carrying each slot's current item index.
	 */
	public static function fromSlots(key:String,
			itemCount:Int,
			itemHeight:Float,
			@:escaping slotBuilder:Signal<Int>->View,
			?viewportStyle:LayoutStyle,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata):VirtualList {
		return new VirtualList(itemCount, itemHeight, null, viewportStyle, null, controller, viewportHeight,
			virtualization, itemMetadata, slotBuilder);
	}

	/**
	 * A list of `itemCount` items of `itemHeight`, `itemBuilder` building each visible one; for items of varying
	 * height, use `ListView`.
	 */
	public function new(itemCount:Int,
			itemHeight:Float,
			@:escaping itemBuilder:Null<Int->View>,
			?viewportStyle:LayoutStyle,
			?keyForIndex:Int->String,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata,
			?slotBuilder:Signal<Int>->View) {
		if (itemCount < 0 || itemHeight <= 0.0 || !finite(itemHeight)
			|| (itemBuilder == null && slotBuilder == null) || viewportHeight <= 0.0
			|| !finite(viewportHeight))
			throw new Exception("VirtualList requires valid dimensions, and an item builder");
		this.itemCount = itemCount;
		this.itemHeight = itemHeight;
		this.itemBuilder = itemBuilder;
		this.slotBuilder = slotBuilder;
		this.itemMetadata = itemMetadata;
		this.keyForIndex = keyForIndex;
		this.controller = controller;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.fallbackViewportHeight = viewportHeight;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		this.rowNodeStyle = NodeStyle.of(new LayoutStyle {width = GrowAxis, height = LayoutAxis.fixed(itemHeight)});
		this.contentStyle = new LayoutStyle {width = GrowAxis, height = LayoutAxis.fixed(itemCount * itemHeight)};
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualList)) return false;
		var other:VirtualList = cast previous;
		return itemCount == other.itemCount && itemHeight == other.itemHeight
			&& itemBuilder == other.itemBuilder && slotBuilder == other.slotBuilder && keyForIndex == other.keyForIndex
			&& itemMetadata == other.itemMetadata && controller == other.controller
			&& virtualization == other.virtualization && fallbackViewportHeight == other.fallbackViewportHeight
			&& haxeon.Diff.mask(viewportStyle, other.viewportStyle) == 0;
	}

	public function createState(context:BuildContext):VirtualListState
		return new VirtualListState();

	public function body(context:BuildContext, state:VirtualListState):ViewRoot {
		// Keyboard reveal and scrolling share one controller: the caller's, or the list's own.
		var controller = this.controller ?? state.scroll;
		controller.seedViewport(0.0,
			viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		// ScrollView translates this content in place. Only the window reads the row position.
		state.generation++;
		var scroll = new ScrollView(new VirtualWindow(new VirtualListRows(this, state, controller), state.generation),
			viewportStyle,
			ScrollAxis.Vertical, controller);
		var root = context.createNode(context.rootId("list"), LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Collection) {
			setSize = itemCount,
			orientation = AccessibilityOrientation.Vertical
		};
		root.semantics = semantics;
		var viewport = context.buildKeyed(new Key("scroll-view"), scroll);
		root.add(viewport);
		return root;
	}

	/** The rows the offset and viewport need, with spacers for the rest of the list. */
	function measureRows(state:VirtualListState, controller:ScrollController, range:VirtualRange):Void {
		controller.followRows(itemHeight);
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var clampedOffset = controller.offsetY.min((itemCount * itemHeight - viewportHeight).max(0.0));
		var hasPreviousWindow = state.last > state.first;
		// Use the trailing overscan as the bottom edge advances within a row. Even with
		// zero overscan, keep enough rows for the last fractional offset before the next row.
		var top = itemCount == 0 ? 0 : (clampedOffset / itemHeight).toInt();
		var span = viewportHeight / itemHeight;
		var fullFirst = itemCount == 0 ? 0 : (top - virtualization.leadingOverscan).max(0);
		var fullCovered = span.ceil().toInt().max(span.toInt() + virtualization.trailingOverscan);
		var fullLast = itemCount == 0 ? 0 : itemCount.min(top + fullCovered + 1);
		if (hasPreviousWindow && fullFirst.max(state.first) >= fullLast.min(state.last)) {
			state.largeJumps++;
		} else {
			state.largeJumps = 0;
		}
		var first = fullFirst;
		var last = fullLast;
		if (state.largeJumps >= 2 && itemCount > 0) {
			// Active scrubbing (consecutive zero-overlap jumps): clamp overscan to 0 so
			// off-screen rows aren't built and immediately discarded on the next jump.
			// Keep the +1 row for fractional sub-row offsets so scrolling within a row never exposes a gap.
			first = top;
			last = itemCount.min(top + span.ceil().toInt() + 1);
		}
		if (slotBuilder != null) state.assignSlots(first, last);
		state.first = first;
		state.last = last;
		range.first = first;
		range.last = last;
		range.before = first * itemHeight;
		range.after = (itemCount - last) * itemHeight;
		range.contentStyle = contentStyle;
	}

	function rowKey(state:VirtualListState, index:Int):String {
		if (slotBuilder != null) return state.slotKeys[state.slots[index - state.first]].rawValue;
		var resolver = keyForIndex;
		return resolver != null ? resolveCustomRowKey(resolver, index) : Std.string(index);
	}

	function rowView(state:VirtualListState, index:Int, scopeKey:String):View {
		var builder = slotBuilder;
		if (builder != null) {
			var slotId = state.slots[index - state.first];
			return new VirtualBoundSlot(this, slotId, index, state.slotIndex(slotId, index), builder);
		}
		return new VirtualCollectionRow(this, scopeKey, index);
	}

	/** A slot kept from the last window shows the item at `index` now. */
	function keepRow(state:VirtualListState, context:BuildContext, index:Int, node:RenderNode):Void {
		if (slotBuilder == null) return;
		state.slotIndex(state.slots[index - state.first], index);
		var semantics = node.semantics;
		if (semantics != null && semantics.positionInSet != index + 1) {
			var next = semantics.copyWithLabel(semantics.label);
			next.positionInSet = index + 1;
			node.semantics = next;
			context.touch(node);
		}
	}

	static inline function resolveCustomRowKey(resolver:Int->String, index:Int):String {
		var rowKey = resolver(index);
		if (rowKey == null || rowKey.isEmpty()) throw new Exception('VirtualList item $index has an empty key');
		return rowKey;
	}

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** A list's rows, as its window asks for them. */
private class VirtualListRows implements VirtualRows {
	final list:VirtualList;
	final state:VirtualListState;
	final controller:ScrollController;

	public function new(list:VirtualList, state:VirtualListState, controller:ScrollController) {
		this.list = list;
		this.state = state;
		this.controller = controller;
	}

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		@:privateAccess list.measureRows(state, controller, range);

	public function rowKey(index:Int):String return @:privateAccess list.rowKey(state, index);

	public function rowView(index:Int, scopeKey:String):View
		return @:privateAccess list.rowView(state, index, scopeKey);

	public function keepRow(context:BuildContext, index:Int, node:RenderNode):Void
		@:privateAccess list.keepRow(state, context, index, node);
}

/**
 * The state of one mounted `VirtualList` (ADR 0044): its own scroll position, used when the caller gives none, and its
 * window: the rows it built last, and the pooled slots of a list made with `fromSlots`.
 */
class VirtualListState {
	internal final scroll:ScrollController = new ScrollController();
	/** Counts the list's builds: a window over an earlier one describes its rows again. */
	internal var generation:Int = 0;
	/** The index of the first item built last: the first visible one, less the overscan. */
	internal var first:Int = 0;
	/** The index after the last item built last. */
	internal var last:Int = 0;
	/** How many windows in a row shared no item with the one before: scrubbing, which builds no overscan. */
	internal var largeJumps:Int = 0;
	/** The pooled slot IDs of the window's rows, in order. */
	internal final slots:Array<Int> = [];
	final freeSlots:Array<Int> = [];
	internal final slotKeys:Array<Key> = [];
	final slotIndexes:Array<Signal<Int>> = [];
	var nextSlot:Int = 0;

	internal function new() {}

	/**
	 * Gives each row of the new window a slot: rows still in the window keep theirs, and those that enter take the slots
	 * of rows that left, so a slot's nodes show another item instead of being built again.
	 */
	internal function assignSlots(nextFirst:Int, nextLast:Int):Void {
		var previousFirst = first, previousLast = last;
		var overlapFirst = nextFirst.max(previousFirst), overlapLast = nextLast.min(previousLast);
		if (overlapFirst >= overlapLast) {
			var needed = nextLast - nextFirst;
			while (slots.length > needed) {
				var released = slots.pop();
				if (released != null) freeSlots.push(released);
			}
			while (slots.length < needed) slots.push(allocSlot());
			return;
		}
		var dropLeading = overlapFirst - previousFirst;
		for (index in 0...dropLeading) freeSlots.push(slots[index]);
		if (dropLeading > 0) slots.splice(0, dropLeading);
		for (_ in 0...(previousLast - overlapLast)) {
			var released = slots.pop();
			if (released != null) freeSlots.push(released);
		}
		for (offset in 0...(overlapFirst - nextFirst)) slots.insert(offset, allocSlot());
		for (_ in overlapLast...nextLast) slots.push(allocSlot());
	}

	inline function allocSlot():Int {
		var popped = freeSlots.pop();
		var id = popped != null ? popped : nextSlot++;
		while (slotKeys.length <= id) slotKeys.push(new Key('slot:${slotKeys.length}'));
		return id;
	}

	internal function slotIndex(slotId:Int, index:Int):Signal<Int> {
		while (slotIndexes.length <= slotId) slotIndexes.push(new Signal(index));
		var st = slotIndexes[slotId];
		ReactiveRuntime.withoutTracking(() -> {
			if (st.value != index) st.value = index;
			return 0;
		});
		return st;
	}
}

/** A row keeps its own reactive reads and follows its stable item key across window updates. */
private class VirtualCollectionRow implements Component {
	/** The kind of component it is, "virtual-list-row". */
	public static final Kind = new StyleType("virtual-list-row");

	final list:VirtualList;
	public final scopedKey:String;
	final index:Int;

	public function new(list:VirtualList, scopedKey:String, index:Int) {
		this.list = list;
		this.scopedKey = scopedKey;
		this.index = index;
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualCollectionRow)) return false;
		var other:VirtualCollectionRow = cast previous;
		return other.list == list && other.index == index && other.scopedKey == scopedKey;
	}

	public function body(context:BuildContext):ViewRoot {
		var builder = @:privateAccess list.itemBuilder;
		if (builder == null) throw new Exception('VirtualList item builder is missing for index $index');
		var child = builder(index);
		if (child == null) throw new Exception('VirtualList item builder returned null for index $index');
		var node = context.createResolvedNode(context.rootId("collection-item"), LayoutVisualKind.Box,
			@:privateAccess list.rowNodeStyle);
		var semantics = new Semantics(AccessibilityRole.CollectionItem) {
			setSize = list.itemCount,
			positionInSet = index + 1
		};
		var metadata = @:privateAccess list.itemMetadata;
		if (metadata != null) {
			semantics.label = metadata.labelAt(index);
			node.enabled = metadata.enabledAt(index);
			if (!node.enabled) semantics.states |= haxeon.ui.semantics.Semantics.AccessibilityState.Disabled;
		}
		node.semantics = semantics;
		node.add(context.buildKeyed(new Key(scopedKey), child));
		return node;
	}
}

/** A retained row slot whose structure builds once and updates in place via `slotIndex`. */
private class VirtualBoundSlot implements Component {
	/** The kind of component it is, "virtual-list-slot". */
	public static final Kind = new StyleType("virtual-list-slot");

	static final ContentKey:Key = new Key("content");
	final list:VirtualList;
	final slotId:Int;
	final initialIndex:Int;
	final slotIndex:Signal<Int>;
	final builder:Signal<Int>->View;

	public function new(list:VirtualList, slotId:Int, initialIndex:Int, slotIndex:Signal<Int>,
			@:escaping builder:Signal<Int>->View) {
		this.list = list;
		this.slotId = slotId;
		this.initialIndex = initialIndex;
		this.slotIndex = slotIndex;
		this.builder = builder;
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualBoundSlot)) return false;
		var other:VirtualBoundSlot = cast previous;
		return other.list == list && other.slotId == slotId;
	}

	public function body(context:BuildContext):ViewRoot {
		var child = builder(slotIndex);
		if (child == null) throw new Exception('VirtualList slot builder returned null for slot $slotId');
		var node = context.createResolvedNode(context.rootId("collection-item"), LayoutVisualKind.Box,
			@:privateAccess list.rowNodeStyle);
		var semantics = new Semantics(AccessibilityRole.CollectionItem) {
			setSize = list.itemCount,
			positionInSet = initialIndex + 1
		};
		node.semantics = semantics;
		node.add(context.buildKeyed(ContentKey, child));
		return node;
	}
}
