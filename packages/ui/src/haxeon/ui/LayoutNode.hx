package haxeon.ui;

import nativekit.ffi.NativeKitUI;

/** Render/layout node submitted to NativeUI. Unified with `RenderNode`. */
typedef LayoutNode = haxeon.ui.core.RenderNode;

/** Rendering/layout representation, independent from semantic role. */
typedef LayoutVisualKind = NativeKitUI.UiLayoutVisualKind;

/** How layout cuts text wider than its width, with an ellipsis standing for what it leaves out. */
enum TextTruncation {
	/** All of it, overflowing. */
	None;

	/** Its start, then the ellipsis. */
	End;

	/** Its start and its end around the ellipsis. */
	Middle;
}
