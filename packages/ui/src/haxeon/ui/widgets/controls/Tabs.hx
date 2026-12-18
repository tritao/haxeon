package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Component;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.icons.IconName;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeTokens;

/**
 * Scrollable tab strip over the selected tab's page. A local strip keeps the user's selection itself; a controlled one
 * shows the caller's `selectedKey` and only reports the user's choice through `onChange`.
 */
class Tabs implements Stateful<TabsState> {
	/** The style type of Tabs's nodes, "tabs". */
	public static final WidgetType = new StyleType("tabs");

	/** The class of each tab's button. */
	public static final HeaderClass = new StyleClass("tab-header");

	/** The class of a tab's close button. */
	public static final CloseClass = new StyleClass("tab-close");

	/** The theme's rules for tab headers and close buttons, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, HeaderClass), [
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.tabHeaderFontSize),
			StyleValue.background(ThemeRules.Clear),
			StyleValue.padding(new Insets(10.0, 6.0, 10.0, 6.0))
		].concat(StyleValue.radiusAll(0.0))),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, HeaderClass, StyleState.Hovered),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceRaised, HeaderClass, StyleState.Selected),
		ThemeRules.clearBackground(Button.WidgetType, HeaderClass, StyleState.Disabled),
		ThemeRules.border(Button.WidgetType, \ThemeTokens.focusRing, 1.0, HeaderClass, StyleState.Focused),
		ThemeRules.clearBackground(Button.WidgetType, CloseClass),
		ThemeRules.clearBackground(Button.WidgetType, CloseClass, StyleState.Focused),
		ThemeRules.clearBackground(Button.WidgetType, CloseClass, StyleState.Pressed),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, CloseClass, StyleState.Hovered),
		ThemeRules.clearBackground(Button.WidgetType, CloseClass, StyleState.Disabled)
	];

	/** Identifies the strip among its siblings, so its selection survives rebuilds: required, and never empty. */
	public final key:String;
	/** The tabs, in header order. */
	public final items:Array<TabItem>;

	/**
	 * The key of the selected tab; an empty or unknown key selects the first enabled tab. A local strip starts from it
	 * and then shows the user's choice here.
	 */
	public var selectedKey(default, null):String;
	/** Whether selection is kept by the strip or supplied by the caller. */
	public final selectionMode:TabsSelectionMode;
	/** The box holding the header strip and the selected page. */
	public final style:LayoutStyle;

	/** Called with the key of the tab the user selects. */
	public final onChange:Null<String->Void>;
	/** Called with a tab's key when the user starts dragging it, for dock hosts. */
	public final onTabDragStart:Null<String->UiEvent->Void>;
	/** Called with the dragged tab's key as the pointer moves during a tab drag. */
	public final onTabDragMove:Null<String->UiEvent->Void>;
	/** Called with the dragged tab's key when the pointer is released. */
	public final onTabDragEnd:Null<String->UiEvent->Void>;
	/** Called with the dragged tab's key when a tab drag is abandoned, as by Escape or a lost pointer capture. */
	public final onTabDragCancel:Null<String->UiEvent->Void>;
	/** Requests a menu for an enabled tab without changing the selected page. */
	public final onTabContextMenu:Null<String->UiEvent->Void>;
	/**
	 * Called while the strip builds with each tab's header, the strip's own node around its button, so dock hosts can
	 * register geometry or add to it. It shapes what the strip builds, so a new function always builds the strip again.
	 */
	public final onTabHeaderBuilt:Null<String->RenderNode->Void>;
	/** Fixed actions beside the scrolling tab strip. */
	public final headerTrailing:Null<View>;

	/**
	 * Whether a page stays mounted once shown, so it keeps its state while another tab is selected, until its tab goes
	 * or the strip unmounts. Otherwise only the selected page is mounted, and a page selected again starts afresh.
	 */
	public final keepPages:Bool;

