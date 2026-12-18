package haxeon.ui.widgets.overlays;

import haxeon.ui.core.Stateful;
import haxeon.ui.style.StyleClass;
import haxeon.ui.core.UiEvent;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.core.TextStyleOverride;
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
import haxeon.ui.core.WidgetId;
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
class Menu implements Stateful<MenuFocusState> {
	/** The class of each item's button. */
	public static final ItemClass = new StyleClass("menu-item");

	/** The theme's rules for menu items, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, ItemClass), [
			StyleValue.width(LayoutAxis.grow()),
			StyleValue.height(LayoutAxis.fit(30.0)),
			StyleValue.padding(new Insets(12.0, 5.0, 12.0, 5.0)),
			StyleValue.background(ThemeRules.Clear)
		].concat(StyleValue.radiusAll(4.0))),
		ThemeRules.clearBackground(Button.WidgetType, ItemClass, StyleState.Disabled),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, ItemClass, StyleState.Hovered),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, ItemClass, StyleState.Focused),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceRaised, ItemClass, StyleState.Pressed)
	];

	static final ItemClasses = [ItemClass, Button.NavigationClass];

	final key:String;
	final items:Array<MenuItem>;

	/** Its left edge, in its parent's coordinates. */
	public final x:Float;

	/** Its top edge, in its parent's coordinates. */
	public final y:Float;
	/** Optional outside-click routing for associated menu triggers. */
	public final onOutsideClick:Null<haxeon.ui.core.UiEvent->Bool>;

	/** Called when the menu closes without a choice, by Escape or a click outside. */
	public final onDismiss:Void->Void;
	internal var hasDismissHandler(default, null):Bool;
	/** Keyboard invocation selects an item; pointer invocation focuses only the menu. */
	public final selectFirstOnOpen:Bool;

	/** A menu of `items` at (`x`, `y`). */
	public function new(key:String, items:Array<MenuItem>, x:Float = 0.0, y:Float = 0.0, ?onDismiss:Void->Void,
			?onOutsideClick:haxeon.ui.core.UiEvent->Bool, selectFirstOnOpen:Bool = false) {
		this.key = key;
		this.items = items == null ? [] : items.copy();
		this.x = x;
		this.y = y;
		hasDismissHandler = onDismiss != null;
		this.onDismiss = onDismiss == null ? () -> {}
			: onDismiss;
		this.onOutsideClick = onOutsideClick;
		this.selectFirstOnOpen = selectFirstOnOpen;
	}

