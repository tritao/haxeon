import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import nativekit.ffi.NativeKitWindowTypes.NativeCursorShape;

private class CursorShapeProbe {
	public static function run():Int {
		var shapes = [
			CursorShape.Arrow,
			CursorShape.Text,
			CursorShape.Crosshair,
			CursorShape.Hand,
			CursorShape.HorizontalResize,
			CursorShape.VerticalResize,
			CursorShape.NwseResize,
			CursorShape.Move,
			CursorShape.NotAllowed,
			CursorShape.NeswResize
		];
		var native = [
			NativeCursorShape.Arrow,
			NativeCursorShape.Text,
			NativeCursorShape.Crosshair,
			NativeCursorShape.Hand,
			NativeCursorShape.HorizontalResize,
			NativeCursorShape.VerticalResize,
			NativeCursorShape.NwseResize,
			NativeCursorShape.Move,
			NativeCursorShape.NotAllowed,
			NativeCursorShape.NeswResize
		];
		var node = new RenderNode(new NodeId(1));
		if (node.cursor != null || node.windowDecorationCursor != null) return 1;
		for (index in 0...shapes.length) {
			var shape = shapes[index];
			node.cursor = shape;
			node.windowDecorationCursor = shape;
			if (node.cursor != shape || node.windowDecorationCursor != shape) return 2;
			if (shape != native[index]) return 5;
		}
		node.cursor = null;
		node.windowDecorationCursor = null;
		return node.cursor == null && node.windowDecorationCursor == null ? 42 : 4;
	}
}

function main():Int return CursorShapeProbe.run();
