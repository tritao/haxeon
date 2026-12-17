package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.RenderNode;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.State;
import haxeon.ui.core.Component;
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
class VirtualList implements Component {
	/**
	 * Identifies the list among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */
	public final key:String;

	/** How many items the list has. */
	public final itemCount:Int;

	/** The height of every item, in logical pixels. */
	public final itemHeight:Float;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(get, never):ScrollController;
	var controllerValue:Null<ScrollController>;

	function get_controller():ScrollController {
		var current = controllerValue;
		if (current == null) {
			current = makeController();
			controllerValue = current;
		}
		return current;
	}

	function makeController():ScrollController {
		var result = new ScrollController();
		result.seedViewport(0.0,
			viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		return result;
	}

	/** The index of the first item built in the last frame: the first visible one, less the overscan. */
	public var materializedFirst(default, null):Int;

	/** The index after the last item built in the last frame. */
	public var materializedLast(default, null):Int;
	final itemBuilder:Null<Int->View>;
	final slotBuilder:Null<Signal<Int>->View>;
	final itemMetadata:Null<ListViewItemMetadata>;
	final keyForIndex:Null<Int->String>;
	final fallbackViewportHeight:Float;
	final suppliedController:Bool;
	final rowNodeStyle:NodeStyle;
	static final GrowAxis:LayoutAxis = LayoutAxis.grow();

	var cachedContentStyle:Null<LayoutStyle> = null;
	var consecutiveLargeJumps:Int = 0;
	/** Counts the list's builds: a window over an earlier one describes its rows again. */
	var generation = 0;
	// Active pooled slot IDs in window order when `fromSlots` is used.
	var recycledSlots:Array<Int> = [];
	var freeSlotIds:Array<Int> = [];
	final slotKeys:Array<Key> = [];
	final slotStates:Array<Signal<Int>> = [];
	var nextSlotId:Int = 0;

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
		return new VirtualList(key, itemCount, itemHeight, null, viewportStyle, null, controller, viewportHeight,
			virtualization, itemMetadata, slotBuilder);
	}