	/**
	 * A tab strip over `items` with `selectedKey` selected. The drag callbacks and `selectionMode` are for dock hosts;
	 * callers give these and the later inputs by name (`new Tabs("tabs", items, tab, select, selectionMode: Controlled)`).
	 * Throws when `key` is empty or two tabs share a key.
	 */
	public function new(key:String,
			items:Array<TabItem>,
			selectedKey:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			?onTabDragStart:String->UiEvent->Void,
			?onTabDragMove:String->UiEvent->Void,
			?onTabDragEnd:String->UiEvent->Void,
			?onTabDragCancel:String->UiEvent->Void,
			?selectionMode:TabsSelectionMode,
			?onTabHeaderBuilt:String->RenderNode->Void,
			?onTabContextMenu:String->UiEvent->Void,
			?headerTrailing:View,
			keepPages:Bool = false) {
		if (key == null || key.isEmpty()) throw new Exception("Tabs require a stable key");
		this.key = key;
		this.items = items == null ? [] : items.copy();
		this.selectedKey = selectedKey == null ? "" : selectedKey;
		this.selectionMode = selectionMode == null ? TabsSelectionMode.Local : selectionMode;
		this.style = defaultStyle().overriddenBy(style);
		this.onChange = onChange;
		this.onTabDragStart = onTabDragStart;
		this.onTabDragMove = onTabDragMove;
		this.onTabDragEnd = onTabDragEnd;
		this.onTabDragCancel = onTabDragCancel;
		this.onTabHeaderBuilt = onTabHeaderBuilt;
		this.onTabContextMenu = onTabContextMenu;
		this.headerTrailing = headerTrailing;
		this.keepPages = keepPages;
		var keys:Map<String, Bool> = new Map();
		for (item in this.items) {
			if (item == null || keys.exists(item.key)) throw new Exception("Tab keys must be unique");
			keys.set(item.key, true);
		}
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Tabs)) return false;
		var other:Tabs = cast previous;
		if (key != other.key || selectionMode != other.selectionMode || items.length != other.items.length
			|| haxeon.Diff.mask(style, other.style) != 0 || headerTrailing != other.headerTrailing
			|| onTabHeaderBuilt != other.onTabHeaderBuilt || (onChange == null) != (other.onChange == null)
			|| (onTabContextMenu == null) != (other.onTabContextMenu == null) || dragged() != other.dragged()
			|| keepPages != other.keepPages)
			return false;
		// A local strip's own selection outlives the key it started from.
		if (selectionMode == TabsSelectionMode.Controlled && selectedKey != other.selectedKey) return false;
		for (index in 0...items.length) if (!items[index].sameAs(other.items[index])) return false;
		return true;
	}


	public function createState(context:BuildContext):TabsState
		return new TabsState(selectedKey);

	public function body(context:BuildContext, state:TabsState):ViewRoot {
		var rootId = context.rootId("tabs");
		var active = selectionMode == TabsSelectionMode.Controlled ? selectedKey : state.selected;
		if (!isEnabled(active)) active = firstEnabled();
		selectedKey = active;
		var latest = context.latestOf(this);
		var select = (next:String) -> {
			var tabs = latest();
			if (next == tabs.selectedKey) return;
			if (tabs.selectionMode == TabsSelectionMode.Local) {
				tabs.selectedKey = next;
				state.selected = next;
			}
			var handler = tabs.onChange;
			if (handler != null) handler(next);
		};

		var rootIdentity = new StyleIdentity(WidgetType, key, key);
		var rootComputed = context.resolveStyled(rootId, rootIdentity, style);
		var root = context.createResolvedNode(rootId, LayoutVisualKind.Box, rootComputed.toNodeStyle());
		context.applyStyled(root, rootIdentity, rootComputed);
		var tabsSemantics = new Semantics(AccessibilityRole.TabList, "Tabs");
		tabsSemantics.orientation = AccessibilityOrientation.Horizontal;
		root.semantics = tabsSemantics;
		var trailing = headerTrailing;
		var strip = scrollStrip(buildStrip(context, state, rootComputed, active, select, latest), context, state,
			active,
			trailing == null ? LayoutAxis.stretch() : LayoutAxis.grow());
		if (trailing != null) {
			var headerStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight),
				direction = LayoutDirection.LeftToRight,
				childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center
			};
			var header = context.createNode(context.rootId("header-with-actions"), LayoutVisualKind.Box, headerStyle);
			header.hitTestSelf = false;
			header.add(strip);
			header.add(context.withScope(new Key("header-actions"), () -> context.build(trailing)));
			root.add(header);
		} else root.add(strip);

		var selectedItem:Null<TabItem> = null;
		for (item in items) if (item.key == active) {
			selectedItem = item;
			break;
		}
		if (selectedItem != null) {
			var item:TabItem = cast selectedItem;
			var page:View = new TabPage(item);
			root.add(context.withScope(new Key("panel:" + item.key),
				() -> context.withStyleParent(rootComputed, () -> page.build(context))));
		}
		// Kept pages stay mounted while their tab is in the strip: one selected again has its state.
		if (keepPages) for (item in items) if (item.key != active)
			context.withScope(new Key("panel:" + item.key), () -> context.keepAlive(TabPage.ScopeKey));
		return root;
	}

	function buildStrip(context:BuildContext,
			state:TabsState,
			rootComputed:ComputedStyle,
			active:String,
			@:escaping select:String->Void,
			@:escaping latest:Void->Tabs):RenderNode {
		var stripStyle = new LayoutStyle {
			width = LayoutAxis.fit(),
			height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight),
			direction = LayoutDirection.LeftToRight,
			childGap = 4.0
		};
		var strip = context.createNode(context.rootId("tab-strip"), LayoutVisualKind.Box, stripStyle);
		var buttonNodes:Array<ViewRoot> = [];
		// The close targets of the tabs shown now: a closed tab's goes with it.
		var closeTargets:Map<String, TabCloseTarget> = new Map();
		var drag = dragged() ? state.drag : null;
		for (item in items) {
			var tabKey = item.key;
			var buttonStyle = new LayoutStyle();
			buttonStyle.height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight);
			var tabName = item.label + (item.badgeCount > 0 ? ", " + item.badgeCount : "");
			var tabSemantics = new Semantics(AccessibilityRole.Tab, tabName);
			tabSemantics.actions = AccessibilityAction.Select;
			var button = new Button(item.displayLabel == null ? item.label : item.displayLabel, buttonStyle,
				key: tabKey, enabled: item.enabled, variant: ButtonVariant.Navigation, selected: tabKey == active,
				classes: [Tabs.HeaderClass], leadingIcon: item.icon, leadingView: item.iconView,
				trailingView: item.badgeCount > 0 ? new CountBadge(item.badgeCount) : null, iconSize: 14.0,
				accessibilityLabel: tabName, onClickEvent: event -> {
					if (event.kind == UiEventKind.Activate || event.button == 0) select(tabKey);
				}, semantics: tabSemantics);
			// What the strip adds to each tab button goes through its modifier: the button owns its root.
			var tabIndex = buttonNodes.length;
			var buttonModifier = new RootModifier();
			var closeTarget:Null<TabCloseTarget> = null;
			if (item.onClose != null) {
				var target = state.closeTargets.get(tabKey) ?? new TabCloseTarget();
				closeTargets.set(tabKey, target);
				trackFocus(buttonModifier, target);
				closeTarget = target;
			}
			if (drag != null) installTabDragHandlers(buttonModifier, tabKey, drag, latest);
			if (item.enabled && onTabContextMenu != null) {
				var requestMenu = (event:UiEvent) -> {
					var handler = latest().onTabContextMenu;
					if (handler == null) return;
					handler(tabKey, event);
					event.preventDefault();
					event.stopPropagation();
				};
				buttonModifier.on(UiEventKind.PointerDown, event -> {
					if (event.button == 1) requestMenu(event);
				});
				buttonModifier.on(UiEventKind.KeyDown, event -> {
					if (event.isContextMenuRequest()) requestMenu(event);
				});
			}
			buttonModifier.on(UiEventKind.KeyDown, event -> {
				var direction = event.key == UiKey.Right
					|| event.key == UiKey.Down ? 1 : event.key == UiKey.Left || event.key == UiKey.Up ? -1 : 0;
				if (direction == 0 || buttonNodes.length == 0) return;
				var nextIndex = tabIndex;
				for (_ in 0...buttonNodes.length) {
					nextIndex = (nextIndex + direction + buttonNodes.length) % buttonNodes.length;
					if (items[nextIndex].enabled) break;
				}
				if (items[nextIndex].enabled) {
					select(items[nextIndex].key);
					context.requestFocus(buttonNodes[nextIndex].id);
					event.preventDefault();
				}
			});
			var buttonNode = context.withStyleParent(rootComputed, () -> {
				return context.withScope(new Key(tabKey), () -> context.build(button, buttonModifier));
			});
			var headerStyle = new LayoutStyle {
				direction = LayoutDirection.TopToBottom,
				height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight)
			};
			var header = context.createNode(context.rootId("tab-header:" + tabKey), LayoutVisualKind.Box, headerStyle);
			header.hitTestSelf = false;
			if (item.enabled && item.onClose != null) header.on(UiEventKind.Click, event -> {
				if (event.button != 2) return;
				event.preventDefault();
				event.stopPropagation();
				closeTab(latest(), tabKey);
			}, UiEventPhase.Capture);
			var headerContent = closeTarget == null ? buttonNode : buildClosableHeader(context, item, buttonNode,
				closeTarget, latest);
			header.add(headerContent);
			// Inactive accents are fully transparent and have no layout or hit-test effect.
			if (tabKey == active) {
				var indicatorStyle = new LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.fixed(2.0),
					positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute,
					zIndex = 1,
					clipToParent = true,
					background = context.theme.tokens.accent
				};
				var indicator = context.createNode(context.rootId("tab-indicator:" + tabKey),
					LayoutVisualKind.Box,
					indicatorStyle);
				indicator.hitTestSelf = false;
				header.add(indicator);
			}
			strip.add(header);
			buttonNodes.push(buttonNode);
			// The header is the strip's own node around the button: hosts may add to it.
			if (onTabHeaderBuilt != null) onTabHeaderBuilt(tabKey, header);
		}
		state.closeTargets = closeTargets;
		return strip;
	}

	/** Keep intrinsic header widths; overflow belongs to a clipped viewport, not the labels. */
	function scrollStrip(strip:RenderNode, context:BuildContext, state:TabsState, active:String,
			width:LayoutAxis):ViewRoot {
		var style = new LayoutStyle {width = width, height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight)};
		var scroll = new ScrollView("tab-viewport",
			new TabsStripView(strip),
			style,
			ScrollAxis.Horizontal,
			state.scroll,
			onScroll: event -> {
				if (event.deltaX == 0 && state.scroll.scrollBy(event.deltaY, 0)) {
					event.preventDefault();
					event.stopPropagation();
				}
			},
				showScrollbar: false);
		var viewport = scroll.build(context);
		for (index in 0...items.length) if (items[index].key == active) {
			var header = strip.children[index];
			// Layout keeps the active tab in view as it settles the strip's offset: when it becomes active, and whenever
			// the strip is resized.
			if (state.scrolledTo != active) {
				state.scrolledTo = active;
				state.scroll.keepInView(false, header.nodeId);
			}
		}
		return viewport;
	}

	function buildClosableHeader(context:BuildContext, item:TabItem, buttonNode:ViewRoot, target:TabCloseTarget,
			@:escaping latest:Void->Tabs):RenderNode {
		var tabKey = item.key;
		var rowStyle = new LayoutStyle {
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			background = buttonNode.background
		};
		var row = context.createNode(context.rootId("tab-actions:" + tabKey), LayoutVisualKind.Box, rowStyle);
		row.hitTestSelf = false;
		row.add(buttonNode);
		var slot = context.build(new TabCloseSlot("tab-close-slot:" + tabKey, tabKey, item.label, item.enabled, target,
			latest));
		row.onTargetBubble(UiEventKind.HoverEnter, event -> {
			if (event.target.equals(row.id)) target.hovered = true;
		});
		row.onTargetBubble(UiEventKind.HoverLeave, event -> {
			if (event.target.equals(row.id)) target.hovered = false;
		});
		row.add(slot);
		return row;
	}

	internal static function closeTabFromSlot(tabs:Tabs, tabKey:String):Void
		closeTab(tabs, tabKey);

	internal static function trackFocus(modifier:RootModifier, target:TabCloseTarget):Void {
		modifier.on(UiEventKind.Focus, _ -> target.focused = true, UiEventPhase.Capture);
		modifier.on(UiEventKind.Blur, _ -> target.focused = false, UiEventPhase.Capture);
	}

	/** Calls the close action of the tab `tabKey` in the latest description, if it still has one. */
	static function closeTab(tabs:Tabs, tabKey:String):Void {
		for (item in tabs.items) if (item.key == tabKey) {
			var close = item.onClose;
			if (close != null) close();
			return;
		}
	}

	function dragged():Bool {
		return onTabDragStart != null || onTabDragMove != null || onTabDragEnd != null || onTabDragCancel != null;
	}

	function isEnabled(key:String):Bool {
		for (item in items) if (item.enabled && item.key == key) return true;
		return false;
	}

	function firstEnabled():String {
		for (item in items) if (item.enabled) return item.key;
		return "";
	}

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 0.0
		};
		return result;
	}

	/** The drag is the strip's own bookkeeping, read only by these handlers, so changing it reruns nothing. */
	static function installTabDragHandlers(modifier:RootModifier, tabKey:String, drag:TabDragState,
			@:escaping latest:Void->Tabs):Void {
		modifier.on(UiEventKind.PointerDown, event -> {
			if (event.button != 0) return;
			drag.active = true;
			drag.dragging = false;
			drag.pointerId = event.pointerId;
			drag.tabKey = tabKey;
			drag.startX = event.x;
			drag.startY = event.y;
			// Dock targets stay inside the workspace. Logical capture keeps the
			// drag routed to this tab without grabbing the native window pointer.
			event.capturePointer(false);
		});
		modifier.on(UiEventKind.PointerMove, event -> {
			if (!drag.active || drag.pointerId != event.pointerId || drag.tabKey != tabKey) return;
			var tabs = latest();
			var dx = event.x - drag.startX;
			var dy = event.y - drag.startY;
			if (!drag.dragging && dx * dx + dy * dy >= 36.0) {
				drag.dragging = true;
				var start = tabs.onTabDragStart;
				if (start != null) start(tabKey, event);
			}
			if (drag.dragging) {
				var move = tabs.onTabDragMove;
				if (move != null) move(tabKey, event);
				event.preventDefault();
			}
		});
		modifier.on(UiEventKind.PointerUp, event -> {
			if (!drag.active || drag.pointerId != event.pointerId || drag.tabKey != tabKey) return;
			var tabs = latest();
			var end = tabs.onTabDragEnd;
			if (drag.dragging) {
				if (end != null) end(tabKey, event);
				event.preventDefault();
			}
			drag.clear();
			event.releasePointer();
		});
		modifier.on(UiEventKind.PointerCancel, event -> {
			if (!drag.active || drag.pointerId != event.pointerId || drag.tabKey != tabKey) return;
			var tabs = latest();
			var cancel = tabs.onTabDragCancel;
			if (drag.dragging && cancel != null) cancel(tabKey, event);
			drag.clear();
			event.releasePointer();
		});
		modifier.on(UiEventKind.KeyDown, event -> {
			if (event.key != UiKey.Escape || !drag.active) return;
			event.cancelPointerCapture();
			event.preventDefault();
		});
	}
}

