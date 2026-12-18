package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.widgets.text.TextField;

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
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.SelectionPopup.SelectionPopupLink;

/** Typed editable selection control with filtered, keyboard-navigable options. */
class ComboBox<T> implements Stateful<ComboBoxState<T>> {
	/** The class of a combo box's text field. */
	public static final TriggerClass = new StyleClass("combo-trigger");

	/** The class of the button beside its field. */
	public static final AccessoryClass = new StyleClass("field-accessory");

	/** The theme's rules for the trigger and its accessory, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(TextField.WidgetType, TriggerClass), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.padding(new Insets(10.0, 8.0, 4.0, 8.0)),
			// Corners as a select trigger's: the two sit side by side.
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		].concat(StyleValue.radiusAllToken(\ThemeTokens.radiusMedium))),
		ThemeRules.background(TextField.WidgetType, \ThemeTokens.surfaceHover, TriggerClass, StyleState.Hovered),
		ThemeRules.rule(ThemeRules.select(TextField.WidgetType, TriggerClass, StyleState.Focused), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.accent),
			StyleValue.borderWidth(2.0)
		]),
		// A control inside a field (the toggle): it shows the field's background and border through it, and marks hover,
		// press and focus inside them. It overrides every state the default `secondary` class sets.
		ThemeRules.rule(ThemeRules.select(Button.WidgetType, AccessoryClass), [
			StyleValue.background(ThemeRules.Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		].concat(StyleValue.radiusAllToken(\ThemeTokens.radiusSmall))),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceRaised, AccessoryClass, StyleState.Hovered),
		ThemeRules.background(Button.WidgetType, \ThemeTokens.surfaceSunken, AccessoryClass, StyleState.Pressed),
		ThemeRules.border(Button.WidgetType, \ThemeTokens.focusRing, 1.0, AccessoryClass, StyleState.Focused),
		ThemeRules.clearBackground(Button.WidgetType, AccessoryClass, StyleState.Selected),
		ThemeRules.clearBackground(Button.WidgetType, AccessoryClass, StyleState.Disabled)
	];

	final key:Key;
	/** The choices, each with a unique key, in the order the list shows them. */
	public final options:Array<SelectOption<T>>;

	/** The selected option's value. */
	public final value:T;

	/** Whether the field reacts to input; true unless set otherwise. */
	public final enabled:Bool;

	/** The caller's style: the fields it assigns, over the theme's control size (`ThemeTokens.controlWidth`, `controlHeight`). */
	public final style:Null<LayoutStyle>;

	/** The hint shown while the query is empty; "Search" by default. */
	public final placeholder:String;

	/** Called with the value of the option the user picks. */
	public final onChange:T->Void;

	/** Called with the query each time the user edits it, for a caller that loads its options as the user types. */
	public final onQueryChange:String->Void;

	/** Whether the caller passed `onChange`, which otherwise does nothing. */
	var hasChangeHandler:Bool;

	/** Whether the caller passed `onQueryChange`, which otherwise does nothing. */
	var hasQueryChangeHandler:Bool;

	/**
	 * A field that filters `options` by what the user types and selects one, showing `value` to start with. Throws when
	 * `key` is empty or two options share a key.
	 */
	public function new(key:String,
			options:Array<SelectOption<T>>,
			value:T,
			?onChange:T->Void,
			?style:LayoutStyle,
			?placeholder:String,
			?onQueryChange:String->Void,
			enabled:Bool = true) {
		if (key == null || key.isEmpty()) throw new Exception("ComboBox requires a stable non-empty key");
		this.key = new Key(key);
		this.options = options == null ? [] : options.copy();
		var keys:Map<String, Bool> = new Map();
		for (option in this.options) {
			if (option == null || keys.exists(option.key)) throw new Exception("ComboBox option keys must be unique");
			keys.set(option.key, true);
		}
		this.value = value;
		hasChangeHandler = onChange != null;
		this.onChange = onChange == null ? (_:T) -> {}
			: onChange;
		this.style = style;
		this.placeholder = placeholder == null || placeholder.isEmpty() ? "Search" : placeholder;
		this.onQueryChange = onQueryChange == null ? (_:String) -> {}
			: onQueryChange;
		hasQueryChangeHandler = onQueryChange != null;
		this.enabled = enabled;
	}

