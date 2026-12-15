package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutNode;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;

/** Fixed-height virtual list composed from ordinary rows inside ScrollView. */
class VirtualList implements View {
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
	public var controller(default, null):ScrollController;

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
	static final VirtualContentKey:Key = new Key("virtual-content");

	// Only the last window's immutable descriptions, including its two spacers.
	var previousWindow:Array<KeyedView> = [];
	var cachedContentStyle:Null<LayoutStyle> = null;
	// Retained window column patched in place across scroll window shifts.
	var windowNode:Null<RenderNode> = null;
	var windowContext:Null<BuildContext> = null;
	var windowStyleRevision:Int = -1;
	var windowBeforeHeight:Float = -1.0;
	var windowAfterHeight:Float = -1.0;
	var consecutiveLargeJumps:Int = 0;
	var windowRowKeys:Array<String> = [];
	var nextRowKeys:Array<String> = [];
	// Active recycled slot IDs in window order when `virtualization.recycleRows` is enabled.
	var recycledSlots:Array<Int> = [];
	var freeSlotIds:Array<Int> = [];
	final slotKeys:Array<Key> = [];
	final slotStates:Array<Signal<Int>> = [];
	final slotNodes:Array<Null<RenderNode>> = [];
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
		var policy = virtualization == null ? new VirtualizationPolicy(1, 1, true)
			: new VirtualizationPolicy(virtualization.leadingOverscan, virtualization.trailingOverscan, true);
		return new VirtualList(key, itemCount, itemHeight, null, viewportStyle, null, controller, viewportHeight,
			policy, itemMetadata, slotBuilder);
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
			throw "VirtualList requires a stable key, valid dimensions, and an item builder";
		this.key = key;
		this.itemCount = itemCount;
		this.itemHeight = itemHeight;
		this.itemBuilder = itemBuilder;
		this.slotBuilder = slotBuilder;
		this.itemMetadata = itemMetadata;
		this.keyForIndex = keyForIndex;
		this.suppliedController = controller != null;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller == null ? new ScrollController() : controller;
		this.controller.seedViewport(0.0,
			this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportHeight = viewportHeight;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		this.rowNodeStyle = NodeStyle.of(new LayoutStyle {width = GrowAxis, height = LayoutAxis.fixed(itemHeight)});
		materializedFirst = 0;
		materializedLast = 0;
	}

	public function scopeKey():Null<String> return key;

	/** One instance is one list: what it shows changes only through the state and controller its body reads. */
	public function inputsEqual(previous:View):Bool return previous == this;


