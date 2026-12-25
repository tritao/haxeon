package haxeon.ui.widgets.overlays;

import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.style.StyleType;

import haxeon.ui.core.Handler;
import haxeon.ui.core.Stateful;
import haxeon.ui.style.StyleClass;
import haxeon.ui.core.UiEvent;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.theme.TextRole;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.NodeId;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeTokens;

/** Keyboard-focusable popup menu composed from ordinary Haxe buttons. */
struct Menu implements Stateful<MenuState> implements Equatable {
	/** The kind of component it is, "menu". */
	public static final Kind = StyleType("menu");

	/** The class of each item's button. */
	public static final ItemClass = StyleClass("menu-item");

	/** The theme's rules for menu items, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, ItemClass), [
			StyleValue.width(LayoutAxis.grow()),
			StyleValue.height(LayoutAxis.fit(1.875), Rem),
			StyleValue.padding(Insets(0.75, 0.3125, 0.75, 0.3125), Rem),
			StyleValue.background(ThemeRules.Clear),
			StyleValue.radius(CornerRadii.all(4.0))
		]),
		ThemeRules.clearBackground(Button.Kind, ItemClass, StyleState.Disabled),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, ItemClass, StyleState.Hovered),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, ItemClass, StyleState.Focused),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceRaised, ItemClass, StyleState.Pressed)
	];

	static final ItemClasses = [ItemClass, Button.NavigationClass];

	final items:Array<MenuItem>;

	/** Its left edge, in its parent's coordinates. */
	public final x:Float;

	/** Its top edge, in its parent's coordinates. */
	public final y:Float;
	/** Optional outside-click routing for associated menu triggers. */
	public final onOutsideClick:Null<Handler<haxeon.ui.core.UiEvent->Bool>>;

	/** Called when the menu closes without a choice, by Escape or a click outside. */
	public final onDismiss:Null<Handler<Void->Void>>;
	/** Keyboard invocation selects an item; pointer invocation focuses only the menu. */
	public final selectFirstOnOpen:Bool;

	/** A menu of `items` at (`x`, `y`). */
	public function new(items:Array<MenuItem>, x:Float = 0.0, y:Float = 0.0, ?onDismiss:Void->Void,
			?onOutsideClick:haxeon.ui.core.UiEvent->Bool, selectFirstOnOpen:Bool = false) {
		this.items = items == null ? [] : items.copy();
		this.x = x;
		this.y = y;
		this.onDismiss = onDismiss == null ? null : Handler(onDismiss);
		this.onOutsideClick = onOutsideClick == null ? null : Handler(onOutsideClick);
		this.selectFirstOnOpen = selectFirstOnOpen;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):MenuState
		return MenuState();