	public function scopeKey():String
		return key.rawValue;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ComboBox)) return false;
		var other:ComboBox<T> = cast previous;
		if (options.length != other.options.length) return false;
		for (index in 0...options.length) if (!sameOption(options[index], other.options[index])) return false;
		return key == other.key && sameValue(value, other.value) && enabled == other.enabled
			&& placeholder == other.placeholder && onChange == other.onChange && onQueryChange == other.onQueryChange
			&& sameStyle(style, other.style);
	}

	public function createState(context:BuildContext):ComboBoxState<T> {
		var index = selectedIndexOf(value);
		return new ComboBoxState(value, index >= 0 ? options[index].label : "");
	}

	public function updateState(state:ComboBoxState<T>):Void
		state.adopt(value);

	public function body(context:BuildContext, state:ComboBoxState<T>):ViewRoot {
		var style = defaultStyle(context.theme.tokens).overriddenBy(this.style);
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.TopToBottom;
		rootStyle.padding = new Insets(0.0, 0.0, 0.0, 0.0);
		rootStyle.childGap = 0.0;
		rootStyle.background = Color.rgba(0.0, 0.0, 0.0, 0.0);
		rootStyle.clipToParent = false;
		var root = context.createNode(context.rootId("combo-box"), LayoutVisualKind.Box, rootStyle);
		root.hitTestSelf = false;

		// The user's last choice, until the caller gives a different value.
		var value = state.value;
		var selectedIndex = selectedIndexOf(value);
		if (selectedIndex >= 0 && !sameValue(value, options[selectedIndex].value)) {
			value = options[selectedIndex].value;
		}
		var selectedLabel = selectedIndex >= 0 ? options[selectedIndex].label : "";
		var storedLabel = state.label;
		var query = state.query;
		var followsSelection = query == storedLabel;
		if (storedLabel != selectedLabel && followsSelection) query = selectedLabel;
		if (storedLabel != selectedLabel) {
			var nextLabel = selectedLabel;
			context.afterBuild(() -> {
				state.label = nextLabel;
				if (followsSelection) state.query = nextLabel;
			});
		}

		var filteredIndices:Array<Int> = [];
		var loweredQuery = query == selectedLabel ? "" : query.toLowerCase();
		for (index in 0...options.length) {
			var label = options[index].label.toLowerCase();
			if (loweredQuery.isEmpty() || label.contains(loweredQuery)) filteredIndices.push(index);
		}

		var isOpen = state.open;
		if (!enabled || filteredIndices.length == 0) {
			if (isOpen) context.afterBuild(() -> state.open = false);
			isOpen = false;
		}
		var rootStyle = root.style;
		rootStyle.zIndex = isOpen ? 10 : 0;
		root.style = rootStyle;
		var initialActive = filteredIndices.length == 0 ? -1 : filteredIndices[0];
		if (selectedIndex >= 0 && contains(filteredIndices, selectedIndex)) initialActive = selectedIndex;
		var active = state.active;
		if (!contains(filteredIndices, active)) active = initialActive;
		if (active != state.active) context.afterBuild(() -> state.active = active);

		var inputNode:Null<ViewRoot> = null;
		// The open popup's option rows, so the trigger's keys can move focus into the list.
		var popupLink = state.popupLink;
		var close = () -> {
			state.open = false;
			var target = inputNode;
			if (target != null) context.requestFocus(target.id);
		};
		var setActive = (index:Int) -> {
			if (contains(filteredIndices, index)) state.active = index;
		};
		var focusOption = (index:Int) -> {
			if (index >= 0 && index < popupLink.optionIds.length) context.requestFocus(popupLink.optionIds[index]);
		};
		var selectOption = (index:Int) -> {
			if (!enabled || !isEnabledIndex(index)) return;
			var option = options[index];
			var changed = !sameValue(value, option.value);
			value = option.value;
			state.value = value;
			query = option.label;
			state.query = query;
			state.label = query;
			setActive(index);
			close();
			if (changed && hasChangeHandler) onChange(value);
		};
		var open = () -> {
			if (!enabled || filteredIndices.length == 0) return;
			state.open = true;
			setActive(contains(filteredIndices, selectedIndex) ? selectedIndex : filteredIndices[0]);
		};
		var submitActive = () -> {
			var submittedIndex = state.active;
			if (contains(filteredIndices, submittedIndex)) selectOption(submittedIndex);
			else close();
		};

		var inputStyle = style;
		if (this.style == null) inputStyle.background = context.theme.tokens.surface;
		inputStyle.width = LayoutAxis.grow();
		// The toggle is the field's trailing accessory, so it sits inside the field's border and shows its background.
		var toggleSemantics = new Semantics(AccessibilityRole.Button, isOpen ? "Hide options" : "Show options");
		toggleSemantics.actions = AccessibilityAction.Activate | (isOpen
			? AccessibilityAction.Collapse : AccessibilityAction.Expand);
		toggleSemantics.states |= AccessibilityState.HasPopup;
		if (isOpen) toggleSemantics.states |= AccessibilityState.Expanded;
		var toggleStyle = new LayoutStyle {
			width = LayoutAxis.fixed(24),
			height = LayoutAxis.grow(),
			childAlignX = LayoutAlignmentX.Center
		};
		var toggle = new Button("", toggleStyle, () -> {
			if (state.open) close();
			else {
				open();
				var shown = inputNode;
				if (shown != null) context.requestFocus(shown.id);
			}
		}, "toggle", enabled:, classes: [AccessoryClass],
			leadingIcon: isOpen ? IconName.ChevronUp : IconName.ChevronDown, iconSize: 16.0,
			accessibilityLabel: isOpen ? "Hide options" : "Show options", semantics: toggleSemantics);
		var input = new TextField("input", query, next -> {
			query = next == null ? "" : next;
			state.query = query;
			if (hasQueryChangeHandler) onQueryChange(query);
			if (enabled) state.open = true;
		}, inputStyle, placeholder, enabled:, classes: [TriggerClass],
			semanticRole: AccessibilityRole.ComboBox,
			semanticActions: AccessibilityAction.SetValue | AccessibilityAction.SetSelection | (isOpen
			? AccessibilityAction.Collapse : AccessibilityAction.Expand),
			semanticStates: AccessibilityState.HasPopup
			| (isOpen ? AccessibilityState.Expanded : AccessibilityState.empty()),
			onSubmit: _ -> {
			if (!state.open) open();
			else submitActive();
		}, leading: new Icon("input-search", IconName.Search, 14.0,
			enabled ? context.theme.tokens.textSecondary : context.theme.tokens.textDisabled),
			trailing: new FieldControl(toggle));
		var inputModifier = new RootModifier();
		inputModifier.on(UiEventKind.PointerDown, event -> {
			if (enabled && event.button == 0) open();
		});
		inputModifier.on(UiEventKind.Activate, event -> {
			if (!enabled) return;
			if (!state.open) open();
			else submitActive();
			event.preventDefault();
		});
		inputModifier.on(UiEventKind.AccessibilitySetValue, event -> {
			if (!enabled || event.text == null) return;
			for (index in 0...options.length) if (options[index].enabled
				&& (options[index].key == event.text || options[index].label == event.text)) {
				selectOption(index);
				event.preventDefault();
				return;
			}
		});
		inputModifier.on(UiEventKind.KeyDown, event -> {
			if (!enabled) return;
			if (event.key == UiKey.Escape && state.open) {
				close();
				event.preventDefault();
				return;
			}
			if (event.key != UiKey.Down
				&& event.key != UiKey.Up && event.key != UiKey.Home && event.key != UiKey.End) return;
			if (filteredIndices.length == 0) return;
			var wasOpen = state.open;
			if (!wasOpen) open();
			var next = state.active;
			if (event.key == UiKey.Home) next = firstEnabledIn(filteredIndices);
			else if (event.key == UiKey.End) next = lastEnabledIn(filteredIndices);
			else if (wasOpen) {
				next = nextEnabled(filteredIndices, state.active, event.key == UiKey.Down ? 1 : -1);
			}
			setActive(next);
			if (wasOpen) focusOption(filteredPosition(filteredIndices, next));
			event.preventDefault();
		});
		var builtInput = context.withScope(new Key("input"), () -> context.build(input, inputModifier));
		inputNode = builtInput;
		root.add(builtInput);

		root.focusTrap = isOpen;
		if (isOpen && filteredIndices.length > 0) {
			var popupOptions:Array<SelectOption<Dynamic>> = [];
			for (option in options) popupOptions.push(cast option);
			var popup = new SelectionPopup(popupOptions,
				filteredIndices, value, active, builtInput.id, popupLink,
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

	/** The option `value` selects: the enabled one with that value, else the first enabled one, or -1. */
	function selectedIndexOf(value:T):Int {
		var index = enabledValueIndex(value);
		return index >= 0 ? index : firstEnabledIndex();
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

	function firstEnabledIn(indices:Array<Int>):Int {
		for (index in indices) if (isEnabledIndex(index)) return index;
		return -1;
	}

	function lastEnabledIn(indices:Array<Int>):Int {
		var position = indices.length - 1;
		while (position >= 0) {
			if (isEnabledIndex(indices[position])) return indices[position];
			position--;
		}
		return -1;
	}

	function isEnabledIndex(index:Int):Bool return index >= 0 && index < options.length && options[index].enabled;

	function filteredPosition(indices:Array<Int>, index:Int):Int {
		for (position in 0...indices.length) if (indices[position] == index) return position;
		return -1;
	}

	function nextEnabled(indices:Array<Int>, index:Int, direction:Int):Int {
		var position = filteredPosition(indices, index);
		if (position < 0 || indices.length == 0) return -1;
		for (_ in 0...indices.length) {
			position = (position + direction + indices.length) % indices.length;
			if (isEnabledIndex(indices[position])) return indices[position];
		}
		return index;
	}

	static function contains(values:Array<Int>, value:Int):Bool {
		for (entry in values) if (entry == value) return true;
		return false;
	}


	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.fixed(tokens.controlWidth),
			height = LayoutAxis.fixed(tokens.controlHeight),
			clipHorizontal = true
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

/**
 * A combo box's state while it is mounted: the value the user chose, the query they typed, and its list's opening and
 * active option.
 */
class ComboBoxState<T> implements Observable {
	internal var value:T;

	/** The label of the selection the query last followed. */
	internal var label:String;

	internal var query:String;
	internal var open:Bool = false;
	internal var active:Int = -1;

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:T;

	/** The open list's option rows, so the field's keys can move focus into the list. */
	@:unobservable internal final popupLink = new SelectionPopupLink();

	internal function new(value:T, label:String) {
		this.value = value;
		given = value;
		this.label = label;
		query = label;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:T):Void {
		if (haxeon.Equality.sameForChange(given, value)) return;
		given = value;
		this.value = value;
	}
}