private class TabDragState {
	public var active:Bool = false;
	public var dragging:Bool = false;
	public var pointerId:Int = -1;
	public var tabKey:String = "";
	public var startX:Float = 0.0;
	public var startY:Float = 0.0;

	public function new() {}

	public function clear():Void {
		active = false;
		dragging = false;
		pointerId = -1;
		tabKey = "";
		startX = 0.0;
		startY = 0.0;
	}
}

/** The strip the tabs built, as the scroll view's content. */
private class TabsStripView implements View {
	final strip:RenderNode;
	public function new(strip:RenderNode) this.strip = strip;
	public function build(context:BuildContext):ViewRoot return strip;
}

/** The state of one mounted `Tabs` (ADR 0044): a local strip's selection, its scroll and tab drag. */
class TabsState implements Observable {
	/** A local strip's selected tab; a controlled strip shows its caller's. */
	internal var selected:String;

	@:unobservable internal final scroll:ScrollController = new ScrollController();
	/** The tab the strip last scrolled into view. */
	@:unobservable internal var scrolledTo:String = "";
	@:unobservable internal final drag:TabDragState = new TabDragState();

	/** The close targets of the closable tabs the strip last showed, by tab key. */
	@:unobservable internal var closeTargets:Map<String, TabCloseTarget> = new Map();