	public function body(context:BuildContext):ViewRoot {
		// Retain an internally owned controller, but never replace one supplied
		// by the caller. Keyboard reveal and scrolling must share one instance.
		if (!suppliedController) {
			var stored:State<ScrollController> = context.state(context.id("scroll-state"), controller);
			controller = stored.value;
		}
		// ScrollView translates this content in place. Only the window reads the row position.
		var scroll = new ScrollView("viewport", new VirtualListWindow(this), viewportStyle,
			ScrollAxis.Vertical, controller);
		var root = context.createNode(context.rootId("list"), LayoutVisualKind.Box);
		var rootStyle = root.layout.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.layout.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Collection) {
			setSize = itemCount,
			orientation = AccessibilityOrientation.Vertical
		};
		root.semantics = semantics;
		var viewport = context.buildKeyed(new Key("scroll-view"), scroll);
		root.add(viewport);
		return root;
	}

	function windowContent(context:BuildContext, windowView:VirtualListWindow):ViewRoot {
		controller.followRows(itemHeight);
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var clampedOffset = controller.offsetY.min((itemCount * itemHeight - viewportHeight).max(0.0));
		var hasPreviousWindow = windowNode != null && materializedLast > materializedFirst;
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
		var beforeHeight = first * itemHeight;
		var afterHeight = (itemCount - last) * itemHeight;

		var owner = context.activeScopeFor(windowView);
		var retained = windowNode;
		if (retained != null && !context.bypassRetention && windowContext == context && owner != null
			&& owner.root == retained && windowStyleRevision == context.styleRevision
			&& retained.children.length == (materializedLast - materializedFirst) + 2) {
			return patchWindowInPlace(context, retained, first, last, beforeHeight, afterHeight);
		}

		var previousFirst = materializedFirst;
		var rowViews:Array<KeyedView> = [];
		rowViews.push(new KeyedView("before",
			new Spacer("before-spacer", GrowAxis, LayoutAxis.fixed(beforeHeight))));
		var keyResolver = keyForIndex;
		if (keyResolver != null) windowRowKeys.truncate(0);
		if (slotBuilder != null) {
			var builder = slotBuilder;
			for (slotId in recycledSlots) freeSlotIds.push(slotId);
			recycledSlots.truncate(0);
			for (i in 0...slotNodes.length) slotNodes[i] = null;
			for (index in first...last) {
				var slotId = allocSlot();
				recycledSlots.push(slotId);
				rowViews.push(new KeyedView(slotKey(slotId).rawValue,
					new VirtualBoundSlot(this, slotId, index, slotState(slotId, index), builder)));
			}
		} else if (virtualization.recycleRows) {
			for (slotId in recycledSlots) freeSlotIds.push(slotId);
			recycledSlots.truncate(0);
			for (index in first...last) {
				var slotId = allocSlot();
				recycledSlots.push(slotId);
				rowViews.push(new KeyedView(slotKey(slotId).rawValue, new VirtualRecycledRow(this, slotId, index)));
			}
		} else {
			for (index in first...last) {
				var slot = index - previousFirst + 1;
				var previous = slot > 0 && slot < previousWindow.length - 1 ? previousWindow[slot] : null;
				if (keyResolver == null) {
					if (previous != null) {
						rowViews.push(previous);
						continue;
					}
					var scopedKey = 'item:$index';
					rowViews.push(new KeyedView(scopedKey, new VirtualCollectionRow(this, scopedKey, index)));
					continue;
				}
				var rowKey = resolveCustomRowKey(keyResolver, index);
				windowRowKeys.push(rowKey);
				var scopedKey = 'item:$rowKey';
				// A custom key can change even when the index stays in the window.
				if (previous != null && (cast previous.view:VirtualCollectionRow).scopedKey == scopedKey) {
					rowViews.push(previous);
					continue;
				}
				rowViews.push(new KeyedView(scopedKey, new VirtualCollectionRow(this, scopedKey, index)));
			}
		}
		rowViews.push(new KeyedView("after",
			new Spacer("after-spacer", GrowAxis, LayoutAxis.fixed(afterHeight))));

		materializedFirst = first;
		materializedLast = last;
		previousWindow = rowViews;
		var contentStyle = cachedContentStyle;
		if (contentStyle == null) {
			contentStyle = new LayoutStyle {
				width = GrowAxis,
				height = LayoutAxis.fixed(itemCount * itemHeight)
			};
			cachedContentStyle = contentStyle;
		}
		var built = new Column("virtual-content", rowViews, contentStyle).build(context);
		windowNode = @:privateAccess built.node();
		if (slotBuilder != null && windowNode != null) {
			for (i in 0...recycledSlots.length) {
				var slotId = recycledSlots[i];
				while (slotNodes.length <= slotId) slotNodes.push(null);
				slotNodes[slotId] = windowNode.children[i + 1];
			}
		}
		windowContext = context;
		windowStyleRevision = context.styleRevision;
		windowBeforeHeight = beforeHeight;
		windowAfterHeight = afterHeight;
		return built;
	}

	function patchWindowInPlace(context:BuildContext, column:RenderNode, first:Int, last:Int,
			beforeHeight:Float, afterHeight:Float):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(VirtualContentKey);
		defer context.scope = previousScope;
		// Consume the window scope's reserved root ID so entering rows claim their own IDs.
		_ = context.rootId("column");
		var previousStyle = context.styleParent;
		context.styleParent = column.computedStyle;
		defer context.styleParent = previousStyle;

		if (beforeHeight != windowBeforeHeight) {
			var beforeSpacer = column.children[0];
			var beforeStyle = beforeSpacer.layout.style;
			beforeStyle.height = LayoutAxis.fixed(beforeHeight);
			beforeSpacer.layout.style = beforeStyle;
			context.touch(beforeSpacer);
			windowBeforeHeight = beforeHeight;
		}
		if (afterHeight != windowAfterHeight) {
			var afterSpacer = column.children[column.children.length - 1];
			var afterStyle = afterSpacer.layout.style;
			afterStyle.height = LayoutAxis.fixed(afterHeight);
			afterSpacer.layout.style = afterStyle;
			context.touch(afterSpacer);
			windowAfterHeight = afterHeight;
		}

		var previousFirst = materializedFirst;
		var previousLast = materializedLast;
		var overlapFirst = first.max(previousFirst);
		var overlapLast = last.min(previousLast);
		var keyResolver = keyForIndex;
		if (keyResolver != null) nextRowKeys.truncate(0);

		if (previousWindow.length > 0) previousWindow.truncate(0);
		if (virtualization.recycleRows || slotBuilder != null) {
			patchRecycledWindow(context, column, first, last, previousFirst, previousLast, overlapFirst, overlapLast);
		} else if (overlapFirst >= overlapLast) {
			while (column.children.length > 2) column.children[column.children.length - 2].detach();
			var slot = 1;
			for (index in first...last) {
				var scopedKey = if (keyResolver != null) {
					var rowKey = resolveCustomRowKey(keyResolver, index);
					nextRowKeys.push(rowKey);
					'item:$rowKey';
				} else 'item:$index';
				var rowRoot = context.buildKeyed(new Key(scopedKey),
					new VirtualCollectionRow(this, scopedKey, index));
				column.insertChild(slot++, @:privateAccess rowRoot.node());
			}
		} else {
			var dropLeading = overlapFirst - previousFirst;
			for (_ in 0...dropLeading) column.children[1].detach();
			var dropTrailing = previousLast - overlapLast;
			for (_ in 0...dropTrailing) column.children[column.children.length - 2].detach();

			var leadSlot = 1;
			for (index in first...overlapFirst) {
				var scopedKey = if (keyResolver != null) {
					var rowKey = resolveCustomRowKey(keyResolver, index);
					nextRowKeys.push(rowKey);
					'item:$rowKey';
				} else 'item:$index';
				var rowRoot = context.buildKeyed(new Key(scopedKey),
					new VirtualCollectionRow(this, scopedKey, index));
				column.insertChild(leadSlot++, @:privateAccess rowRoot.node());
			}
			if (keyResolver != null) {
				var keptStartSlot = leadSlot;
				var keptOffsetInPrevious = overlapFirst - previousFirst;
				for (offset in 0...(overlapLast - overlapFirst)) {
					var index = overlapFirst + offset;
					var previousKey = windowRowKeys[keptOffsetInPrevious + offset];
					var rowKey = resolveCustomRowKey(keyResolver, index);
					nextRowKeys.push(rowKey);
					if (rowKey != previousKey) {
						var slot = keptStartSlot + offset;
						column.children[slot].detach();
						var scopedKey = 'item:$rowKey';
						var rowRoot = context.buildKeyed(new Key(scopedKey),
							new VirtualCollectionRow(this, scopedKey, index));
						column.insertChild(slot, @:privateAccess rowRoot.node());
					}
				}
			}
			for (index in overlapLast...last) {
				var scopedKey = if (keyResolver != null) {
					var rowKey = resolveCustomRowKey(keyResolver, index);
					nextRowKeys.push(rowKey);
					'item:$rowKey';
				} else 'item:$index';
				var rowRoot = context.buildKeyed(new Key(scopedKey),
					new VirtualCollectionRow(this, scopedKey, index));
				column.insertChild(column.children.length - 1, @:privateAccess rowRoot.node());
			}
		}

		materializedFirst = first;
		materializedLast = last;
		if (keyResolver != null) {
			var previousKeys = windowRowKeys;
			windowRowKeys = nextRowKeys;
			nextRowKeys = previousKeys;
		}
		return column;
	}

	inline function allocSlot():Int {
		var popped = freeSlotIds.pop();
		var id = popped != null ? popped : nextSlotId++;
		while (slotKeys.length <= id) slotKeys.push(new Key('slot:${slotKeys.length}'));
		return id;
	}

	inline function slotKey(slotId:Int):Key return slotKeys[slotId];

	inline function slotState(slotId:Int, index:Int):Signal<Int> {
		while (slotStates.length <= slotId) slotStates.push(new Signal(index));
		var st = slotStates[slotId];
		ReactiveRuntime.withoutTracking(() -> {
			if (st.value != index) st.value = index;
			return 0;
		});
		return st;
	}

	function mountSlot(context:BuildContext, slotId:Int, index:Int):RenderNode {
		var builder = slotBuilder;
		if (builder != null) {
			var st = slotState(slotId, index);
			var existing = slotId < slotNodes.length ? slotNodes[slotId] : null;
			if (existing != null) {
				var sem = existing.semantics;
				if (sem != null && sem.positionInSet != index + 1) {
					var nextSem = sem.copyWithLabel(sem.label);
					nextSem.positionInSet = index + 1;
					existing.semantics = nextSem;
					context.touch(existing);
				}
				return existing;
			}
			var rowRoot = context.buildKeyed(slotKey(slotId), new VirtualBoundSlot(this, slotId, index, st, builder));
			var node = @:privateAccess rowRoot.node();
			while (slotNodes.length <= slotId) slotNodes.push(null);
			slotNodes[slotId] = node;
			return node;
		}
		var rowRoot = context.buildKeyed(slotKey(slotId), new VirtualRecycledRow(this, slotId, index));
		return @:privateAccess rowRoot.node();
	}

	function patchRecycledWindow(context:BuildContext, column:RenderNode, first:Int, last:Int,
			previousFirst:Int, previousLast:Int, overlapFirst:Int, overlapLast:Int):Void {
		if (overlapFirst >= overlapLast) {
			var needed = last - first;
			while (recycledSlots.length > needed) {
				column.children[column.children.length - 2].detach();
				var released = recycledSlots.pop();
				if (released != null) {
					freeSlotIds.push(released);
					if (released < slotNodes.length) slotNodes[released] = null;
				}
			}
			for (offset in 0...needed) {
				var index = first + offset;
				if (offset < recycledSlots.length) {
					var slotId = recycledSlots[offset];
					var nextNode = mountSlot(context, slotId, index);
					if (column.children[offset + 1] != nextNode) {
						column.children[offset + 1].detach();
						column.insertChild(offset + 1, nextNode);
					}
				} else {
					var slotId = allocSlot();
					recycledSlots.push(slotId);
					column.insertChild(column.children.length - 1, mountSlot(context, slotId, index));
				}
			}
			return;
		}
		var dropLeading = overlapFirst - previousFirst;
		if (dropLeading > 0) {
			for (i in 0...dropLeading) {
				column.children[1].detach();
				freeSlotIds.push(recycledSlots[i]);
			}
			recycledSlots.splice(0, dropLeading);
		}
		var dropTrailing = previousLast - overlapLast;
		for (_ in 0...dropTrailing) {
			column.children[column.children.length - 2].detach();
			var released = recycledSlots.pop();
			if (released != null) freeSlotIds.push(released);
		}
		var leadSlot = 1;
		for (index in first...overlapFirst) {
			var slotId = allocSlot();
			recycledSlots.insert(leadSlot - 1, slotId);
			column.insertChild(leadSlot++, mountSlot(context, slotId, index));
		}
		for (index in overlapLast...last) {
			var slotId = allocSlot();
			recycledSlots.push(slotId);
			column.insertChild(column.children.length - 1, mountSlot(context, slotId, index));
		}
		// Any slot still on the free list stayed detached this frame and its scope will unmount.
		if (slotBuilder != null) {
			for (slotId in freeSlotIds)
				if (slotId < slotNodes.length) slotNodes[slotId] = null;
		}
	}

	static inline function resolveCustomRowKey(resolver:Int->String, index:Int):String {
		var rowKey = resolver(index);
		if (rowKey == null || rowKey.isEmpty()) throw 'VirtualList item $index has an empty key';
		return rowKey;
	}

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class VirtualListWindow implements View {
	final list:VirtualList;

	public function new(list:VirtualList) this.list = list;

	public function scopeKey():Null<String> return "window";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualListWindow)) return false;
		var other:VirtualListWindow = cast previous;
		return other.list == list;
	}

	public function body(context:BuildContext):ViewRoot return @:privateAccess list.windowContent(context, this);
}

