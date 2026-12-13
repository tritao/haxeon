package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutNode;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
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
	final itemBuilder:Int->View;
	final itemMetadata:Null<ListViewItemMetadata>;
	final keyForIndex:Null<Int->String>;
	final fallbackViewportHeight:Float;
	final suppliedController:Bool;
	static final GrowAxis:LayoutAxis = LayoutAxis.grow();

	// Only the last window's immutable descriptions, including its two spacers.
	var previousWindow:Array<KeyedView> = [];
	var cachedContentStyle:Null<LayoutStyle> = null;

	/**
	 * A list of `itemCount` items of `itemHeight`, `itemBuilder` building each visible one; for items of varying
	 * height, use `ListView`. Throws when `key` is empty.
	 */
	public function new(key:String,
			itemCount:Int,
			itemHeight:Float,
			@:escaping itemBuilder:Int->View,
			?viewportStyle:LayoutStyle,
			?keyForIndex:Int->String,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata) {
		if (key == null || key.isEmpty()
			|| itemCount < 0 || itemHeight <= 0.0 || !finite(itemHeight) || itemBuilder == null || viewportHeight <= 0.0
			|| !finite(viewportHeight))
			throw "VirtualList requires a stable key, valid dimensions, and an item builder";
		this.key = key;
		this.itemCount = itemCount;
		this.itemHeight = itemHeight;
		this.itemBuilder = itemBuilder;
		this.itemMetadata = itemMetadata;
		this.keyForIndex = keyForIndex;
		this.suppliedController = controller != null;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller == null ? new ScrollController() : controller;
		this.controller.seedViewport(0.0,
			this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportHeight = viewportHeight;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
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

	function windowContent(context:BuildContext):ViewRoot {
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var clampedOffset = controller.offsetY.min((itemCount * itemHeight - viewportHeight).max(0.0));
		var first = itemCount == 0 ? 0 : ((clampedOffset / itemHeight).toInt() - virtualization.leadingOverscan).max(0);
		// Use the trailing overscan as the bottom edge advances within a row. Even with
		// zero overscan, keep enough rows for the last fractional offset before the next row.
		var top = (clampedOffset / itemHeight).toInt();
		var span = viewportHeight / itemHeight;
		var covered = span.ceil().toInt().max(span.toInt() + virtualization.trailingOverscan);
		var last = itemCount.min(top + covered + 1);
		var previousFirst = materializedFirst;

		var rowViews:Array<KeyedView> = [];
		var beforeHeight = first * itemHeight;
		rowViews.push(new KeyedView("before",
			new Spacer("before-spacer", GrowAxis, LayoutAxis.fixed(beforeHeight))));
		for (index in first...last) {
			var slot = index - previousFirst + 1;
			var previous = slot > 0 && slot < previousWindow.length - 1 ? previousWindow[slot] : null;
			if (previous != null && keyForIndex == null) {
				rowViews.push(previous);
				continue;
			}
			var rowKey = keyForIndex == null ? '$index' : keyForIndex(index);
			if (rowKey == null || rowKey.isEmpty()) throw 'VirtualList item $index has an empty key';
			// A custom key can change even when the index stays in the window.
			if (previous != null && (cast previous.view:VirtualCollectionRow).itemKey == rowKey) {
				rowViews.push(previous);
				continue;
			}
			var row = new VirtualCollectionRow(this, rowKey, index);
			rowViews.push(new KeyedView('item:$rowKey', row));
		}
		var afterHeight = (itemCount - last) * itemHeight;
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
		return new Column("virtual-content", rowViews, contentStyle).build(context);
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

	public function body(context:BuildContext):ViewRoot return @:privateAccess list.windowContent(context);
}

/** A row keeps its own reactive reads and follows its stable item key across window updates. */
private class VirtualCollectionRow implements View {
	final list:VirtualList;
	public final itemKey:String;
	final index:Int;

	public function new(list:VirtualList, itemKey:String, index:Int) {
		this.list = list;
		this.itemKey = itemKey;
		this.index = index;
	}

	public function scopeKey():Null<String> return "row";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualCollectionRow)) return false;
		var other:VirtualCollectionRow = cast previous;
		return other.list == list && other.index == index && other.itemKey == itemKey;
	}

	public function body(context:BuildContext):ViewRoot {
		var child = @:privateAccess list.itemBuilder(index);
		if (child == null) throw 'VirtualList item builder returned null for index $index';
		var style = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(list.itemHeight)};
		var node = context.createNode(context.rootId("collection-item"), LayoutVisualKind.Box, style);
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
		node.add(context.buildKeyed(new Key('item:$itemKey'), child));
		return node;
	}
}
