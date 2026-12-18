package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.scroll.ScrollController;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.core.RenderNode;
import haxeon.ui.TextStyle;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeTokens;

/** What a popup's caller reads back from its last build: the IDs of its option rows, to move focus to them. */
internal class SelectionPopupLink {
	public final optionIds:Array<WidgetId> = [];

	public function new() {}
}

/**
 * The popup list shared by Select and ComboBox, as a controlled component: the caller owns the selected value and the
 * active option, and moving through the list or choosing an option reports to it.
 */
internal class SelectionPopup implements Stateful<SelectionPopupScrollState> {
	/** The style type of the options list, "selection-popup". */
	public static final WidgetType = new StyleType("selection-popup");

	/** The class of each option's button. */
	public static final OptionClass = new StyleClass("selection-option");

	/** The theme's rules for the popup and its options, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, OptionClass), [
			StyleValue.background(ThemeRules.Clear),
			StyleValue.padding(new Insets(28.0, 5.0, 10.0, 5.0))
		]),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, OptionClass, StyleState.Hovered),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, OptionClass, StyleState.Focused),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.selection, OptionClass, StyleState.Selected),
		ThemeRules.rule(ThemeRules.select(WidgetType), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0),
			StyleValue.colorToken(StyleProperty.ShadowColor, \ThemeTokens.selectionPopupShadow),
			StyleValue.number(StyleProperty.ShadowOffsetY, 3.0),
			StyleValue.shadowBlur(8.0)
		].concat(StyleValue.radiusAllToken(\ThemeTokens.radiusMedium)))
	];

	static final OptionClasses = [OptionClass];

	final options:Array<SelectOption<Dynamic>>;
	final visibleIndices:Array<Int>;
	final selectedValue:Dynamic;
	final activeIndex:Int;
	/** The trigger the popup opens against. */
	final trigger:WidgetId;
	final link:SelectionPopupLink;
	final onSelect:Int->Void;
	final onClose:Void->Void;
	final onActive:Int->Void;

	public function new(options:Array<SelectOption<Dynamic>>,
			visibleIndices:Array<Int>,
			selectedValue:Dynamic,
			activeIndex:Int,
			trigger:WidgetId,
			link:SelectionPopupLink,
			@:escaping onSelect:Int->Void,
			@:escaping onClose:Void->Void,
			@:escaping onActive:Int->Void) {
		this.options = options;
		this.visibleIndices = visibleIndices;
		this.selectedValue = selectedValue;
		this.activeIndex = activeIndex;
		this.trigger = trigger;
		this.link = link;
		this.onSelect = onSelect;
		this.onClose = onClose;
		this.onActive = onActive;
	}

	public function scopeKey():String return "options";

	public function inputsEqual(previous:View):Bool {
		if (!(previous is SelectionPopup)) return false;
		var other:SelectionPopup = cast previous;
		if (link != other.link || !sameValue(selectedValue, other.selectedValue) || activeIndex != other.activeIndex
			|| !trigger.equals(other.trigger) || options.length != other.options.length
			|| visibleIndices.length != other.visibleIndices.length)
			return false;
		for (index in 0...options.length) if (options[index] != other.options[index]) return false;
		for (index in 0...visibleIndices.length) if (visibleIndices[index] != other.visibleIndices[index]) return false;
		return true;
	}


	public function createState(context:BuildContext):SelectionPopupScrollState
		return new SelectionPopupScrollState(activeIndex);

