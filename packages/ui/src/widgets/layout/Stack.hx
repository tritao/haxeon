package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.View;

/** Parent-relative positioned composition with native rendering and Haxe hit testing. */
struct Stack implements View implements Equatable {
	/** The style type of its node, "stack". */
	public static final Kind = StyleType("stack");

	static final SlotKey = Key("stack");

	final styleId:Null<String>;
	final layers:Array<StackChild>;

	/** The stack's box, which its layers are positioned in. */
	public final style:LayoutStyle;

	static final EmptyLayers:Array<StackChild> = [];

	/**
	 * Layers placed at their own positions within one box, later and higher `zIndex` layers on top. The stack keeps `layers` as
	 * its own: pass a new array for new layers.
	 */
	public function new(layers:Array<StackChild>, ?style:LayoutStyle, ?styleId:String) {
		this.styleId = styleId;
		this.layers = layers ?? EmptyLayers;
		var merged = defaultStyle();
		merged.assignFrom(style);
		this.style = merged;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var id = context.rootId("stack");
			var root = context.styledLocal(id, LayoutVisualKind.Box,
				StyleIdentity(Kind, styleId), style);
			var computed = root.computedStyle;
			for (layer in layers) {
				var buildLayer = () -> context.withSlot(Key(layer.key), () -> {
					var placement = RootModifier {
						positioning = LayoutPositioning.Absolute,
						positionX = layer.x,
						positionY = layer.y,
						zIndex = layer.zIndex,
						clipToParent = layer.clipToParent
					};
					if (layer.width != null) placement.width = cast layer.width;
					if (layer.height != null) placement.height = cast layer.height;
					return context.build(layer.view.view, placement);
				});
				var child = computed != null ? context.withStyleParent(computed, buildLayer) : buildLayer();
				root.add(child);
			}
			return root;
		});
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}
}

/** A positioned child layer submitted to a Stack. */
struct StackChild implements Equatable {
	/** Identifies the layer among the stack's layers. */
	public final key:String;
	/** What the layer shows. */
	public final view:Child;
	/** Its left edge, from the stack's, in logical pixels. */
	public final x:Float;
	/** Its top edge, from the stack's, in logical pixels. */
	public final y:Float;
	/** Its order: higher layers draw on top and take the pointer first. */
	public final zIndex:Int;
	/** Its width; the view's own when null. */
	public final width:Null<LayoutAxis>;
	/** Its height; the view's own when null. */
	public final height:Null<LayoutAxis>;
	/** Whether the stack's box clips it. */
	public final clipToParent:Bool;

	/** A layer showing `view` at (`x`, `y`). */
	public function new(key:String, view:View, x:Float = 0.0, y:Float = 0.0,
			zIndex:Int = 0, ?width:LayoutAxis, ?height:LayoutAxis,
			clipToParent:Bool = true) {
		if (key == null || key.isEmpty() || view == null || !finite(x) || !finite(y) || zIndex < -32768
			|| zIndex > 32767) {
			throw Exception("Stack children require a key, finite position, view, and valid z-index");
		}
		this.key = key;
		this.view = Child(view);
		this.x = x;
		this.y = y;
		this.zIndex = zIndex;
		this.width = width;
		this.height = height;
		this.clipToParent = clipToParent;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}