	public function body(context:BuildContext, state:MenuState):haxeon.ui.core.ViewRoot {
		var children:Array<Keyed> = [];
		var fonts = context.fonts;
		var widthCacheKey = haxeon.ui.core.Key.KeyHash();
		widthCacheKey.addInt(context.styleRevision);
		// Once an item is checked, every item leaves room for the mark, so their labels stay aligned.
		var hasChecked = items.any(item -> item.checked);
		widthCacheKey.addInt(hasChecked ? 1 : 0);
		var checkSize = Length.rem(0.875);
		// The mark and the item button's gap after it.
		var checkWidth = hasChecked ? context.pixels(checkSize) + context.rem(0.5) : 0.0;
		for (item in items) {
			if (item.isHeading) continue;
			widthCacheKey.addString(item.key);
			widthCacheKey.addString(item.label);
			if (item.shortcut != null) widthCacheKey.addString(item.shortcut);
		}
		var measureWidths = fonts != null
			&& (state.cachedFonts != fonts || state.cachedWidthKeyA != widthCacheKey.a
			|| state.cachedWidthKeyB != widthCacheKey.b);
		var widestItem = measureWidths ? 160.0 : state.cachedWidestItem;
		// The enabled items, in order, as their modifiers report them: the keyboard moves through these.
		var itemIds:Array<Null<NodeId>> = [];
		var itemGeometry:Array<Null<ResolvedLayoutItem>> = [];
		var rootId:Null<NodeId> = null;
		// The pointer move an item handled; the menu's own handler then leaves it alone.
		var itemMove:Null<haxeon.ui.core.UiEvent> = null;
		for (position in 0...items.length) {
			var item = items[position];
			if (item.separatorBefore && children.length > 0) {
				var separator = haxeon.ui.widgets.layout.Divider();
				var separatorContainer = LayoutStyle();
				separatorContainer.width = LayoutAxis.grow();
				children.push(Keyed(item.key + "-separator",
					haxeon.ui.widgets.layout.Padding(separator,
					Insets(8.0, 5.0, 8.0, 5.0),
					separatorContainer)));
			}
			if (item.isHeading) {
				var headingStyle = LayoutStyle {
					width = LayoutAxis.grow(),
					padding = Insets(12.0, 5.0, 12.0, 4.0)
				};
				children.push(Keyed(item.key,
					Text(item.label, headingStyle, context.theme.tokens.textSecondary,
					TextStyleOverride.text(Length.rem(0.6875)))));
				continue;
			}
			// Measurement consumes only padding and typography. Button row gap/direction/alignment do not
			// contribute here; the final Button supplies those defaults when its body is built.
			var computed = context.resolveStyle(StyleTarget(Button.Kind, item.key, ItemClasses),
				null);
			var itemStyle = computed.toNodeStyle();
			// The label inherits the item button's text style; measuring it takes the same style the label gets.
			var labelText = context.resolveStyle(Text.roleTarget(TextRole.Button), null, null, computed);
			var labelFont = labelText.textStyle(), labelParagraph = labelText.paragraphStyle();
			var labelStyle = TextStyleOverride.foreground(item.enabled
				? context.theme.tokens.textPrimary : context.theme.tokens.textDisabled);
			if (measureWidths && fonts != null) {
				var measurement = TextLayout.create(fonts,
					item.label,
					100000.0,
					labelFont,
					labelParagraph);
				var shortcutWidth = 0.0;
				if (item.shortcut != null && !item.shortcut.isEmpty()) {
					var shortcutLayout = TextLayout.create(fonts,
						item.shortcut,
						100000.0,
						labelFont,
						labelParagraph);
					shortcutWidth = shortcutLayout.measure().width + 32;
					shortcutLayout.dispose();
				}
				widestItem =
					widestItem.max((measurement.measure().width + shortcutWidth + checkWidth).ceil().toInt()
					+ itemStyle.padding.left
					+ itemStyle.padding.right);
				measurement.dispose();
			}
			var label = MiddleEllipsisText(item.label, false, labelStyle);
			var mark:Null<View> = null;
			if (item.checked) mark = Icon(IconName.Check, checkSize,
				item.enabled ? context.theme.tokens.textPrimary : context.theme.tokens.textDisabled);
			else if (hasChecked) mark = Spacer(LayoutAxis.fixed(context.pixels(checkSize)), LayoutAxis.fixed(0.0));
			var itemSemantics = Semantics(AccessibilityRole.MenuItem, item.label,
				states: item.checked ? AccessibilityState.Checked : AccessibilityState.empty(),
				actions: AccessibilityAction.Select);
			var button = Button(item.label, onClick: () -> {
				items[position].onSelect?.call();
				onDismiss?.call();
			}, enabled: item.enabled, variant: ButtonVariant.Navigation, classes: [ItemClass],
				leadingView: mark,
				trailingView: item.shortcut != null && !item.shortcut.isEmpty() ? Text(item.shortcut,
				null,
				context.theme.tokens.textSecondary) : null, labelView: label,
				semantics: itemSemantics);
			var anchor:View = button;
			if (item.enabled) {
				var index = itemIds.length;
				itemIds.push(null);
				itemGeometry.push(null);
				var itemModifier = RootModifier();
				itemModifier.onRoot(root -> itemIds[index] = root.id);
				itemModifier.onResolved(geometry -> itemGeometry[index] = geometry);
				itemModifier.on(UiEventKind.PointerMove, event -> {
					var id = itemIds[index];
					if (id == null) return;
					itemMove = event;
					state.pointerSelection = true;
					context.requestFocus(id);
				});
				anchor = itemModifier.modify(button);
			}
			var tooltip = Tooltip(anchor, Text(item.label), 0.0, 28.0, fillAnchor: true, onlyWhenTruncated: true);
			children.push(Keyed(item.key, tooltip));
		}
		if (measureWidths) {
			state.cachedFonts = fonts;
			state.cachedWidthKeyA = widthCacheKey.a;
			state.cachedWidthKeyB = widthCacheKey.b;
			state.cachedWidestItem = widestItem;
		}
		var menuStyle = LayoutStyle();
		// Include popup padding in the 360px cap and leave 8px at each window edge.
		var availableWidth = ((context.viewportWidth - 16.0).min(360.0) - 8.0).max(1.0);
		menuStyle.width = LayoutAxis.fixed(widestItem.min(availableWidth));
		menuStyle.childGap = 0.0;
		var content = Column(children, menuStyle);
		var popupStyle = LayoutStyle {
			background = Color.rgba(0.0, 0.0, 0.0, 0.0),
			padding = Insets(4.0, 4.0, 4.0, 4.0),
			clipToParent = false
		};
		var scrollStyle = LayoutStyle {
			width = menuStyle.width,
			height = LayoutAxis.fit(0.0, (context.viewportHeight - 24.0).max(1.0))
		};
		var scroll = ScrollView(content, scrollStyle, controller: state.scroll);
		// The menu is the keyboard owner, not its scroll area.
		var viewportGeometry:Null<ResolvedLayoutItem> = null;
		var scrollModifier = RootModifier();
		scrollModifier.focusable = false;
		scrollModifier.onResolved(geometry -> viewportGeometry = geometry);
		var popup = Popup(scrollModifier.modify(scroll), x, y, popupStyle,
			onDismiss == null ? null : () -> onDismiss?.call(), anchor: Rect(x, y, 0.0, 0.0),
			label: "Menu", modal: true, dimBackdrop: false, menuSurface: true, viewportMargin: 8.0,
			flipHorizontally: true, onOutsideClick: onOutsideClick == null ? null : event -> {
				var handler = onOutsideClick;
				return handler != null && handler.call(event);
			});
		var menu = RootModifier();
		menu.onRoot(root -> rootId = root.id);
		// Keep the modal keyboard owner independent of the highlighted action.
		menu.focusable = true;
		if (selectFirstOnOpen) menu.tabIndex = -1;
		menu.onResolved(_ -> {
			if (!state.initialFocusPending) return;
			state.initialFocusPending = false;
			var initial = selectFirstOnOpen && itemIds.length > 0 ? itemIds[0] : rootId;
			if (initial != null) context.requestFocusAfterLayout(initial);
		});
		// Blank space clears a pointer selection. Keyboard selection survives movement outside the items.
		menu.on(UiEventKind.PointerMove, event -> {
			var currentRootId = rootId;
			if (itemMove == event || !state.pointerSelection || currentRootId == null) return;
			state.pointerSelection = false;
			context.requestFocus(currentRootId);
		});
		var navigate = (event:haxeon.ui.core.UiEvent) -> {
			var currentRootId = rootId;
			if (currentRootId != null && event.target.equals(currentRootId)
				&& (event.key == UiKey.Enter || event.key == UiKey.Space)) {
				event.preventDefault();
				return;
			}
			if (event.defaultPrevented || (event.key != UiKey.Down && event.key != UiKey.Up)) return;
			if (itemIds.length > 0) {
				var current = -1;
				for (index in 0...itemIds.length) {
					var id = itemIds[index];
					if (id != null && id.equals(event.target)) {
						current = index;
						break;
					}
				}
				var next = event.key == UiKey.Down ? current + 1 : current - 1;
				if (next < 0) next = itemIds.length - 1;
				if (next >= itemIds.length) next = 0;
				state.pointerSelection = false;
				var target = itemIds[next];
				var targetGeometry = itemGeometry[next];
				var viewport = viewportGeometry;
				if (targetGeometry != null && viewport != null) {
					var bounds = targetGeometry.viewportBounds();
					var top = viewport.viewportToLocalY(bounds.x, bounds.y);
					var bottom = viewport.viewportToLocalY(bounds.x + bounds.width, bounds.y + bounds.height);
					var offset = state.scroll.offsetY;
					if (top < 0.0) offset += top;
					else if (bottom > state.scroll.viewportHeight) offset += bottom
						- state.scroll.viewportHeight;
					state.scroll.jumpTo(state.scroll.offsetX, offset.max(0.0));
				}
				if (target != null && !context.requestFocus(target)) context.requestFocusAfterLayout(target);
			}
			event.preventDefault();
		};
		menu.on(UiEventKind.KeyDown, navigate, UiEventPhase.Capture);
		menu.on(UiEventKind.KeyRepeat, navigate, UiEventPhase.Capture);
		// Capture visits ancestors only; the neutral menu can itself be the target.
		menu.on(UiEventKind.KeyDown, navigate);
		menu.on(UiEventKind.KeyRepeat, navigate);
		menu.semantics = Semantics(AccessibilityRole.Menu, "Menu", states: AccessibilityState.Modal,
			actions: onDismiss != null ? AccessibilityAction.Dismiss : AccessibilityAction.empty());
		if (onDismiss != null) menu.on(UiEventKind.Activate, event -> {
			var currentRootId = rootId;
			if (currentRootId != null && event.target.equals(currentRootId)) onDismiss?.call();
		});
		return context.build(popup, menu);
	}
}


