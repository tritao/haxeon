package haxeon.ui.widgets.controls;

import haxeon.ui.LengthUnit;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.SelectionPopup;

/**
 * Typed single-selection control with a positioned, keyboard-navigable option list.
 *
 * With an `onChange` the caller owns the value: a pick is reported, and the control shows it once the caller keeps it in
 * tracked state (a `Signal` or an `Observable` field) and describes the control again with it. A caller that refuses the
 * pick keeps its value, so the control goes on showing that one. Without an `onChange` the control keeps the user's
 * choice itself, until the caller gives a different value.
 */
struct Select<T:Equatable> implements Stateful<SelectState<T>> implements Equatable {
	/** The kind of component it is, "select". */
	public static final Kind = StyleType("select");

	/** The class of the button that opens a select. */
	public static final TriggerClass = StyleClass("select-trigger");

	/** The theme's rules for the trigger, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, TriggerClass), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.padding(Insets(0.75, 0.5, 0.5, 0.5), Rem),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		]),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, TriggerClass, StyleState.Hovered),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceRaised, TriggerClass, StyleState.Pressed),
		ThemeRules.rule(ThemeRules.select(Button.Kind, TriggerClass, StyleState.FocusVisible), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.accent),
			StyleValue.borderWidth(2.0)
		])
	];

	/** The choices, each with a unique key, in the order the list shows them. */
	public final options:Array<SelectOption<T>>;

	/** The selected option's value; without an `onChange`, the one selected until the user picks another. */
	public final value:T;

	/** Whether the control reacts to input. */
	public final enabled:Bool;

	/** The caller's style: the fields it assigns, over the theme's control size (`ThemeTokens.controlWidth`, `controlHeight`). */
	public final style:Null<LayoutStyle>;

	/** Called with the value of the option the user picks, which the caller accepts by giving it as `value`. */
	public final onChange:Null<Handler<(T) -> Void>>;

	/** The control's accessible name; without one it is named by the selected option. */
	public final accessibilityLabel:Null<String>;

	/**
	 * A drop-down list of `options` showing the one whose value is `value`. Throws when two options
	 * share a key.
	 */
	public function new(options:Array<SelectOption<T>>, value:T, ?onChange:(T) -> Void, ?style:LayoutStyle,
			enabled:Bool = true, ?accessibilityLabel:String) {
		this.options = options == null ? [] : options.copy();
		this.value = value;
		this.onChange = onChange == null ? null : Handler(onChange);
		this.style = style;

		var keys:Map<String, Bool> = Map();
		for (option in this.options) {
			if (keys.exists(option.key)) throw Exception("Select option keys must be unique");
			keys.set(option.key, true);
		}
		this.enabled = enabled;
		this.accessibilityLabel = accessibilityLabel;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):SelectState<T>
		return SelectState(value);

	public function updateState(state:SelectState<T>):Void
		state.adopt(value);

