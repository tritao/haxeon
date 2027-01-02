package haxeon.ui.widgets.controls;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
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
import haxeon.ui.core.Shared;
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
struct Tabs implements Stateful<TabsState> implements Equatable {
	/** The style type of Tabs's nodes, "tabs". */
	public static final Kind = StyleType("tabs");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The class of each tab's button. */
	public static final HeaderClass = StyleClass("tab-header");

	/** The class of a tab's close button. */
	public static final CloseClass = StyleClass("tab-close");

	/** The theme's rules for tab headers and close buttons, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, HeaderClass), [
			StyleValue.lengthToken(StyleProperty.FontSize, \ThemeTokens.tabHeaderFontSize),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textSecondary),
			StyleValue.background(ThemeRules.Clear),
			StyleValue.padding(Insets(0.75, 0.375, 0.75, 0.375), Rem),
			StyleValue.radius(CornerRadii(4.0, 4.0, 0.0, 0.0))
		]),
		ThemeRules.rule(ThemeRules.select(Button.Kind, HeaderClass, StyleState.Hovered), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceHover),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary)
		]),
		ThemeRules.rule(ThemeRules.select(Button.Kind, HeaderClass, StyleState.FocusVisible), [
			StyleValue.borderWidth(0.0),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceHover)
		]),
		ThemeRules.rule(ThemeRules.select(Button.Kind, HeaderClass, StyleState.Selected), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary)
		]),
		ThemeRules.clearBackground(Button.Kind, HeaderClass, StyleState.Disabled),
		ThemeRules.clearBackground(Button.Kind, CloseClass),
		ThemeRules.clearBackground(Button.Kind, CloseClass, StyleState.FocusVisible),
		ThemeRules.clearBackground(Button.Kind, CloseClass, StyleState.Pressed),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, CloseClass, StyleState.Hovered),
		ThemeRules.clearBackground(Button.Kind, CloseClass, StyleState.Disabled)
	];

	/** The tabs, in header order. */
	public final items:Array<TabItem>;

	/**
	 * The key of the selected tab; an empty or unknown key selects the first enabled tab. A local strip starts from it
	 * and then shows the user's choice here.
	 */
	public final selectedKey:String;
	/** Whether selection is kept by the strip or supplied by the caller. */
	public final selectionMode:TabsSelectionMode;
	/** The box holding the header strip and the selected page. */
	public final style:LayoutStyle;

	/** Called with the key of the tab the user selects. */
	public final onChange:Null<Handler<(String) -> Void>>;
	/** Called with a tab's key when the user starts dragging it, for dock hosts. */
	public final onTabDragStart:Null<Handler<(String, UiEvent) -> Void>>;
	/** Called with the dragged tab's key as the pointer moves during a tab drag. */
	public final onTabDragMove:Null<Handler<(String, UiEvent) -> Void>>;
	/** Called with the dragged tab's key when the pointer is released. */
	public final onTabDragEnd:Null<Handler<(String, UiEvent) -> Void>>;
	/** Called with the dragged tab's key when a tab drag is abandoned, as by Escape or a lost pointer capture. */
	public final onTabDragCancel:Null<Handler<(String, UiEvent) -> Void>>;
	/** Requests a menu for an enabled tab without changing the selected page. */
	public final onTabContextMenu:Null<Handler<(String, UiEvent) -> Void>>;
	/**
	 * Called while the strip builds with each tab's header, the strip's own node around its button, so dock hosts can
	 * register geometry or add to it. It shapes what the strip builds, so a new function always builds the strip again.
	 */
	public final onTabHeaderBuilt:Null<Builder<(String, RenderNode) -> Void>>;
	/** Fixed actions beside the scrolling tab strip. */
	public final headerTrailing:Null<View>;

	/**
	 * Whether a page stays mounted once shown, so it keeps its state while another tab is selected, until its tab goes
	 * or the strip unmounts. Otherwise only the selected page is mounted, and a page selected again starts afresh.
	 */
	public final keepPages:Bool;

