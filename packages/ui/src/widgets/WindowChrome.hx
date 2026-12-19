package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;

/**
	Annotates a view with native window-chrome behavior after it has been built.
	Child regions are emitted after their parent, allowing client controls to
	carve interactive holes out of a larger drag region.
*/
class WindowChrome implements View {
	static final SlotKey = new haxeon.ui.core.Key("window-chrome");

	final child:View;
	final kind:WindowDecorationRegionKind;
	final cursor:Null<CursorShape>;

	/** Marks `child` as a window region of `kind`, such as a drag area or a resize edge, showing `cursor` over it. */
	public function new(kind:WindowDecorationRegionKind, child:View,
			?cursor:CursorShape) {
		if (kind == null || child == null)
			throw new Exception("Window chrome views require a kind and a child");
		this.kind = kind;
		this.child = child;
		this.cursor = cursor;
	}

	public function build(context:BuildContext):ViewRoot {
		var modifier = new haxeon.ui.core.RootModifier {windowDecoration = kind, windowDecorationCursor = cursor};
		return context.withSlot(SlotKey, () -> context.build(child, modifier));
	}
}