	public function body(context:BuildContext, state:SelectState<T>):ViewRoot {
		var style = defaultStyle(context).overriddenBy(this.style);
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.TopToBottom;
		rootStyle.padding = Insets(0.0, 0.0, 0.0, 0.0);
		rootStyle.childGap = 0.0;
		rootStyle.background = Color.rgba(0.0, 0.0, 0.0, 0.0);
		rootStyle.clipToParent = false;
		var root = context.createNode(context.rootId("select"), LayoutVisualKind.Box, rootStyle);
		root.hitTestSelf = false;

		// A caller that hears of picks owns the value, so a pick it refuses is never shown.
		var controlled = onChange != null;
		var value = controlled ? this.value : state.value;
		var selectedIndex = enabledValueIndex(value);
		if (selectedIndex < 0) selectedIndex = firstEnabledIndex();
		if (selectedIndex >= 0 && value != options[selectedIndex].value) {
			value = options[selectedIndex].value;
		}

		var isOpen = state.open;
		var firstEnabled = firstEnabledIndex();
		if (!enabled || firstEnabled < 0) {
			if (isOpen) context.afterBuild(() -> state.open = false);
			isOpen = false;
		}
		var nodeStyle = root.style;
		nodeStyle.zIndex = isOpen ? 10 : 0;
		root.style = nodeStyle;

		var initialActive = selectedIndex >= 0 ? selectedIndex : firstEnabled;
		var active = state.active;
		if (!isEnabledIndex(active)) active = initialActive;
		if (active != state.active) context.afterBuild(() -> state.active = active);

		var triggerNode:Null<ViewRoot> = null;
		// The open popup's option rows, so the trigger's keys can move focus into the list.
		var popupLink = state.popupLink;
		var close = () -> {
			state.open = false;
			var target = triggerNode;
			if (target != null) context.requestFocus(target.id);
		};
		var setActive = (index:Int) -> {
			if (isEnabledIndex(index)) state.active = index;
		};
		var focusOption = (index:Int) -> {
			if (index >= 0 && index < popupLink.optionIds.length) context.requestFocus(popupLink.optionIds[index]);
		};
		var nextEnabled = (index:Int, direction:Int) -> {
			if (options.length == 0) return -1;
			var candidate = index;
			for (_ in 0...options.length) {
				candidate = (candidate + direction + options.length) % options.length;
				if (isEnabledIndex(candidate)) return candidate;
			}
			return index;
		};
		var selectOption = (index:Int) -> {
			if (!enabled || !isEnabledIndex(index)) return;
			var option = options[index];
			// A second pick can come before the caller describes the first: going back to the shown value is a change then.
			var changed = value != option.value
				|| (enabledValueIndex(state.value) >= 0 && state.value != option.value);
			state.value = option.value;
			if (!controlled) value = option.value;
			setActive(index);
			close();
			var handler = onChange;
			if (changed && handler != null) handler.call(option.value);
		};
		var toggleOpen = () -> {
			if (!enabled || firstEnabled < 0) return;
			if (state.open) {
				close();
			}
			else {
				state.open = true;
				setActive(selectedIndex >= 0 ? selectedIndex : firstEnabled);
			}
		};

		var selectedLabel = selectedIndex >= 0 ? options[selectedIndex].label : "Select";
		if (selectedLabel.isEmpty()) selectedLabel = "Select";
		var triggerStyle = style;
		triggerStyle.width = LayoutAxis.grow();
		var triggerSemantics = Semantics(AccessibilityRole.ComboBox,
			accessibilityLabel ?? selectedLabel,
			selectedLabel,
			states: isOpen ? AccessibilityState.HasPopup | AccessibilityState.Expanded : AccessibilityState.HasPopup,
			actions: AccessibilityAction.Activate | AccessibilityAction.SetValue | (isOpen
			? AccessibilityAction.Collapse : AccessibilityAction.Expand));
		var trigger = Button(
			selectedLabel,
			triggerStyle,
			toggleOpen,
			enabled: enabled && firstEnabled >= 0,
			classes: [TriggerClass],
			// In the button's foreground, which keeps contrast with its state's background, as a combo box's toggle.
			trailingIcon: isOpen ? IconName.ChevronUp : IconName.ChevronDown,
			ellipsizeLabel: true,
			semantics: triggerSemantics
		);
		var triggerModifier = RootModifier();
		triggerModifier.on(UiEventKind.KeyDown, event -> {
			if (!enabled || firstEnabled < 0) return;
			if (event.key == UiKey.Escape && state.open) {
				close();
				event.preventDefault();
				return;
			}
			if (event.key != UiKey.Down
				&& event.key != UiKey.Up && event.key != UiKey.Home && event.key != UiKey.End) {
				return;
			}
			var wasOpen = state.open;
			state.open = true;
			var base = selectedIndex >= 0 ? selectedIndex : firstEnabled;
			var next:Int = base;
			if (event.key == UiKey.Home) next = firstEnabled;
			else if (event.key == UiKey.End) next = lastEnabledIndex();
			else if (wasOpen) next = nextEnabled(state.active, event.key == UiKey.Down ? 1 : -1);
			setActive(next);
			if (wasOpen) focusOption(next);
			event.preventDefault();
		});
		triggerModifier.on(UiEventKind.AccessibilitySetValue, event -> {
			if (!enabled || event.text == null) return;
			for (index in 0...options.length) {
				if (options[index].enabled
					&& (options[index].key == event.text || options[index].label == event.text)) {
					selectOption(index);
					event.preventDefault();
					return;
				}
			}
		});
		var builtTrigger = context.withSlot(Key("trigger"),
			() -> context.build(trigger, triggerModifier));
		triggerNode = builtTrigger;
		root.add(builtTrigger);

		root.focusTrap = isOpen;
		if (isOpen) {
			var visibleIndices:Array<Int> = [];
			for (index in 0...options.length) visibleIndices.push(index);
			var popup = SelectionPopup(options,
				visibleIndices, value, active, builtTrigger.id, popupLink,
				(index:Int) -> {
					selectOption(index);
				}, close, (index:Int) -> {
				setActive(index);
			});
			root.add(context.build(popup));
			root.onPointerDownOutside(event -> {
				if (event.button == 0) close();
			});
		}
		root.on(UiEventKind.KeyDown, event -> {
			if (event.key == UiKey.Escape && state.open) {
				close();
				event.preventDefault();
			}
		});
		return root;
	}

	function enabledValueIndex(value:T):Int {
		for (index in 0...options.length) {
			if (options[index].enabled && options[index].value == value) return index;
		}
		return -1;
	}

	function firstEnabledIndex():Int {
		for (index in 0...options.length) {
			if (options[index].enabled) return index;
		}
		return -1;
	}

	function lastEnabledIndex():Int {
		var index = options.length - 1;
		while (index >= 0) {
			if (options[index].enabled) return index;
			index--;
		}
		return -1;
	}

	function isEnabledIndex(index:Int):Bool return index >= 0 && index < options.length && options[index].enabled;

	static function defaultStyle(context:BuildContext):LayoutStyle {
		var tokens = context.theme.tokens;
		var result = LayoutStyle {
			width = LayoutAxis.fixed(tokens.controlWidth),
			height = LayoutAxis.fixed(context.pixels(tokens.controlHeight))
		};
		return result;
	}

}

/** A select's state while it is mounted: the value the user picked last, and its list's opening and active option. */
class SelectState<T> implements Observable {
	internal var open:Bool = false;
	internal var active:Int = -1;

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:T;

	/** The open list's option rows, so the trigger's keys can move focus into the list. */
	@:unobservable internal final popupLink = SelectionPopupLink();

	internal function new(internal var value:T) {
		given = value;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:T):Void {
		if (std.Equality.sameForChange(given, value)) return;
		given = value;
		this.value = value;
	}
}

/** One keyed option of a Select or ComboBox; two are equal when their fields are. */
struct SelectOption<T:Equatable> implements Equatable {
	/** Identifies the option within its list. */
	public final key:String;

	/** The text the list shows for it. */
	public final label:String;

	/** The value choosing it selects. */
	public final value:T;

	/** Whether it can be chosen. */
	public final enabled:Bool;

	/** An option for a `Select` or `ComboBox`. */
	public function new(key:String, label:String, value:T, enabled:Bool = true) {
		this.key = key;
		this.label = label ?? "";
		this.value = value;
		this.enabled = enabled;
	}
}