	/**
	 * A tab strip over `items` with `selectedKey` selected. The drag callbacks and `selectionMode` are for dock hosts;
	 * callers give these and the later inputs by name (`new Tabs(items, tab, select, selectionMode: Controlled)`).
	 * Throws when two tabs share a key.
	 */
	public function new(items:Array<TabItem>,
			selectedKey:String = "",
			?onChange:(String) -> Void,
			?style:LayoutStyle,
			?onTabDragStart:(String, UiEvent) -> Void,
			?onTabDragMove:(String, UiEvent) -> Void,
			?onTabDragEnd:(String, UiEvent) -> Void,
			?onTabDragCancel:(String, UiEvent) -> Void,
			?selectionMode:TabsSelectionMode,
			?onTabHeaderBuilt:(String, RenderNode) -> Void,
			?onTabContextMenu:(String, UiEvent) -> Void,
			?headerTrailing:View,
			keepPages:Bool = false, ?styleId:String) {
		this.styleId = styleId;
		this.items = items == null ? [] : items.copy();
		this.selectedKey = selectedKey ?? "";
		this.selectionMode = selectionMode ?? TabsSelectionMode.Local;
		var merged = defaultStyle();
		merged.assignFrom(style);
		this.style = merged;
		this.onChange = onChange == null ? null : Handler(onChange);
		this.onTabDragStart = onTabDragStart == null ? null : Handler(onTabDragStart);
		this.onTabDragMove = onTabDragMove == null ? null : Handler(onTabDragMove);
		this.onTabDragEnd = onTabDragEnd == null ? null : Handler(onTabDragEnd);
		this.onTabDragCancel = onTabDragCancel == null ? null : Handler(onTabDragCancel);
		this.onTabHeaderBuilt = onTabHeaderBuilt == null ? null : Builder(onTabHeaderBuilt);
		this.onTabContextMenu = onTabContextMenu == null ? null : Handler(onTabContextMenu);
		this.headerTrailing = headerTrailing;
		this.keepPages = keepPages;
		var keys:Map<String, Bool> = Map();
		for (item in this.items) {
			if (item == null || keys.exists(item.key)) throw Exception("Tab keys must be unique");
			keys.set(item.key, true);
		}
	}

	public function kind():StyleType
		return Kind;

	/**
	 * Whether `other` describes the same Tabs. Hand-written: a local strip keeps the user's selection, so the key it
	 * was given only seeds it and is compared only when the caller controls the selection.
	 */
	public function equals(other:Tabs):Bool {
		if (styleId != other.styleId || selectionMode != other.selectionMode || items.length != other.items.length
			|| std.Diff.mask(style, other.style) != 0 || !Child.same(headerTrailing, other.headerTrailing)
			|| onTabHeaderBuilt != other.onTabHeaderBuilt || onChange != other.onChange
			|| onTabContextMenu != other.onTabContextMenu || onTabDragStart != other.onTabDragStart
			|| onTabDragMove != other.onTabDragMove || onTabDragEnd != other.onTabDragEnd
			|| onTabDragCancel != other.onTabDragCancel || keepPages != other.keepPages) {
			return false;
		}
		// A local strip's own selection outlives the key it started from.
		if (selectionMode == TabsSelectionMode.Controlled && selectedKey != other.selectedKey) return false;
		for (index in 0...items.length) {
			if (items[index] != other.items[index]) return false;
		}
		return true;
	}

	public function createState(context:BuildContext):TabsState
		return TabsState(selectedKey);

