package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutNode;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderScope.ScopeView;
import haxeon.ui.core.State;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.VirtualViewport;
/** Fixed-height virtual list composed from ordinary rows inside ScrollView. */
class VirtualList implements ScopeView {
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

	/**
	 * A list of `itemCount` items of `itemHeight`, `itemBuilder` building each visible one; for items of varying
	 * height, use `ListView`. Throws when `key` is empty.
	 */
	public function new(key:String,
			itemCount:Int,
			itemHeight:Float,
			itemBuilder:Int->View,
			?viewportStyle:LayoutStyle,
			?keyForIndex:Int->String,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?virtualization:VirtualizationPolicy,
			?itemMetadata:ListViewItemMetadata) {
		if (key == null || key.length == 0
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
		this.viewportStyle = viewportStyle == null ? defaultViewportStyle(viewportHeight) : viewportStyle.copy();
		this.controller = controller == null ? new ScrollController() : controller;
		this.controller.seedViewport(0.0,
			this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportHeight = viewportHeight;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		materializedFirst = 0;
		materializedLast = 0;
	}

	public function scopeKey():String return key;

	/** One instance is one list: what it shows changes only through the state and controller its body reads. */
	public function inputsEqual(previous:ScopeView):Bool return previous == this;

	/** A scope of its own: scrolling moves the window, which runs this body again, not the views around it. */
	public function build(context:BuildContext):ViewRoot return context.mountComponent(this);

	public function buildBody(context:BuildContext):ViewRoot {
		// Retain an internally owned controller, but never replace one supplied
		// by the caller. Keyboard reveal and scrolling must share one instance.
		if (!suppliedController) {
			var stored:State<ScrollController> = context.state(context.id("scroll-state"), controller);
			controller = stored.value;
		}
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var virtualWindow = virtualization.fixed(itemCount, itemHeight, viewportHeight, controller.offsetY);
		var first = virtualWindow.first;
		var last = virtualWindow.last;
		materializedFirst = first;
		materializedLast = last;

		var rowViews:Array<KeyedView> = [];
		var beforeHeight = first * itemHeight;
		rowViews.push(new KeyedView("before",
			new Spacer("before-spacer", LayoutAxis.grow(), LayoutAxis.fixed(beforeHeight))));
		for (index in first...last) {
			var rowKey = keyForIndex == null ? Std.string(index) : keyForIndex(index);
			if (rowKey == null || rowKey.length == 0) throw 'VirtualList item $index has an empty key';
			var item = itemBuilder(index);
			if (item == null) throw 'VirtualList item builder returned null for index $index';
			var row = new VirtualCollectionRow("row", rowKey, item, itemCount, index, itemHeight, itemMetadata);
			var slotKey = virtualization.recycleSlots ? 'slot:${index - first}' : 'item:$rowKey';
			rowViews.push(new KeyedView(slotKey, row));
		}
		var afterHeight = (itemCount - last) * itemHeight;
		rowViews.push(new KeyedView("after",
			new Spacer("after-spacer", LayoutAxis.grow(), LayoutAxis.fixed(afterHeight))));

		var contentStyle = new LayoutStyle();
		contentStyle.width = LayoutAxis.grow();
		contentStyle.height = LayoutAxis.fixed(itemCount * itemHeight);
		var content = new Column("virtual-content", rowViews, contentStyle);
		// The rows built depend on the offset.
		var scroll = new ScrollView("viewport", content, viewportStyle, ScrollAxis.Vertical, controller,
			contentFollowsOffset: true);
		var root = context.createNode(context.rootId("list"), LayoutVisualKind.Box);
		root.layout.style.width = viewportStyle.width;
		root.layout.style.height = viewportStyle.height;
		var semantics = new Semantics(AccessibilityRole.Collection);
		semantics.setSize = itemCount;
		semantics.orientation = AccessibilityOrientation.Vertical;
		root.semantics = semantics;
		var viewport = context.withScope(new Key("scroll-view"), () -> scroll.build(context));
		root.add(viewport);
		return root;
	}

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.grow();
		result.height = LayoutAxis.fixed(height);
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class VirtualCollectionRow implements View {
	final key:String;
	final itemKey:String;
	final child:View;
	final setSize:Int;
	final index:Int;
	final height:Float;
	final metadata:Null<ListViewItemMetadata>;

	public function new(key:String,
			itemKey:String,
			child:View,
			setSize:Int,
			index:Int,
			height:Float,
			metadata:Null<ListViewItemMetadata>) {
		this.key = key;
		this.itemKey = itemKey;
		this.child = child;
		this.setSize = setSize;
		this.index = index;
		this.height = height;
		this.metadata = metadata;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			var style = new LayoutStyle();
			style.width = LayoutAxis.grow();
			style.height = LayoutAxis.fixed(height);
			var node = context.createNode(context.rootId("collection-item"), LayoutVisualKind.Box, style);
			var semantics = new Semantics(AccessibilityRole.CollectionItem);
			semantics.setSize = setSize;
			semantics.positionInSet = index + 1;
			if (metadata != null) {
				semantics.label = metadata.labelAt(index);
				node.enabled = metadata.enabledAt(index);
				if (!node.enabled) semantics.states |= haxeon.ui.semantics.Semantics.AccessibilityState.Disabled;
			}
			node.semantics = semantics;
			node.add(new KeyedView('item:$itemKey', child).build(context));
			return node;
		});
	}
}
