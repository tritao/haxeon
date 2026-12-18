package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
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

/** Typed single-selection control with a positioned, keyboard-navigable option list. */
class Select<T> implements Stateful<SelectState<T>> {
	/** The class of the button that opens a select. */
	public static final TriggerClass = new StyleClass("select-trigger");

	/** The theme's rules for the trigger, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, TriggerClass), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.padding(new Insets(12.0, 8.0, 8.0, 8.0)),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		]),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceHover, TriggerClass, StyleState.Hovered),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceRaised, TriggerClass, StyleState.Pressed),
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, TriggerClass, StyleState.Focused), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.accent),
			StyleValue.borderWidth(2.0)
		])
	];

	final key:Key;
	/** The choices, each with a unique key, in the order the list shows them. */
	public final options:Array<SelectOption<T>>;

	/** The selected option's value. */
	public final value:T;

	/** Whether the control reacts to input. */
	public final enabled:Bool;

	/** The caller's style: the fields it assigns, over the theme's control size (`ThemeTokens.controlWidth`, `controlHeight`). */
	public final style:Null<LayoutStyle>;

	/** Called with the value of the option the user picks. */
	public final onChange:T->Void;
	var hasChangeHandler:Bool;

	/** The control's accessible name; without one it is named by the selected option. */
	public final accessibilityLabel:Null<String>;

	/**
	 * A drop-down list of `options` showing the one whose value is `value`. Throws when `key` is empty or two options
	 * share a key.
	 */
	public function new(key:String, options:Array<SelectOption<T>>, value:T, ?onChange:T->Void, ?style:LayoutStyle,
			enabled:Bool = true, ?accessibilityLabel:String) {
		if (key == null || key.isEmpty()) throw new Exception("Select requires a stable non-empty key");
		this.key = new Key(key);
		this.options = options == null ? [] : options.copy();
		this.value = value;
		hasChangeHandler = onChange != null;
		this.onChange = onChange == null ? (_:T) -> {}
			: onChange;
		this.style = style;

		var keys:Map<String, Bool> = new Map();
		for (option in this.options) {
			if (option == null || keys.exists(option.key)) throw new Exception("Select option keys must be unique");
			keys.set(option.key, true);
		}
		this.enabled = enabled;
		this.accessibilityLabel = accessibilityLabel;
	}