/**
 * A menu's state while it is mounted: its scroll position, whether it still has to focus its first item, whether the
 * pointer selects, and the widest item it measured.
 */
class MenuState {
	internal final scroll = haxeon.ui.widgets.scroll.ScrollController();
	internal var initialFocusPending:Bool = true;
	internal var pointerSelection:Bool = false;
	internal var cachedFonts:Null<haxeon.ui.FontCollection> = null;
	internal var cachedWidthKeyA:Int = 0;
	internal var cachedWidthKeyB:Int = 0;
	internal var cachedWidestItem:Float = 160.0;

	internal function new() {}
}

/** Immutable menu command description. */
struct MenuItem implements Equatable {
	/** Identifies the item within its menu. */
	public final key:String;
	/** The text it shows. */
	public final label:String;
	/** Called when the user chooses it. */
	public final onSelect:Null<Handler<Void->Void>>;
	/** Whether it can be chosen. */
	public final enabled:Bool;
	/** The shortcut shown beside it, as text; it does not bind the keys. */
	public final shortcut:Null<String>;
	/** Whether a separator line comes before it. */
	public final separatorBefore:Bool;
	/** Whether it is a heading that labels the items after it rather than one to choose. */
	public final isHeading:Bool;
	/** Whether it shows a check mark, as a toggle that is on or the current choice does. */
	public final checked:Bool;

	/** A menu item labelled `label`. */
	public function new(key:String, label:String, ?onSelect:Void->Void, enabled:Bool = true,
			?shortcut:String, separatorBefore:Bool = false, isHeading:Bool = false,
			checked:Bool = false) {
		this.shortcut = shortcut;
		this.separatorBefore = separatorBefore;
		this.isHeading = isHeading;
		this.checked = checked;
		this.key = key;
		this.label = label == null ? "" : label;
		this.onSelect = onSelect == null ? null : Handler(onSelect);
		this.enabled = enabled;
	}
	/** A non-interactive section label, excluded from menu keyboard navigation. */
	public static function section(key:String, label:String, separatorBefore:Bool = false):MenuItem
		return MenuItem(key, label, null, false, null, separatorBefore, true);
}