/** A row keeps its own reactive reads and follows its stable item key across window updates. */
private class VirtualCollectionRow implements View {
	final list:VirtualList;
	public final scopedKey:String;
	final index:Int;

	public function new(list:VirtualList, scopedKey:String, index:Int) {
		this.list = list;
		this.scopedKey = scopedKey;
		this.index = index;
	}

	public function scopeKey():Null<String> return "row";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualCollectionRow)) return false;
		var other:VirtualCollectionRow = cast previous;
		return other.list == list && other.index == index && other.scopedKey == scopedKey;
	}

	public function body(context:BuildContext):ViewRoot {
		var builder = @:privateAccess list.itemBuilder;
		if (builder == null) throw 'VirtualList item builder is missing for index $index';
		var child = builder(index);
		if (child == null) throw 'VirtualList item builder returned null for index $index';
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

/** A recycled row slot whose RenderScope persists across item indices when `VirtualizationPolicy.recycleRows` is on. */
private class VirtualRecycledRow implements View {
	static final ContentKey:Key = new Key("content");
	final list:VirtualList;
	final slotId:Int;
	final index:Int;

	public function new(list:VirtualList, slotId:Int, index:Int) {
		this.list = list;
		this.slotId = slotId;
		this.index = index;
	}

	public function scopeKey():Null<String> return 'slot:$slotId';

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualRecycledRow)) return false;
		var other:VirtualRecycledRow = cast previous;
		return other.list == list && other.slotId == slotId && other.index == index;
	}

	public function body(context:BuildContext):ViewRoot {
		var builder = @:privateAccess list.itemBuilder;
		if (builder == null) throw 'VirtualList item builder is missing for index $index';
		var child = builder(index);
		if (child == null) throw 'VirtualList item builder returned null for index $index';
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
		node.add(context.buildKeyed(ContentKey, child));
		return node;
	}
}

/** A retained row slot whose structure builds once and updates in place via `slotIndex`. */
private class VirtualBoundSlot implements View {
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

	public function scopeKey():Null<String> return 'slot:$slotId';

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualBoundSlot)) return false;
		var other:VirtualBoundSlot = cast previous;
		return other.list == list && other.slotId == slotId;
	}

	public function body(context:BuildContext):ViewRoot {
		var child = builder(slotIndex);
		if (child == null) throw 'VirtualList slot builder returned null for slot $slotId';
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