	internal function new(selected:String)
		this.selected = selected;
}

/** Whether a closable tab shows its close target: while the pointer is over its header or focus is in it. */
internal class TabCloseTarget implements Observable {
	public var hovered = false;
	public var focused = false;

	public function new() {}
}

/** A tab's page, a component in its panel's scope so the strip can keep it alive while another tab is selected. */
private class TabPage implements Component {
	public static inline var ScopeKey = "page";

	final item:TabItem;

	public function new(item:TabItem)
		this.item = item;

	public function scopeKey():String
		return ScopeKey;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is TabPage)) return false;
		var other:TabPage = cast previous;
		return item.label == other.item.label && item.content == other.item.content;
	}

	public function body(context:BuildContext):ViewRoot {
		var panelStyle = new LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom
		};
		var node = context.createNode(context.rootId("tab-panel"), LayoutVisualKind.Box, panelStyle);
		node.semantics = new Semantics(AccessibilityRole.TabPanel, item.label);
		var contentModifier = new RootModifier();
		contentModifier.width = LayoutAxis.stretch();
		var content = context.withScope(new Key("content"), () -> context.build(item.content, contentModifier));
		// A quiet content boundary is independent of the active-tab accent.
		var dividerStyle = new LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.fixed(1.0),
			background = context.theme.tokens.border
		};
		var divider = context.createNode(context.rootId("tab-content-divider"), LayoutVisualKind.Box, dividerStyle);
		divider.hitTestSelf = false;
		node.add(divider);
		node.add(content);
		return node;
	}
}