	public function scopeKey():String
		return key.rawValue;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Select)) return false;
		var other:Select<T> = cast previous;
		if (options.length != other.options.length) return false;
		for (index in 0...options.length) if (!sameOption(options[index], other.options[index])) return false;
		return key == other.key && sameValue(value, other.value) && enabled == other.enabled
			&& onChange == other.onChange && accessibilityLabel == other.accessibilityLabel
			&& sameStyle(style, other.style);
	}

	public function createState(context:BuildContext):SelectState<T>
		return new SelectState(value);

	public function updateState(state:SelectState<T>):Void
		state.adopt(value);

	public function body(context:BuildContext, state:SelectState<T>):ViewRoot {
		var style = defaultStyle(context.theme.tokens).overriddenBy(this.style);
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.TopToBottom;
		rootStyle.padding = new Insets(0.0, 0.0, 0.0, 0.0);
		rootStyle.childGap = 0.0;
		rootStyle.background = Color.rgba(0.0, 0.0, 0.0, 0.0);
		rootStyle.clipToParent = false;
		var root = context.createNode(context.rootId("select"), LayoutVisualKind.Box, rootStyle);
		root.hitTestSelf = false;

		// The user's last choice, until the caller gives a different value.
		var value = state.value;
		var selectedIndex = enabledValueIndex(value);
		if (selectedIndex < 0) selectedIndex = firstEnabledIndex();
		if (selectedIndex >= 0 && !sameValue(value, options[selectedIndex].value)) {
			value = options[selectedIndex].value;
		}

		var isOpen = state.open;
		var firstEnabled = firstEnabledIndex();
		if (!enabled || firstEnabled < 0) {
			if (isOpen) context.afterBuild(() -> state.open = false);
			isOpen = false;
		}
		var rootStyle = root.style;
		rootStyle.zIndex = isOpen ? 10 : 0;
		root.style = rootStyle;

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
			var changed = !sameValue(value, option.value);
			value = option.value;
			state.value = value;
			setActive(index);
			close();
			if (changed && hasChangeHandler) onChange(value);
		};
		var toggleOpen = () -> {
			if (!enabled || firstEnabled < 0) return;
			if (state.open) close();
			else {
				state.open = true;
				setActive(selectedIndex >= 0 ? selectedIndex : firstEnabled);
			}
		};

		var selectedLabel = selectedIndex >= 0 ? options[selectedIndex].label : "Select";
		if (selectedLabel.isEmpty()) selectedLabel = "Select";
		var triggerStyle = style;
		triggerStyle.width = LayoutAxis.grow();
		var triggerSemantics = new Semantics(AccessibilityRole.ComboBox,
			accessibilityLabel == null ? selectedLabel : accessibilityLabel,
			selectedLabel);
		triggerSemantics.actions = AccessibilityAction.Activate | AccessibilityAction.SetValue | (isOpen
			? AccessibilityAction.Collapse : AccessibilityAction.Expand);
		triggerSemantics.states |= AccessibilityState.HasPopup;
		if (isOpen) triggerSemantics.states |= AccessibilityState.Expanded;
		var trigger = new Button(
			selectedLabel,
			triggerStyle,
			toggleOpen,
			"trigger",
			enabled: enabled && firstEnabled >= 0,
			classes: [TriggerClass],
			// In the button's foreground, which keeps contrast with its state's background, as a combo box's toggle.
			trailingIcon: isOpen ? IconName.ChevronUp : IconName.ChevronDown,
			ellipsizeLabel: true,
			iconSize: 16.0,
			semantics: triggerSemantics
		);
		var triggerModifier = new RootModifier();
		triggerModifier.on(UiEventKind.KeyDown, event -> {
			if (!enabled || firstEnabled < 0) return;
			if (event.key == UiKey.Escape && state.open) {
				close();
				event.preventDefault();
				return;
			}
			if (event.key != UiKey.Down
				&& event.key != UiKey.Up && event.key != UiKey.Home && event.key != UiKey.End) return;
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
			for (index in 0...options.length) if (options[index].enabled
				&& (options[index].key == event.text || options[index].label == event.text)) {
				selectOption(index);
				event.preventDefault();
				return;
			}
		});
		var builtTrigger = context.withScope(new Key("trigger"),
			() -> context.build(trigger, triggerModifier));
		triggerNode = builtTrigger;
		root.add(builtTrigger);

		root.focusTrap = isOpen;
		if (isOpen) {
			var visibleIndices:Array<Int> = [];
			for (index in 0...options.length) visibleIndices.push(index);
			var popupOptions:Array<SelectOption<Dynamic>> = [];
			for (option in options) popupOptions.push(cast option);
			var popup = new SelectionPopup(popupOptions,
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
		for (index in 0...options.length) if (options[index].enabled && sameValue(options[index].value,
			value)) return index;
		return -1;
	}

	function firstEnabledIndex():Int {
		for (index in 0...options.length) if (options[index].enabled) return index;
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

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.fixed(tokens.controlWidth),
			height = LayoutAxis.fixed(tokens.controlHeight)
		};
		return result;
	}

	static function sameValue(left:Dynamic, right:Dynamic):Bool return left == right;

	static function sameOption<T>(left:SelectOption<T>, right:SelectOption<T>):Bool
		return left == right || left.key == right.key && left.label == right.label && sameValue(left.value, right.value)
			&& left.enabled == right.enabled;

	static function sameStyle(left:Null<LayoutStyle>, right:Null<LayoutStyle>):Bool {
		if (left == null || right == null) return left == right;
		return haxeon.Diff.mask(left, right) == 0;
	}
}

/** A select's state while it is mounted: the value the user chose, and its list's opening and active option. */
class SelectState<T> implements Observable {
	internal var value:T;
	internal var open:Bool = false;
	internal var active:Int = -1;

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:T;

	/** The open list's option rows, so the trigger's keys can move focus into the list. */
	@:unobservable internal final popupLink = new SelectionPopupLink();

	internal function new(value:T) {
		this.value = value;
		given = value;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:T):Void {
		if (haxeon.Equality.sameForChange(given, value)) return;
		given = value;
		this.value = value;
	}
}

/** Immutable typed option used by Select. */
class SelectOption<T> {
	/** Identifies the option within its list. */
	public final key:String;

	/** The text the list shows for it. */
	public final label:String;

	/** The value choosing it selects. */
	public final value:T;

	/** Whether it can be chosen. */
	public final enabled:Bool;

	/** An option for a `Select` or `ComboBox`. Throws when `key` is empty. */
	public function new(key:String, label:String, value:T, enabled:Bool = true) {
		if (key == null || key.isEmpty())
			throw new Exception("Select options require stable non-empty keys");
		this.key = key;
		this.label = label == null ? "" : label;
		this.value = value;
		this.enabled = enabled;
	}
}
