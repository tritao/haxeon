package haxeon.ui.core;

import haxeon.ui.core.RenderNode;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.ComputedStyle;

/**
 * What a component's body built on its root: its children, listener counts, semantics and fields. A caller never edits a
 * component's root (it passes a RootModifier, which the scope takes off before reading this), so the root differs from
 * this baseline only when one did, which `callerChanges` reports. Stored by value on the native scope.
 */
internal class ScopeRootBoundary {
	static final DefaultStyle:NodeStyle = NodeStyle();
	static final NoChildren:Array<RenderNode> = [];

	/** The style the body gave the root; a style binding of the body gives it again (ComponentScope.restyleBody). */
	public var style:NodeStyle = DefaultStyle;

	var children:Array<RenderNode> = NoChildren;

	/** The semantics the body gave the root; a label binding of the body gives them again (ComponentScope.describeBody). */
	public var semantics:Null<Semantics> = null;

	var cursor:Null<CursorShape> = null;
	var tabIndex:Int = 0;
	var commandScope:Null<String> = null;
	var windowDecoration:Null<nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionKind> = null;
	var windowDecorationCursor:Null<CursorShape> = null;
	var hitTestBehavior:HitTestBehavior = HitTestBehavior.Auto;
	var focusTrap:Bool = false;
	var commandShortcutFilter:Null<(String) -> Bool> = null;
	var computedStyle:Null<ComputedStyle> = null;
	var focusable:Bool = false;
	var enabled:Bool = true;
	var handlers:Int = 0;
	var outside:Int = 0;
	var resolved:Int = 0;
	var paint:Int = 0;
	var decorations:Int = 0;

	public function new(?root:RenderNode) {
		if (root != null) reset(root);
	}

	/** Records what a new body built on `root`, reusing this boundary's storage. */
	public function reset(root:RenderNode):Void {
		style = root.storedStyle;
		if (root.children.length == 0) {
			if (children != NoChildren) children.truncate(0);
		} else {
			if (children == NoChildren) children = [];
			else children.truncate(0);
			for (child in root.children) children.push(child);
		}
		semantics = root.semantics;
		cursor = root.cursor;
		tabIndex = root.tabIndex;
		commandScope = root.commandScope;
		windowDecoration = root.windowDecoration;
		windowDecorationCursor = root.windowDecorationCursor;
		hitTestBehavior = root.hitTestBehavior;
		focusTrap = root.focusTrap;
		commandShortcutFilter = root.commandShortcutFilter;
		computedStyle = root.computedStyle;
		focusable = root.focusable;
		enabled = root.enabled;
		handlers = root.handlerCount();
		outside = root.outsidePointerDownHandlerCount();
		resolved = root.resolvedHandlerCount();
		paint = root.paintHandlerCount();
		decorations = root.decorationCount();
	}

	/** Replaces `previous` with `next` when an owned child scope refreshes its own root in place. */
	public function replaceChild(previous:RenderNode, next:RenderNode):Void {
		if (children == NoChildren) return;
		for (index in 0...children.length) {
			if (children[index] == previous) {
				children[index] = next;
				return;
			}
		}
	}

	/** Whether `child` is one the body built, or the current root of a nested scope it built. */
	public function owns(child:RenderNode):Bool {
		for (declared in children) {
			if (declared == child) return true;
			var owner = declared.scopeOwner();
			if (owner != null && owner.currentRoot(declared) == child) return true;
		}
		return false;
	}

	/** What a caller changed on `root` since its body built it, or null when nothing did. */
	public function callerChanges(root:RenderNode):Null<String> {
		var styleBits = std.Diff.mask(style, root.storedStyle);
		if (styleBits != 0) return "layout style (fields " + styleBits + ")";
		if (root.cursor != cursor || root.tabIndex != tabIndex || root.commandScope != commandScope
			|| root.windowDecoration != windowDecoration || root.windowDecorationCursor != windowDecorationCursor
			|| root.hitTestBehavior != hitTestBehavior || root.focusTrap != focusTrap
			|| root.commandShortcutFilter != commandShortcutFilter || root.focusable != focusable
			|| root.enabled != enabled) {
			return "node fields";
		}
		if (root.computedStyle != computedStyle) return "computed style";
		if (root.semantics != semantics) return "semantics";
		if (root.handlerCount() != handlers) return "listeners";
		if (root.outsidePointerDownHandlerCount() != outside)
			return "outside-press listeners";
		if (root.resolvedHandlerCount() != resolved) return "resolved callbacks";
		if (root.paintHandlerCount() != paint) return "paint";
		if (root.decorationCount() != decorations) return "decorations";
		if (root.children.length != children.length) return "children";
		// A nested scope that ran again replaced its own root here; the declared child resolves to it.
		for (child in root.children) {
			if (!owns(child)) return "children";
		}
		return null;
	}
}
