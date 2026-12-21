package haxeon.ui.core;

import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.style.StyleClass;

/** A read-only look at one node of a built subtree (`ViewRoot.walk`): what it is, never a way to change it. */
abstract NodeInfo(RenderNode) {
	@:allow(haxeon.ui.core.ViewRoot) inline function new(node:RenderNode) this = node;

	/** The node's widget ID. */
	public var id:NodeId {
		inline get return this.id;
	}


	/** Where layout placed the node, with the text it shows when that is cut short, or null before layout. */
	public var resolved:Null<haxeon.ui.ResolvedLayoutItem> {
		inline get return this.resolved;
	}


	/** Whether the node takes keyboard focus. */
	public var focusable:Bool {
		inline get return this.focusable;
	}


	/** Whether the node and its subtree take input. */
	public var enabled:Bool {
		inline get return this.enabled;
	}


	/** The widget type its style rules select on, such as "button". */
	public var styleType:Null<String> {
		inline get return this.styleType;
	}


	/** Its accessibility role, or null without semantics. */
	public var role:Null<AccessibilityRole> {
		inline get return this.semantics == null ? null : this.semantics.role;
	}


	/** Whether it has the style class `name`. */
	public inline function hasStyleClass(name:StyleClass):Bool return this.styleClasses.indexOf(name.name) >= 0;
}