	public function body(context:BuildContext, state:TabsState):ViewRoot {
		var rootId = context.rootId("tabs");
		var active = selectionMode == TabsSelectionMode.Controlled ? selectedKey : state.selected;
		if (!isEnabled(active)) active = firstEnabled();
		var select = (next:String) -> {
			var local = selectionMode == TabsSelectionMode.Local;
			if (next == (local ? state.selected : selectedKey)) return;
			if (local) state.selected = next;
			onChange?.call(next);
		};

		var rootIdentity = StyleIdentity(Kind, styleId);
		var rootComputed = context.resolveStyledLocal(rootId, rootIdentity, style);
		var root = context.createResolvedNodeFromBox(rootId, LayoutVisualKind.Box, rootComputed.toNodeStyleBox());
		context.applyStyled(root, rootIdentity, rootComputed);
		root.semantics = Semantics(AccessibilityRole.TabList, "Tabs",
			orientation: AccessibilityOrientation.Horizontal);
		var trailing = headerTrailing;
		var strip = scrollStrip(buildStrip(context, state, rootComputed, active, select), context, state,
			active,
			trailing == null ? LayoutAxis.stretch() : LayoutAxis.grow());
		if (trailing != null) {
			var headerStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight)),
				direction = LayoutDirection.LeftToRight,
				childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center
			};
			var header = context.createNode(context.rootId("header-with-actions"), LayoutVisualKind.Box, headerStyle);
			header.hitTestSelf = false;
			header.add(strip);
			header.add(context.withSlot(Key("header-actions"), () -> context.build(trailing)));
			root.add(header);
		} else {
			root.add(strip);
		}

		var selectedItem:Null<TabItem> = null;
		for (item in items) {
			if (item.key == active) {
				selectedItem = item;
				break;
			}
		}
		if (selectedItem != null) {
			var item:TabItem = cast selectedItem;
			var page:View = TabPage(item);
			root.add(context.withSlot(Key("panel:" + item.key),
				() -> context.withStyleParent(rootComputed, () -> page.build(context))));
		}
		// Kept pages stay mounted while their tab is in the strip: one selected again has its state.
		if (keepPages) {
			for (item in items) {
				if (item.key != active)
					context.withSlot(Key("panel:" + item.key), () -> context.keepAlive(TabPage.Kind));
			}
		}
		return root;
	}

	function buildStrip(context:BuildContext,
			state:TabsState,
			rootComputed:ComputedStyle,
			active:String,
			escaping select:(String) -> Void):RenderNode {
		var stripStyle = LayoutStyle {
			width = LayoutAxis.fit(),
			height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight)),
			direction = LayoutDirection.LeftToRight,
			childGap = 0.0
		};
		var strip = context.createNode(context.rootId("tab-strip"), LayoutVisualKind.Box, stripStyle);
		var buttonNodes:Array<ViewRoot> = [];
		// The close targets of the tabs shown now: a closed tab's goes with it.
		var closeTargets:Map<String, TabCloseTarget> = Map();
		var drag = dragged() ? state.drag : null;
		for (item in items) {
			var tabKey = item.key;
			var buttonStyle = LayoutStyle();
			buttonStyle.height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight));
			var tabName = item.label + (item.badgeCount > 0 ? ", " + item.badgeCount : "");
			var tabSemantics = Semantics(AccessibilityRole.Tab, tabName, actions: AccessibilityAction.Select);
			var button = Button(item.displayLabel ?? item.label, buttonStyle,
				enabled: item.enabled, variant: ButtonVariant.Navigation, selected: tabKey == active,
				classes: [Tabs.HeaderClass], leadingIcon: item.icon, leadingView: item.iconView?.view,
				trailingView: item.badgeCount > 0 ? CountBadge(item.badgeCount) : null, iconSize: Length.rem(0.875),
				accessibilityLabel: tabName, onClickEvent: event -> {
					if (event.kind == UiEventKind.Activate || event.button == 0) select(tabKey);
				}, semantics: tabSemantics);
			// What the strip adds to each tab button goes through its modifier: the button owns its root.
			var tabIndex = buttonNodes.length;
			var buttonModifier = RootModifier();
			var closeTarget:Null<TabCloseTarget> = null;
			if (item.onClose != null) {
				var target = state.closeTargets.get(tabKey) ?? TabCloseTarget();
				closeTargets.set(tabKey, target);
				trackFocus(buttonModifier, target);
				closeTarget = target;
			}
			if (drag != null) installTabDragHandlers(buttonModifier, tabKey, drag);
			if (item.enabled && onTabContextMenu != null) {
				var requestMenu = (event:UiEvent) -> {
					var handler = onTabContextMenu;
					if (handler == null) return;
					handler.call(tabKey, event);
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
				var direction = (event.key == UiKey.Right
					|| event.key == UiKey.Down) ? 1 : event.key == UiKey.Left || event.key == UiKey.Up ? -1 : 0;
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
				return context.withSlot(Key(tabKey), () -> context.build(button, buttonModifier));
			});
			var headerStyle = LayoutStyle {
				direction = LayoutDirection.LeftToRight,
				height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight))
			};
			var header = context.createNode(context.rootId("tab-header:" + tabKey), LayoutVisualKind.Box, headerStyle);
			header.hitTestSelf = false;
			var headerContent:ViewRoot = buttonNode;
			var close = item.onClose;
			if (close != null) {
				final onClose:Handler<() -> Void> = close;
				if (item.enabled) {
					header.on(UiEventKind.Click, event -> {
						if (event.button != 2) return;
						event.preventDefault();
						event.stopPropagation();
						onClose.call();
					}, UiEventPhase.Capture);
				}
				if (closeTarget != null) {
					headerContent = buildClosableHeader(context, item, buttonNode, closeTarget,
						onClose);
				}
			}
			header.add(headerContent);
			// Inactive accents are fully transparent and have no layout or hit-test effect.
			if (tabKey == active) {
				var indicatorHeight = 2.0;
				var indicatorStyle = LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.fixed(indicatorHeight),
					positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute,
					positionY = (context.pixels(context.theme.tokens.tabHeaderHeight) - indicatorHeight).max(0.0),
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
			var sepStyle = LayoutStyle {
				width = LayoutAxis.fixed(1.0),
				height = LayoutAxis.grow(),
				background = context.theme.tokens.border
			};
			var sep = context.createNode(context.rootId("tab-sep:" + tabKey), LayoutVisualKind.Box, sepStyle);
			sep.hitTestSelf = false;
			header.add(sep);
			strip.add(header);
			buttonNodes.push(buttonNode);
			// The header is the strip's own node around the button: hosts may add to it.
			onTabHeaderBuilt?.call(tabKey, header);
		}
		state.closeTargets = closeTargets;
		return strip;
	}

	/** Keep intrinsic header widths; overflow belongs to a clipped viewport, not the labels. */
	function scrollStrip(strip:RenderNode, context:BuildContext, state:TabsState, active:String,
			width:LayoutAxis):ViewRoot {
		var style = LayoutStyle {width,
			height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight))};
		var scroll = ScrollView(TabsStripView(strip),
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
		for (index in 0...items.length) {
			if (items[index].key == active) {
				var header = strip.children[index];
				// Layout keeps the active tab in view as it settles the strip's offset: when it becomes active, and whenever
				// the strip is resized.
				if (state.scrolledTo != active) {
					state.scrolledTo = active;
					state.scroll.keepInView(false, header.nodeId);
				}
			}
		}
		return viewport;
	}

	function buildClosableHeader(context:BuildContext, item:TabItem, buttonNode:ViewRoot, target:TabCloseTarget,
			close:Handler<() -> Void>):RenderNode {
		var tabKey = item.key;
		var rowStyle = LayoutStyle {
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			background = buttonNode.background
		};
		var row = context.createNode(context.rootId("tab-actions:" + tabKey), LayoutVisualKind.Box, rowStyle);
		row.hitTestSelf = false;
		row.add(buttonNode);
		var slot = context.buildKeyed(Key("tab-close-slot:" + tabKey),
			TabCloseSlot(tabKey, item.label, item.enabled, target, close));
		row.onTargetBubble(UiEventKind.HoverEnter, event -> {
			if (event.target.equals(row.id)) target.hovered = true;
		});
		row.onTargetBubble(UiEventKind.HoverLeave, event -> {
			if (event.target.equals(row.id)) target.hovered = false;
		});
		row.add(slot);
		return row;
	}

	internal static function trackFocus(modifier:RootModifier, target:TabCloseTarget):Void {
		modifier.on(UiEventKind.Focus, _ -> target.focused = true, UiEventPhase.Capture);
		modifier.on(UiEventKind.Blur, _ -> target.focused = false, UiEventPhase.Capture);
	}

	function dragged():Bool {
		return onTabDragStart != null || onTabDragMove != null || onTabDragEnd != null || onTabDragCancel != null;
	}

	function isEnabled(key:String):Bool {
		for (item in items) {
			if (item.enabled && item.key == key) return true;
		}
		return false;
	}

	function firstEnabled():String {
		for (item in items) {
			if (item.enabled) return item.key;
		}
		return "";
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 0.0
		};
		return result;
	}

	/** The drag is the strip's own bookkeeping, read only by these handlers, so changing it reruns nothing. */
	function installTabDragHandlers(modifier:RootModifier, tabKey:String, drag:TabDragState):Void {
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
			var dx = event.x - drag.startX;
			var dy = event.y - drag.startY;
			if (!drag.dragging && dx * dx + dy * dy >= 36.0) {
				drag.dragging = true;
				onTabDragStart?.call(tabKey, event);
			}
			if (drag.dragging) {
				onTabDragMove?.call(tabKey, event);
				event.preventDefault();
			}
		});
		modifier.on(UiEventKind.PointerUp, event -> {
			if (!drag.active || drag.pointerId != event.pointerId || drag.tabKey != tabKey) return;
			if (drag.dragging) {
				onTabDragEnd?.call(tabKey, event);
				event.preventDefault();
			}
			drag.clear();
			event.releasePointer();
		});
		modifier.on(UiEventKind.PointerCancel, event -> {
			if (!drag.active || drag.pointerId != event.pointerId || drag.tabKey != tabKey) return;
			if (drag.dragging) onTabDragCancel?.call(tabKey, event);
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
private struct TabsStripView implements View implements Equatable {
	final strip:Shared<RenderNode>;
	public function new(strip:RenderNode) this.strip = Shared(strip);
	public function build(context:BuildContext):ViewRoot return strip.value;
}

/** The state of one mounted `Tabs` (ADR 0044): a local strip's selection, its scroll and tab drag. */
class TabsState implements Observable {
	/** A local strip's selected tab; a controlled strip shows its caller's. */
	internal var selected:String;

	@:unobservable internal final scroll:ScrollController = ScrollController();
	/** The tab the strip last scrolled into view. */
	@:unobservable internal var scrolledTo:String = "";
	@:unobservable internal final drag:TabDragState = TabDragState();

	/** The close targets of the closable tabs the strip last showed, by tab key. */
	@:unobservable internal var closeTargets:Map<String, TabCloseTarget> = Map();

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
private struct TabPage implements Component implements Equatable {
	/** The kind of component it is, "tab-page". */
	public static final Kind = StyleType("tab-page");

	final item:TabItem;

	public function new(item:TabItem)
		this.item = item;

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		var panelStyle = LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom
		};
		var node = context.createNode(context.rootId("tab-panel"), LayoutVisualKind.Box, panelStyle);
		node.semantics = Semantics(AccessibilityRole.TabPanel, item.label);
		var contentModifier = RootModifier();
		contentModifier.width = LayoutAxis.stretch();
		var content = context.withSlot(Key("content"), () -> context.build(item.content.view, contentModifier));
		// A quiet content boundary is independent of the active-tab accent.
		var dividerStyle = LayoutStyle {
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
struct TabItem implements Equatable {
	/** Identifies the tab, as `Tabs.selectedKey` names it: required, and never empty. */
	public final key:String;

	/** The tab's name, which assistive technology announces, and its header text unless `displayLabel` is given. */
	public final label:String;

	/** Shorter header text, when the full `label` does not fit. */
	public final displayLabel:Null<String>;

	/** What the tab shows while selected. */
	public final content:Child;

	/** Whether the tab can be selected. */
	public final enabled:Bool;

	/** An icon before the header text. */
	public final icon:Null<IconName>;

	/** A count shown in a badge on the header, such as unread items, when positive; it is announced with the name. */
	public final badgeCount:Int;

	/** Optional decorative view used in place of the standard icon. */
	public final iconView:Null<Child>;
	/** Optional close action; the header reserves a hover-revealed close target. */
	public final onClose:Null<Handler<() -> Void>>;

	/** A tab named `label` showing `content`. Throws when there is no content. */
	public function new(key:String, label:String, content:View, enabled:Bool = true,
			?icon:IconName, ?displayLabel:String, badgeCount:Int = 0, ?iconView:View, ?onClose:() -> Void) {
		if (content == null)
			throw Exception("Tabs require stable keys and content views");
		this.key = key;
		this.label = label ?? "";
		this.displayLabel = displayLabel;
		this.content = Child(content);
		this.enabled = enabled;
		this.icon = icon;
		this.badgeCount = badgeCount;
		this.iconView = iconView == null ? null : Child(iconView);
		this.onClose = onClose == null ? null : Handler(onClose);
	}
}

/** Ownership of the active tab selection. */
enum TabsSelectionMode {
	/** The strip keeps the user's selection across its parent's builds. */
	Local;
	/** The caller's selectedKey is authoritative on every build. */
	Controlled;
}

private struct TabCloseSlot implements Component implements Equatable {
	/** The kind of component it is, "tab-close-slot". */
	public static final Kind = StyleType("tab-close-slot");

	final target:Shared<TabCloseTarget>;

	public function new(final tabKey:String, final label:String, final enabled:Bool, target:TabCloseTarget,
			final onClose:Handler<() -> Void>)
		this.target = Shared(target);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		var slotStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(1.75)),
			height = LayoutAxis.fixed(context.rem(1.5))
		};
		var slot = context.createNode(context.rootId("tab-close-slot"), LayoutVisualKind.Box, slotStyle);
		slot.hitTestSelf = true;
		var closeStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(1.5)),
			height = LayoutAxis.fixed(context.rem(1.5)),
			padding = Insets(4, 4, 4, 4)
		};
		var close = Button("",
			closeStyle,
			enabled:,
			variant: ButtonVariant.Navigation,
			classes: [Tabs.CloseClass],
			leadingIcon: haxeon.ui.icons.IconName.Close,
			iconSize: Length.rem(0.875),
			accessibilityLabel: "Close " + label,
			onClickEvent: event -> {
				event.stopPropagation();
				if (event.kind == UiEventKind.Activate || event.button == 0) onClose.call();
			});
		var closeModifier = RootModifier();
		closeModifier.on(UiEventKind.PointerDown, event -> event.stopPropagation());
		closeModifier.on(UiEventKind.PointerUp, event -> event.stopPropagation());
		closeModifier.visible = target.value.hovered || target.value.focused;
		Tabs.trackFocus(closeModifier, target.value);
		slot.add(context.build(close, closeModifier));
		return slot;
	}
}