/** One stable tab key, accessible label, and lazily built page. */
class TabItem {
	/** Identifies the tab, as `Tabs.selectedKey` names it: required, and never empty. */
	public final key:String;

	/** The tab's name, which assistive technology announces, and its header text unless `displayLabel` is given. */
	public final label:String;

	/** Shorter header text, when the full `label` does not fit. */
	public final displayLabel:Null<String>;

	/** What the tab shows while selected. */
	public final content:View;

	/** Whether the tab can be selected. */
	public final enabled:Bool;

	/** An icon before the header text. */
	public final icon:Null<IconName>;

	/** A count shown in a badge on the header, such as unread items, when positive; it is announced with the name. */
	public final badgeCount:Int;

	/** Optional decorative view used in place of the standard icon. */
	public final iconView:Null<View>;
	/** Optional close action; the header reserves a hover-revealed close target. */
	public final onClose:Null<Void->Void>;

	/** Whether `other` describes this tab with the same inputs: the same views, and a close action or none like this one. */
	public function sameAs(other:TabItem):Bool {
		return key == other.key && label == other.label && displayLabel == other.displayLabel
			&& content == other.content
			&& enabled == other.enabled && icon == other.icon && badgeCount == other.badgeCount
			&& iconView == other.iconView && (onClose == null) == (other.onClose == null);
	}