	public function scopeKey():String
		return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Menu)) return false;
		var other:Menu = cast previous;
		if (items.length != other.items.length) return false;
		for (index in 0...items.length) if (items[index] != other.items[index]) return false;
		return key == other.key && x == other.x && y == other.y && onDismiss == other.onDismiss
			&& onOutsideClick == other.onOutsideClick && selectFirstOnOpen == other.selectFirstOnOpen;
	}

	public function createState(context:BuildContext):MenuFocusState
		return new MenuFocusState();

	public function body(context:BuildContext, focusState:MenuFocusState):haxeon.ui.core.ViewRoot {
		var children:Array<KeyedView> = [];
		var fonts = context.fonts;
		var widthCacheKey = new haxeon.ui.core.Key.KeyHash();
		widthCacheKey.addInt(context.styleRevision);
		for (item in items) {
			if (item.isHeading) continue;
			widthCacheKey.addString(item.key);
			widthCacheKey.addString(item.label);
			if (item.shortcut != null) widthCacheKey.addString(item.shortcut);
		}
		var measureWidths = fonts != null
			&& (focusState.cachedFonts != fonts || focusState.cachedWidthKeyA != widthCacheKey.a
			|| focusState.cachedWidthKeyB != widthCacheKey.b);
		var widestItem = measureWidths ? 160.0 : focusState.cachedWidestItem;
		// The enabled items, in order, as their modifiers report them: the keyboard moves through these.
		var itemIds:Array<Null<WidgetId>> = [];
		var itemGeometry:Array<Null<ResolvedLayoutItem>> = [];
		var rootId:Null<WidgetId> = null;
		// The pointer move an item handled; the menu's own handler then leaves it alone.
		var itemMove:Null<haxeon.ui.core.UiEvent> = null;
		for (item in items) {
			if (item.separatorBefore && children.length > 0) {
				var separator = new haxeon.ui.widgets.layout.Divider(item.key + "-separator");
				var separatorContainer = new LayoutStyle();
				separatorContainer.width = LayoutAxis.grow();
				children.push(new KeyedView(item.key + "-separator",
					new haxeon.ui.widgets.layout.Padding(item.key + "-separator-spacing",
					separator,
					new Insets(8.0, 5.0, 8.0, 5.0),
					separatorContainer)));
			}
			if (item.isHeading) {
				var headingStyle = new LayoutStyle {
					width = LayoutAxis.grow(),
					padding = new Insets(12.0, 5.0, 12.0, 4.0)
				};
				children.push(new KeyedView(item.key,
					new Text(item.label, headingStyle, context.theme.tokens.textSecondary,
					TextStyleOverride.text(11.0))));
				continue;
			}
			// Measurement consumes only padding and typography. Button row gap/direction/alignment do not
			// contribute here; the final Button supplies those defaults when its body is built.
			var computed = context.resolveStyle(new StyleTarget(Button.WidgetType, item.key, item.key, ItemClasses),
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
					widestItem.max((measurement.measure().width + shortcutWidth).ceil().toInt() + itemStyle.padding.left
					+ itemStyle.padding.right);
				measurement.dispose();
			}
			var label = new MiddleEllipsisText("menu-label", item.label, false, labelStyle);
			var itemSemantics = new Semantics(AccessibilityRole.MenuItem, item.label);
			itemSemantics.actions = AccessibilityAction.Select;
			var button = new Button(item.label, onClick: () -> {
				if (item.hasSelectHandler) item.onSelect();
				if (hasDismissHandler) onDismiss();
			}, key: item.key, enabled: item.enabled, variant: ButtonVariant.Navigation, classes: [ItemClass],
				trailingView: item.shortcut != null && !item.shortcut.isEmpty() ? new Text(item.shortcut,
				null,
				context.theme.tokens.textSecondary) : null, labelView: label,
				semantics: itemSemantics);
			var anchor:View = button;
			if (item.enabled) {
				var index = itemIds.length;
				itemIds.push(null);
				itemGeometry.push(null);
				var itemModifier = new RootModifier();
				itemModifier.onRoot(root -> itemIds[index] = root.id);
				itemModifier.onResolved(geometry -> itemGeometry[index] = geometry);
				itemModifier.on(UiEventKind.PointerMove, event -> {
					var id = itemIds[index];
					if (id == null) return;
					itemMove = event;
					focusState.pointerSelection = true;
					context.requestFocus(id);
				});
				anchor = itemModifier.modify(button);
			}
			var tooltip = new Tooltip("menu-label-tooltip", anchor, new Text(item.label), 0.0, 28.0, fillAnchor: true,
				showWhen: () -> label.truncated);
			children.push(new KeyedView(item.key, tooltip));
		}
		if (measureWidths) {
			focusState.cachedFonts = fonts;
			focusState.cachedWidthKeyA = widthCacheKey.a;
			focusState.cachedWidthKeyB = widthCacheKey.b;
			focusState.cachedWidestItem = widestItem;
		}
		var menuStyle = new LayoutStyle();
		// Include popup padding in the 360px cap and leave 8px at each window edge.
		var availableWidth = ((context.viewportWidth - 16.0).min(360.0) - 8.0).max(1.0);
		menuStyle.width = LayoutAxis.fixed(widestItem.min(availableWidth));
		menuStyle.childGap = 0.0;
		var content = new Column("menu-items", children, menuStyle);
		var popupStyle = new LayoutStyle {
			background = Color.rgba(0.0, 0.0, 0.0, 0.0),
			padding = new Insets(4.0, 4.0, 4.0, 4.0),
			clipToParent = false
		};
		var scrollStyle = new LayoutStyle {
			width = menuStyle.width,
			height = LayoutAxis.fit(0.0, (context.viewportHeight - 24.0).max(1.0))
		};
		var scroll = new ScrollView("menu-scroll", content, scrollStyle);
		// The menu is the keyboard owner, not its scroll area.
		var viewportGeometry:Null<ResolvedLayoutItem> = null;
		var scrollModifier = new RootModifier();
		scrollModifier.focusable = false;
		scrollModifier.onResolved(geometry -> viewportGeometry = geometry);
		var popup = new Popup(key, scrollModifier.modify(scroll), x, y, popupStyle,
			hasDismissHandler ? onDismiss : null, anchor: new Rect(x, y, 0.0, 0.0),
			label: "Menu", modal: true, dimBackdrop: false, menuSurface: true, viewportMargin: 8.0,
			flipHorizontally: true, onOutsideClick:);
		var menu = new RootModifier();
		menu.onRoot(root -> rootId = root.id);
		// Keep the modal keyboard owner independent of the highlighted action.
		menu.focusable = true;
		if (selectFirstOnOpen) menu.tabIndex = -1;
		menu.onResolved(_ -> {
			if (!focusState.initialFocusPending) return;
			focusState.initialFocusPending = false;
			var initial = selectFirstOnOpen && itemIds.length > 0 ? itemIds[0] : rootId;
			if (initial != null) context.requestFocusAfterLayout(initial);
		});
		// Blank space clears a pointer selection. Keyboard selection survives movement outside the items.
		menu.on(UiEventKind.PointerMove, event -> {
			var currentRootId = rootId;
			if (itemMove == event || !focusState.pointerSelection || currentRootId == null) return;
			focusState.pointerSelection = false;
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
				focusState.pointerSelection = false;
				var target = itemIds[next];
				var targetGeometry = itemGeometry[next];
				var viewportGeometry = viewportGeometry;
				if (targetGeometry != null && viewportGeometry != null) {
					var bounds = targetGeometry.viewportBounds();
					var top = viewportGeometry.viewportToLocalY(bounds.x, bounds.y);
					var bottom = viewportGeometry.viewportToLocalY(bounds.x + bounds.width, bounds.y + bounds.height);
					var offset = scroll.controller.offsetY;
					if (top < 0.0) offset += top;
					else if (bottom > scroll.controller.viewportHeight) offset += bottom
						- scroll.controller.viewportHeight;
					scroll.controller.jumpTo(scroll.controller.offsetX, offset.max(0.0));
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
		var semantics = new Semantics(AccessibilityRole.Menu, "Menu");
		semantics.states |= AccessibilityState.Modal;
		if (hasDismissHandler) semantics.actions |= AccessibilityAction.Dismiss;
		menu.semantics = semantics;
		if (hasDismissHandler) menu.on(UiEventKind.Activate, event -> {
			var currentRootId = rootId;
			if (currentRootId != null && event.target.equals(currentRootId)) onDismiss();
		});
		return context.build(popup, menu);
	}
}


/**
 * A menu's state while it is mounted: whether it still has to focus its first item, whether the pointer selects, and
 * the widest item it measured.
 */
class MenuFocusState {
	internal var initialFocusPending:Bool = true;
	internal var pointerSelection:Bool = false;
	internal var cachedFonts:Null<haxeon.ui.FontCollection> = null;
	internal var cachedWidthKeyA:Int = 0;
	internal var cachedWidthKeyB:Int = 0;
	internal var cachedWidestItem:Float = 160.0;

	internal function new() {}
}

/** Immutable menu command description. */
class MenuItem {
	/** Identifies the item within its menu. */
	public final key:String;
	/** The text it shows. */
	public final label:String;
	/** Called when the user chooses it. */
	public final onSelect:Void->Void;
	internal final hasSelectHandler:Bool;
	/** Whether it can be chosen. */
	public final enabled:Bool;
	/** The shortcut shown beside it, as text; it does not bind the keys. */
	public final shortcut:Null<String>;
	/** Whether a separator line comes before it. */
	public final separatorBefore:Bool;
	/** Whether it is a heading that labels the items after it rather than one to choose. */
	public final isHeading:Bool;

	/** A menu item labelled `label`. */
	public function new(key:String, label:String, ?onSelect:Void->Void, enabled:Bool = true,
			?shortcut:String, separatorBefore:Bool = false, isHeading:Bool = false) {
		this.shortcut = shortcut;
		this.separatorBefore = separatorBefore;
		this.isHeading = isHeading;
		if (key == null || key.isEmpty())
			throw new Exception("Menu items require stable non-empty keys");
		this.key = key;
		this.label = label == null ? "" : label;
		hasSelectHandler = onSelect != null;
		this.onSelect = onSelect == null ? () -> {} : onSelect;
		this.enabled = enabled;
	}
	/** A non-interactive section label, excluded from menu keyboard navigation. */
	public static function section(key:String, label:String, separatorBefore:Bool = false):MenuItem
		return new MenuItem(key, label, null, false, null, separatorBefore, true);
}
