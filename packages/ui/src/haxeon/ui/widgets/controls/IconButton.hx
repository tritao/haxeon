package haxeon.ui.widgets.controls;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.widgets.controls.Button;

import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.Icon;

/** Accessible icon-only button with a required non-visual label. */
class IconButton implements Component {
	/** The class an icon button adds to `Button.WidgetType`. */
	public static final IconButtonClass = new StyleClass("icon-button");

	static final IconClasses = [IconButtonClass];

	/** Identifies the button among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The icon shown. */
	public final icon:IconName;

	/** The button's accessible name, which assistive technology reads and a tooltip may show: required. */
	public final label:String;

	/** The button's box. */
	public final style:LayoutStyle;

	/** Whether the button reacts to input. */
	public final enabled:Bool;

	/** Called when the button is activated by a click, a tap, or the keyboard. */
	public final onClick:Null<Void->Void>;

	/** A button showing `icon` and named `label`. Throws when `key` or `label` is empty. */
	public function new(key:String,
			icon:IconName,
			label:String,
			?onClick:Void->Void,
			?style:LayoutStyle,
			enabled:Bool = true) {
		if (key == null || key.isEmpty()
			|| label == null
			|| label.isEmpty()) throw new Exception("Icon buttons require a stable key and accessible label");
		this.key = key;
		this.icon = icon;
		this.label = label;
		this.onClick = onClick;
		this.style = style ?? new LayoutStyle();
		this.enabled = enabled;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is IconButton)) return false;
		var other:IconButton = cast previous;
		return key == other.key && haxeon.Equality.equals(icon, other.icon) && label == other.label
			&& haxeon.Diff.mask(style,
			other.style) == 0 && enabled == other.enabled && (onClick == null) == (other.onClick == null);
	}

	public function body(context:BuildContext):ViewRoot return buildButton(context,
		context.rootId("icon-button"));


	function buildButton(context:BuildContext, id:haxeon.ui.core.WidgetId):RenderNode {
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = new StyleIdentity(Button.WidgetType, key, key, IconClasses);
		var computed = context.resolveStyled(id, identity, style, authored, null);
		var node = context.createResolvedNode(id, LayoutVisualKind.Box, computed.toNodeStyle());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(AccessibilityRole.Button, label);
		semantics.actions = AccessibilityAction.Activate;
		if (!enabled) semantics.states |= AccessibilityState.Disabled;
		node.semantics = semantics;
		if (enabled && onClick != null) {
			var latest = context.latestOf(this);
			var activate = (_:UiEvent) -> {
				var handler = latest().onClick;
				if (handler != null) handler();
			};
			node.onActivate(activate);
		}
		var foreground = context.theme.buttonLabelColor(enabled, node.style.background);
		node.add(new Icon("glyph", icon, 16.0, foreground).build(context));
		return node;
	}
}