	/** A tab named `label` showing `content`. Throws when `key` is empty or there is no content. */
	public function new(key:String, label:String, content:View, enabled:Bool = true,
			?icon:IconName, ?displayLabel:String, badgeCount:Int = 0, ?iconView:View, ?onClose:Void->Void) {
		if (key == null || key.isEmpty() || content == null)
			throw new Exception("Tabs require stable keys and content views");
		this.key = key;
		this.label = label == null ? "" : label;
		this.displayLabel = displayLabel;
		this.content = content;
		this.enabled = enabled;
		this.icon = icon;
		this.badgeCount = badgeCount;
		this.iconView = iconView;
		this.onClose = onClose;
	}
}

/** Ownership of the active tab selection. */
enum TabsSelectionMode {
	/** The strip keeps the user's selection across its parent's builds. */
	Local;
	/** The caller's selectedKey is authoritative on every build. */
	Controlled;
}

private class TabCloseSlot implements Component {
	final key:String;
	final tabKey:String;
	final label:String;
	final enabled:Bool;
	final target:TabCloseTarget;
	final latest:Void->Tabs;

	public function new(key:String, tabKey:String, label:String, enabled:Bool, target:TabCloseTarget,
			@:escaping latest:Void->Tabs) {
		this.key = key;
		this.tabKey = tabKey;
		this.label = label;
		this.enabled = enabled;
		this.target = target;
		this.latest = latest;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is TabCloseSlot)) return false;
		var other:TabCloseSlot = cast previous;
		return key == other.key && tabKey == other.tabKey && label == other.label && enabled == other.enabled
			&& target == other.target;
	}

	public function body(context:BuildContext):ViewRoot {
		var slotStyle = new LayoutStyle {width = LayoutAxis.fixed(28), height = LayoutAxis.fixed(24)};
		var slot = context.createNode(context.rootId("tab-close-slot"), LayoutVisualKind.Box, slotStyle);
		slot.hitTestSelf = true;
		var closeStyle = new LayoutStyle {
			width = LayoutAxis.fixed(24),
			height = LayoutAxis.fixed(24),
			padding = new Insets(4, 4, 4, 4)
		};
		var latestSlot = context.latestOf(this);
		var close = new Button("",
			closeStyle,
			key: "tab-close:" + tabKey,
			enabled:,
			variant: ButtonVariant.Navigation,
			classes: [Tabs.CloseClass],
			leadingIcon: haxeon.ui.icons.IconName.Close,
			iconSize: 14,
			accessibilityLabel: "Close " + label,
			onClickEvent: event -> {
				event.stopPropagation();
				if (event.kind == UiEventKind.Activate || event.button == 0) {
					var current = latestSlot();
					Tabs.closeTabFromSlot(current.latest(), current.tabKey);
				}
			});
		var closeModifier = new RootModifier();
		closeModifier.on(UiEventKind.PointerDown, event -> event.stopPropagation());
		closeModifier.on(UiEventKind.PointerUp, event -> event.stopPropagation());
		closeModifier.visible = target.hovered || target.focused;
		Tabs.trackFocus(closeModifier, target);
		slot.add(context.build(close, closeModifier));
		return slot;
	}
}
