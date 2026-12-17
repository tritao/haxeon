package haxeon.ui.widgets.navigation;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;

/** Bottom navigation: equal items with icon 22 and label 12; the active item is accent and the bar clears the safe area. */
class BottomBar implements Component {
	/** The style type of its root, "bottom-bar". */
	public static final WidgetType = new StyleType("bottom-bar");

	/** The style type of its item, "bottom-bar-item". */
	public static final ItemType = new StyleType("bottom-bar-item");

	/** The style type of its divider, "bottom-bar-divider". */
	public static final DividerType = new StyleType("bottom-bar-divider");

	/** The style type of its items, "bottom-bar-items". */
	public static final ItemsType = new StyleType("bottom-bar-items");

	/** The style type of its icon box, "bottom-bar-icon-box". */
	public static final IconBoxType = new StyleType("bottom-bar-icon-box");

	/** The style type of its badge, "bottom-bar-badge". */
	public static final BadgeType = new StyleType("bottom-bar-badge");

	/**
	 * The bottom safe-area inset new bars start with. The kit's build context cannot see the host, so the application
	 * sets this from `UiHostContext.safeBottom` before building (or sets `bottomInset` on one bar).
	 */
	public static var defaultBottomInset:Float = 0.0;

	/** Identifies the bar among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The destinations, in order. */
	public final items:Array<BottomBarItem>;

	/** The key of the current destination. */
	public final selected:String;

	/** Called with an item's key when the user chooses it. */
	public final onSelect:String->Void;

	/** The bar's box. */
	public final style:LayoutStyle;

	/** Space kept below the items for the device's safe area, in logical pixels. */
	public final bottomInset:Float;

	/** A bottom bar over `items` with `selected` current. Throws when `key` is empty. */
	public function new(key:String, items:Array<BottomBarItem>, selected:String, @:escaping onSelect:String->Void,
			?style:LayoutStyle,
			bottomInset:Float = defaultBottomInset) {
		if (key == null || key.isEmpty()) throw new Exception("Bottom bars require a stable key");
		this.key = key;
		this.items = items == null ? [] : items.copy();
		this.selected = selected == null ? "" : selected;
		this.onSelect = onSelect;
		this.style = style ?? new LayoutStyle();
		this.bottomInset = bottomInset;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is BottomBar)) return false;
		var other:BottomBar = cast previous;
		if (key != other.key || selected != other.selected || onSelect != other.onSelect
			|| bottomInset != other.bottomInset || items.length != other.items.length
			|| haxeon.Diff.mask(style, other.style) != 0) return false;
		for (index in 0...items.length) {
			var a = items[index];
			var b = other.items[index];
			if (a.id != b.id || a.label != b.label || a.badge != b.badge || !haxeon.Equality.equals(a.icon, b.icon))
				return false;
		}
		return true;
	}

	public function body(context:BuildContext):ViewRoot return buildBar(context, context.rootId(WidgetType.name));


	function buildBar(context:BuildContext, id:haxeon.ui.core.WidgetId):RenderNode {
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.TopToBottom;
		rootStyle.width = LayoutAxis.grow();
		rootStyle.background = context.theme.tokens.surfaceRaised;
		var root = NavUi.box(context, id, WidgetType, key, rootStyle);
		var tabs = new Semantics(AccessibilityRole.TabList, "Navigation");
		tabs.orientation = AccessibilityOrientation.Horizontal;
		root.semantics = tabs;

		var dividerStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(1.0),
			background = context.theme.tokens.border
		};
		root.add(NavUi.child(context, "divider", DividerType, dividerStyle));

		var rowStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			padding = new Insets(0.0, 6.0, 0.0, 6.0 + (bottomInset > 0.0 ? bottomInset : 0.0))
		};
		var row = NavUi.child(context, "items", ItemsType, rowStyle);
		for (position in 0...items.length) {
			var item = items[position];
			row.add(context.withScope(new Key("item:" + item.id),
				() -> buildItem(context, item, position)));
		}
		root.add(row);
		return root;
	}

	function buildItem(context:BuildContext, item:BottomBarItem, position:Int):RenderNode {
		var active = item.id == selected;
		var itemStyle = new LayoutStyle {
			width = items.length > 0 ? LayoutAxis.percent(1.0 / items.length) : LayoutAxis.grow(),
			height = LayoutAxis.fixed(56.0),
			direction = LayoutDirection.TopToBottom,
			childAlignX = LayoutAlignmentX.Center,
			childDistribution = LayoutDistribution.Center,
			childGap = 3.0
		};
		var node = NavUi.box(context, context.rootId(ItemType.name), ItemType, item.id, itemStyle);
		node.focusable = true;
		node.enabled = true;
		var semantics = new Semantics(AccessibilityRole.Tab, item.label);
		semantics.actions = AccessibilityAction.Activate;
		if (active) semantics.states |= AccessibilityState.Selected;
		semantics.setSize = items.length;
		semantics.positionInSet = position + 1;
		node.semantics = semantics;
		if (onSelect != null) {
			var chosen = item.id;
			node.onActivate((_:UiEvent) -> onSelect(chosen));
		}

		var accent = context.theme.tokens.accent;
		var foreground = active ? accent : context.theme.tokens.textSecondary;

		var iconBoxStyle = new LayoutStyle {
			width = LayoutAxis.fixed(56.0),
			height = LayoutAxis.fixed(30.0),
			childAlignX = LayoutAlignmentX.Center,
			childDistribution = LayoutDistribution.Center,
			radiusTopLeft = 15.0,
			radiusTopRight = 15.0,
			radiusBottomLeft = 15.0,
			radiusBottomRight = 15.0,
			background = active ? Color.rgba(accent.red, accent.green, accent.blue, 0.14) : NavUi.transparent
		};
		var iconBox = NavUi.child(context, "icon-box", IconBoxType, iconBoxStyle);
		iconBox.add(context.withScope(new Key("icon"),
			() -> new Icon("glyph", item.icon, 22.0, foreground).build(context)));
		if (item.badge != null && item.badge > 0) {
			var countText = item.badge > 99 ? "99+" : '${item.badge}';
			var badgeStyle = new LayoutStyle {
				positioning = LayoutPositioning.Absolute,
				positionX = 33.0,
				positionY = -2.0,
				zIndex = 1,
				clipToParent = false,
				width = LayoutAxis.fit(16.0),
				height = LayoutAxis.fixed(16.0),
				padding = new Insets(4.0, 0.0, 4.0, 0.0),
				childAlignY = LayoutAlignmentY.Center,
				childDistribution = LayoutDistribution.Center,
				direction = LayoutDirection.LeftToRight,
				background = context.theme.tokens.danger,
				radiusTopLeft = 8.0,
				radiusTopRight = 8.0,
				radiusBottomLeft = 8.0,
				radiusBottomRight = 8.0
			};
			var badge = NavUi.child(context, "badge", BadgeType, badgeStyle);
			badge.hitTestSelf = false;
			badge.add(NavUi.label(context, "count", countText, 10.0, NavUi.white));
			iconBox.add(badge);
		}
		node.add(iconBox);
		node.add(NavUi.label(context, "label", item.label, 12.0, foreground));
		return node;
	}
}

/** One destination in a BottomBar; `badge` above zero shows a count. */
typedef BottomBarItem = {
	id:String,
	icon:IconName,
	label:String,
	?badge:Int
};