	public function body(context:BuildContext, scrollState:SelectionPopupScrollState):ViewRoot {
		var dropdownId = context.rootId("selection-popup");
		var latest = context.latestOf(this);
		link.optionIds.truncate(0);
		var scrollController:Null<ScrollController> = null;
		var edge = (context.viewportWidth * 0.5).min(8.0);
		var rowHeight = 32.0;
		var dropdownStyle = new LayoutStyle();
		// Its options' width, at least the trigger's, below the trigger or above it where there is more room, and no taller than
		// the room there: layout places it (LayoutAnchor) and its options scroll in what it is given.
		dropdownStyle.width = LayoutAxis.fit(0.0, (context.viewportWidth - edge * 2.0).max(1.0));
		dropdownStyle.height = LayoutAxis.fit();
		dropdownStyle.direction = LayoutDirection.TopToBottom;
		dropdownStyle.positioning = LayoutPositioning.Absolute;
		dropdownStyle.overlay = true;
		dropdownStyle.clipToParent = false;
		dropdownStyle.padding = new Insets(4.0, 4.0, 4.0, 4.0);
		dropdownStyle.childGap = 2.0;
		dropdownStyle.radiusTopLeft = dropdownStyle.radiusTopRight = 5.0;
		dropdownStyle.radiusBottomLeft = dropdownStyle.radiusBottomRight = 5.0;
		var dropdownIdentity = new StyleIdentity(WidgetType, "options", "options");
		var dropdownComputed = context.resolveStyled(dropdownId, dropdownIdentity, dropdownStyle);
		var dropdown = context.createResolvedNode(dropdownId, LayoutVisualKind.Box, dropdownComputed.toNodeStyle());
		context.applyStyled(dropdown, dropdownIdentity, dropdownComputed);
		dropdown.anchor = new LayoutAnchor(target: Node(trigger.value), side: AnchorSide.Below, gap: 4.0,
			flip: true,
			margin: edge, matchAnchor: true, limitToRoom: true);
		var listSemantics = new Semantics(AccessibilityRole.List, "Options") {
			orientation = AccessibilityOrientation.Vertical,
			actions = AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward
		};
		dropdown.semantics = listSemantics;
		// A menu owns wheel input even at its limits or when all options fit.
		// Otherwise its enclosing scroll view moves underneath the open popup.
		var ownWheel = (event:UiEvent) -> {
			var controller = scrollController;
			if (!event.defaultPrevented && controller != null) controller.scrollBy(0.0, event.deltaY);
			event.preventDefault();
			event.stopPropagation();
		};
		dropdown.on(UiEventKind.Scroll, ownWheel);
		var optionParent:RenderNode;
		{
			if (scrollState.activeIndex != activeIndex) {
				scrollState.activeIndex = activeIndex;
				scrollState.revealPending = true;
			}
			scrollController = scrollState.controller;
			var controller:ScrollController = scrollController;
			var viewportStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				clipVertical = true
			};
			var contentStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.TopToBottom,
				childGap = 2.0
			};
			optionParent = context.createNode(context.rootId("option-content"), LayoutVisualKind.Box, contentStyle);
			var scroll = new ScrollView("option-viewport",
				new SelectionPopupContent(optionParent),
				viewportStyle,
				ScrollAxis.Vertical,
				controller,
				onScroll: ownWheel,
				showScrollbar: false);
			dropdown.add(scroll.build(context));
			// Layout scrolls a newly active option into view as it settles the list's offset.
			if (scrollState.revealPending) {
				scrollState.revealPending = false;
				var position = visiblePosition(scrollState.activeIndex);
				if (position >= 0) {
					var optionTop = position * (rowHeight + 2.0);
					controller.revealRange(true, optionTop, optionTop + rowHeight);
				}
			}
		}

		for (position in 0...visibleIndices.length) {
			var originalIndex = visibleIndices[position];
			var option:SelectOption<Dynamic> = options[originalIndex];
			var optionStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(rowHeight)};
			// The selection check is painted in the first 20 px of the row; the label starts after it
			// on every row, so the text lines up whether or not that row is the selected one.
			optionStyle.padding = new Insets(26.0, 5.0, 9.0, 5.0);
			var optionEnabled = isEnabled(originalIndex);
			var optionSelected = sameValue(option.value, selectedValue);
			var optionSemantics = new Semantics(AccessibilityRole.ListItem, option.label) {
				actions = optionEnabled ? AccessibilityAction.Select : AccessibilityAction.empty(),
				setSize = visibleIndices.length,
				positionInSet = position + 1
			};
			var optionButton = new Button(option.label, optionStyle, () -> {
				var handler = latest().onSelect;
				if (handler != null) handler(originalIndex);
			}, option.key, enabled: optionEnabled, variant: ButtonVariant.Navigation, selected: optionSelected,
				classes: OptionClasses,
				trailingView: optionSelected ? SelectionIndicator.check("option-check-" + originalIndex,
				context.theme.tokens.textPrimary) : null, ellipsizeLabel: true, semantics: optionSemantics);
			var optionPosition = position;
			var optionModifier = new RootModifier();
			optionModifier.on(UiEventKind.KeyDown, event -> {
				if (event.key == UiKey.Escape) {
					var close = latest().onClose;
					if (close != null) close();
					event.preventDefault();
					return;
				}
				var next = -1;
				if (event.key == UiKey.Home) next = firstEnabledVisible();
				else if (event.key == UiKey.End) next = lastEnabledVisible();
				else if (event.key == UiKey.Down
					|| event.key == UiKey.Right) next = nextEnabled(visibleIndices[optionPosition], 1);
				else if (event.key == UiKey.Up
					|| event.key == UiKey.Left) next = nextEnabled(visibleIndices[optionPosition],
					-1);
				if (next < 0) return;
				var popup = latest();
				if (popup.onActive != null) popup.onActive(next);
				var nextPosition = visiblePosition(next);
				if (nextPosition >= 0 && nextPosition < popup.link.optionIds.length)
					context.requestFocus(popup.link.optionIds[nextPosition]);
				event.preventDefault();
			});
			var optionNode = context.withScope(new haxeon.ui.core.Key("option-" + option.key),
				() -> context.build(optionButton, optionModifier));
			link.optionIds.push(optionNode.id);
			optionParent.add(optionNode);
		}

		return dropdown;
	}

	function isEnabled(index:Int):Bool return index >= 0 && index < options.length && options[index].enabled;

	/** The next enabled visible option after `index` in `direction`, wrapping; `index` itself when there is none. */
	function nextEnabled(index:Int, direction:Int):Int {
		var position = visiblePosition(index);
		if (position < 0 || visibleIndices.length == 0) return index;
		for (_ in 0...visibleIndices.length) {
			position = (position + direction + visibleIndices.length) % visibleIndices.length;
			if (isEnabled(visibleIndices[position])) return visibleIndices[position];
		}
		return index;
	}

	function firstEnabledVisible():Int {
		for (index in visibleIndices) if (isEnabled(index)) return index;
		return -1;
	}

	function lastEnabledVisible():Int {
		var position = visibleIndices.length - 1;
		while (position >= 0) {
			var index = visibleIndices[position];
			if (isEnabled(index)) return index;
			position--;
		}
		return -1;
	}

	function visiblePosition(index:Int):Int {
		for (position in 0...visibleIndices.length) if (visibleIndices[position] == index) return position;
		return -1;
	}

	static function sameValue(left:Dynamic, right:Dynamic):Bool return left == right;
}


private class SelectionPopupContent implements View {
	final node:RenderNode;
	public function new(node:RenderNode) this.node = node;
	public function build(context:BuildContext):ViewRoot return node;
}

/** The popup's state while it is open: its options' scroll offset, and whether to reveal the active option. */
internal class SelectionPopupScrollState {
	public final controller = new ScrollController();
	public var activeIndex:Int;
	public var revealPending = true;

	public function new(activeIndex:Int) this.activeIndex = activeIndex;
}