	/**
	 * A list of `itemCount` items of `itemHeight`, `itemBuilder` building each visible one; for items of varying
	 * height, use `ListView`. Throws when `key` is empty.
	 */
	public function new(key:String,
			itemCount:Int,
			itemHeight:Float,
			@:escaping itemBuilder:Null<Int->View>,
			?viewportStyle:LayoutStyle,
			?keyForIndex:Int->String,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata,
			?slotBuilder:Signal<Int>->View) {
		if (key == null || key.isEmpty()
			|| itemCount < 0 || itemHeight <= 0.0 || !finite(itemHeight)
			|| (itemBuilder == null && slotBuilder == null) || viewportHeight <= 0.0
			|| !finite(viewportHeight))
			throw new Exception("VirtualList requires a stable key, valid dimensions, and an item builder");
		this.key = key;
		this.itemCount = itemCount;
		this.itemHeight = itemHeight;
		this.itemBuilder = itemBuilder;
		this.slotBuilder = slotBuilder;
		this.itemMetadata = itemMetadata;
		this.keyForIndex = keyForIndex;
		this.suppliedController = controller != null;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controllerValue = controller;
		if (controller != null)
			controller.seedViewport(0.0,
				this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportHeight = viewportHeight;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		this.rowNodeStyle = NodeStyle.of(new LayoutStyle {width = GrowAxis, height = LayoutAxis.fixed(itemHeight)});
		materializedFirst = 0;
		materializedLast = 0;
	}

	public function scopeKey():String return key;

	/** One instance is one list: what it shows changes only through the state and controller its body reads. */
	public function inputsEqual(previous:View):Bool return previous == this;


	public function body(context:BuildContext):ViewRoot {
		// Retain an internally owned controller, but never replace one supplied
		// by the caller. Keyboard reveal and scrolling must share one instance.
		if (!suppliedController) {
			var existing = controllerValue;
			var stored:State<ScrollController> = context.lazyState(context.id("scroll-state"),
				() -> existing != null ? existing : makeController());
			controllerValue = stored.value;
		}
		var controller = this.controller;
		// ScrollView translates this content in place. Only the window reads the row position.
		generation++;
		var scroll = new ScrollView("viewport", new VirtualWindow(new VirtualListRows(this), generation), viewportStyle,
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
	function measureRows(context:BuildContext, range:VirtualRange):Void {
		controller.followRows(itemHeight);
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var clampedOffset = controller.offsetY.min((itemCount * itemHeight - viewportHeight).max(0.0));
		var hasPreviousWindow = materializedLast > materializedFirst;
		// Use the trailing overscan as the bottom edge advances within a row. Even with
		// zero overscan, keep enough rows for the last fractional offset before the next row.
		var top = itemCount == 0 ? 0 : (clampedOffset / itemHeight).toInt();
		var span = viewportHeight / itemHeight;
		var fullFirst = itemCount == 0 ? 0 : (top - virtualization.leadingOverscan).max(0);
		var fullCovered = span.ceil().toInt().max(span.toInt() + virtualization.trailingOverscan);
		var fullLast = itemCount == 0 ? 0 : itemCount.min(top + fullCovered + 1);
		if (hasPreviousWindow && fullFirst.max(materializedFirst) >= fullLast.min(materializedLast)) {
			consecutiveLargeJumps++;
		} else {
			consecutiveLargeJumps = 0;
		}
		var first = fullFirst;
		var last = fullLast;
		if (consecutiveLargeJumps >= 2 && itemCount > 0) {
			// Active scrubbing (consecutive zero-overlap jumps): clamp overscan to 0 so
			// off-screen rows aren't built and immediately discarded on the next jump.
			// Keep the +1 row for fractional sub-row offsets so scrolling within a row never exposes a gap.
			first = top;
			last = itemCount.min(top + span.ceil().toInt() + 1);
		}
		if (slotBuilder != null) assignSlots(first, last);
		materializedFirst = first;
		materializedLast = last;
		range.first = first;
		range.last = last;
		range.before = first * itemHeight;
		range.after = (itemCount - last) * itemHeight;
		var contentStyle = cachedContentStyle;
		if (contentStyle == null) {
			contentStyle = new LayoutStyle {width = GrowAxis, height = LayoutAxis.fixed(itemCount * itemHeight)};
			cachedContentStyle = contentStyle;
		}
		range.contentStyle = contentStyle;
	}

	/**
	 * Gives each row of the new window a slot: rows still in the window keep theirs, and those that enter take the slots
	 * of rows that left, so a slot's nodes show another item instead of being built again.
	 */
	function assignSlots(first:Int, last:Int):Void {
		var previousFirst = materializedFirst, previousLast = materializedLast;
		var overlapFirst = first.max(previousFirst), overlapLast = last.min(previousLast);
		if (overlapFirst >= overlapLast) {
			var needed = last - first;
			while (recycledSlots.length > needed) {
				var released = recycledSlots.pop();
				if (released != null) freeSlotIds.push(released);
			}
			while (recycledSlots.length < needed) recycledSlots.push(allocSlot());
			return;
		}
		var dropLeading = overlapFirst - previousFirst;
		for (index in 0...dropLeading) freeSlotIds.push(recycledSlots[index]);
		if (dropLeading > 0) recycledSlots.splice(0, dropLeading);
		for (_ in 0...(previousLast - overlapLast)) {
			var released = recycledSlots.pop();
			if (released != null) freeSlotIds.push(released);
		}
		for (offset in 0...(overlapFirst - first)) recycledSlots.insert(offset, allocSlot());
		for (_ in overlapLast...last) recycledSlots.push(allocSlot());
	}

	function rowKey(index:Int):String {
		if (slotBuilder != null) return slotKeys[recycledSlots[index - materializedFirst]].rawValue;
		var resolver = keyForIndex;
		return resolver != null ? resolveCustomRowKey(resolver, index) : Std.string(index);
	}

	function rowView(index:Int, scopeKey:String):View {
		var builder = slotBuilder;
		if (builder != null) {
			var slotId = recycledSlots[index - materializedFirst];
			return new VirtualBoundSlot(this, slotId, index, slotState(slotId, index), builder);
		}
		return new VirtualCollectionRow(this, scopeKey, index);
	}

	/** A slot kept from the last window shows the item at `index` now. */
	function keepRow(context:BuildContext, index:Int, node:RenderNode):Void {
		if (slotBuilder == null) return;
		slotState(recycledSlots[index - materializedFirst], index);
		var semantics = node.semantics;
		if (semantics != null && semantics.positionInSet != index + 1) {
			var next = semantics.copyWithLabel(semantics.label);
			next.positionInSet = index + 1;
			node.semantics = next;
			context.touch(node);
		}
	}

	inline function allocSlot():Int {
		var popped = freeSlotIds.pop();
		var id = popped != null ? popped : nextSlotId++;
		while (slotKeys.length <= id) slotKeys.push(new Key('slot:${slotKeys.length}'));
		return id;
	}

	inline function slotState(slotId:Int, index:Int):Signal<Int> {
		while (slotStates.length <= slotId) slotStates.push(new Signal(index));
		var st = slotStates[slotId];
		ReactiveRuntime.withoutTracking(() -> {
			if (st.value != index) st.value = index;
			return 0;
		});
		return st;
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

	public function new(list:VirtualList) this.list = list;

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		@:privateAccess list.measureRows(context, range);

	public function rowKey(index:Int):String return @:privateAccess list.rowKey(index);

	public function rowView(index:Int, scopeKey:String):View return @:privateAccess list.rowView(index, scopeKey);

	public function keepRow(context:BuildContext, index:Int, node:RenderNode):Void
		@:privateAccess list.keepRow(context, index, node);
}

/** A row keeps its own reactive reads and follows its stable item key across window updates. */
private class VirtualCollectionRow implements Component {
	final list:VirtualList;
	public final scopedKey:String;
	final index:Int;

	public function new(list:VirtualList, scopedKey:String, index:Int) {
		this.list = list;
		this.scopedKey = scopedKey;
		this.index = index;
	}

	public function scopeKey():String return "row";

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

	public function scopeKey():String return 'slot:$slotId';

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
