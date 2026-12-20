package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.host.UiHostContext;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;

/** Invisible native resize regions, disabled while maximized or fullscreen. */
struct WindowFrame implements View implements Equatable {
	static final SlotKey = haxeon.ui.core.Key("window-frame");

	final child:Child;
	final controls:Shared<WindowControls>;

	/** The controls' revision when described: a window maximized or restored since is a change. */
	final revision:Int;

	/** Shows `child` with resize edges around it, for a window drawing its own frame. */
	public function new(child:View, controls:WindowControls) {
		this.child = Child(child);
		this.controls = Shared(controls);
		this.revision = controls.revision;
	}
	/** Logical coordinates: resize targets remain usable without scaling with editor zoom. */
	static function resizeRegions(w:Float, h:Float):Array<WindowResizeRegion> {
		if (w <= 0 || h <= 0) return [];
		var edgeX = (w / 2).min(6.0), edgeY = (h / 2).min(6.0);
		var cornerX = (w / 2).min(20.0), cornerY = (h / 2).min(20.0);
		var result:Array<WindowResizeRegion> = [];
		function add(id:String, x:Float, y:Float, width:Float, height:Float, kind:WindowDecorationRegionKind):Void {
			if (width > 0 && height > 0) result.push({id: id, x: x, y: y, width: width, height: height, kind: kind});
		}
		add("north", cornerX, 0, w - 2 * cornerX, edgeY, WindowDecorationRegionKind.ResizeNorth);
		add("south", cornerX, h - edgeY, w - 2 * cornerX, edgeY, WindowDecorationRegionKind.ResizeSouth);
		add("west", 0, cornerY, edgeX, h - 2 * cornerY, WindowDecorationRegionKind.ResizeWest);
		add("east", w - edgeX, cornerY, edgeX, h - 2 * cornerY, WindowDecorationRegionKind.ResizeEast);
		// L-shaped corners extend along the rim without stealing interior controls.
		add("nw-top", 0, 0, cornerX, edgeY, WindowDecorationRegionKind.ResizeNorthwest);
		add("nw-side", 0, edgeY, edgeX, cornerY - edgeY, WindowDecorationRegionKind.ResizeNorthwest);
		add("ne-top", w - cornerX, 0, cornerX, edgeY, WindowDecorationRegionKind.ResizeNortheast);
		add("ne-side", w - edgeX, edgeY, edgeX, cornerY - edgeY, WindowDecorationRegionKind.ResizeNortheast);
		add("sw-bottom", 0, h - edgeY, cornerX, edgeY, WindowDecorationRegionKind.ResizeSouthwest);
		add("sw-side", 0, h - cornerY, edgeX, cornerY - edgeY, WindowDecorationRegionKind.ResizeSouthwest);
		add("se-bottom", w - cornerX, h - edgeY, cornerX, edgeY, WindowDecorationRegionKind.ResizeSoutheast);
		add("se-side", w - edgeX, h - cornerY, edgeX, cornerY - edgeY, WindowDecorationRegionKind.ResizeSoutheast);
		return result;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var style = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
			var root = context.createNode(context.rootId("frame"), LayoutVisualKind.Box, style);
			root.add(child.view.build(context));
			if (controls.value.maximized || controls.value.fullscreen) return root;
			for (region in resizeRegions(context.viewportWidth, context.viewportHeight)) {
				var regionStyle = LayoutStyle {
					positioning = LayoutPositioning.Absolute,
					positionX = region.x,
					positionY = region.y,
					width = LayoutAxis.fixed(region.width),
					height = LayoutAxis.fixed(region.height)
				};
				var node = context.createNode(context.rootId(region.id), LayoutVisualKind.Box, regionStyle);
				node.hitTestSelf = false;
				node.setWindowDecoration(region.kind);
				root.add(node);
			}
			return root;
		});
	}
}

private typedef WindowResizeRegion = {
	var id:String;
	var x:Float;
	var y:Float;
	var width:Float;
	var height:Float;
	var kind:WindowDecorationRegionKind;
}
