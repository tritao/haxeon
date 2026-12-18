package haxeon.ui.widgets.controls;

import haxeon.ui.core.ChosenValue;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.controls.Radio;

/** Exclusive radio options with stable selected state and arrow-key traversal. */
class RadioGroup implements Stateful<ChosenValue<String>> {
	/** The kind of component it is, "radio-group". */
	public static final Kind = new StyleType("radio-group");

	/** The choices, in the order shown; keys and values are unique. */
	public final options:Array<RadioOption>;

	/** The chosen option's value. A disabled or unknown value gives way to the first enabled option. */
	public final value:String;

	/** The group's box, which stacks its buttons. */
	public final style:LayoutStyle;

	/** Called with the newly chosen value when the user picks another option. */
	public final onChange:String->Void;
	var hasChangeHandler:Bool;

	/** A group of radio buttons for `options`, with `value` chosen. Throws when two options share a key or a value. */
	public function new(options:Array<RadioOption>,
			value:String,
			?onChange:String->Void,
			?style:LayoutStyle) {
		this.options = options == null ? [] : options.copy();
		this.value = value == null ? "" : value;
		this.style = defaultStyle().overriddenBy(style);
		hasChangeHandler = onChange != null;
		this.onChange = onChange == null ? _ -> {}
			: onChange;
		var keys:Map<String, Bool> = new Map();
		var values:Map<String, Bool> = new Map();
		for (option in this.options) {
			if (option == null
				|| keys.exists(option.key)
				|| values.exists(option.value)) throw new Exception("Radio option keys and values must be unique");
			keys.set(option.key, true);
			values.set(option.value, true);
		}
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is RadioGroup)) return false;
		var other:RadioGroup = cast previous;
		if (options.length != other.options.length) return false;
		for (index in 0...options.length) {
			var option = options[index], was = other.options[index];
			if (option != was && (option.key != was.key || option.label != was.label || option.value != was.value
				|| option.enabled != was.enabled)) return false;
		}
		return value == other.value && onChange == other.onChange
			&& haxeon.Diff.mask(style, other.style) == 0;
	}

	public function createState(context:BuildContext):ChosenValue<String>
		return new ChosenValue(value);

	public function updateState(chosen:ChosenValue<String>):Void
		chosen.adopt(value);

	public function body(context:BuildContext, chosen:ChosenValue<String>):ViewRoot {
		var root = context.createNode(context.rootId("radio-group"), LayoutVisualKind.Box, style);
		root.semantics = new Semantics(AccessibilityRole.Group, "Radio group");
		// The user's last choice, until the caller gives a different value; a disabled one shows the first enabled.
		var active = chosen.value;
		if (!hasEnabledValue(active)) active = firstEnabledValue();
		var value = active;

		var nodes:Array<ViewRoot> = [];
		var select = (next:String) -> {
			if (next == value) return;
			value = next;
			chosen.value = next;
			if (hasChangeHandler) onChange(next);
		};
		for (option in options) {
			var radio = new Radio(option.label, option.value, option.value == active, next -> {
				select(next);
			}, null, option.enabled);
			var radioIndex = nodes.length;
			var modifier = new RootModifier();
			modifier.on(UiEventKind.KeyDown, event -> {
				var direction = event.key == UiKey.Right
					|| event.key == UiKey.Down ? 1 : event.key == UiKey.Left || event.key == UiKey.Up ? -1 : 0;
				if (direction == 0 || nodes.length == 0) return;
				var nextIndex = radioIndex;
				for (_ in 0...nodes.length) {
					nextIndex = (nextIndex + direction + nodes.length) % nodes.length;
					if (options[nextIndex].enabled) break;
				}
				if (options[nextIndex].enabled) {
					select(options[nextIndex].value);
					context.requestFocus(nodes[nextIndex].id);
					event.preventDefault();
				}
			});
			var node = context.buildKeyed(new Key(option.key), radio, modifier);
			root.add(node);
			nodes.push(node);
		}
		return root;
	}

	function hasEnabledValue(value:String):Bool {
		for (option in options) if (option.enabled && option.value == value) return true;
		return false;
	}

	function firstEnabledValue():String {
		for (option in options) if (option.enabled) return option.value;
		return "";
	}

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), childGap = 2.0};
		return result;
	}
}

/** One keyed option in a RadioGroup. */
class RadioOption {
	/** Identifies the option within its group, so its button keeps its state across rebuilds. */
	public final key:String;

	/** The text shown beside the button. */
	public final label:String;

	/** The value the group takes when this option is chosen. */
	public final value:String;

	/** Whether the option can be chosen. */
	public final enabled:Bool;

	/** An option for a `RadioGroup`. Throws when `key` or `value` is empty. */
	public function new(key:String, label:String, value:String, enabled:Bool = true) {
		if (value == null || value.isEmpty())
			throw new Exception("Radio options require stable keys and non-empty values");
		this.key = key;
		this.label = label == null ? "" : label;
		this.value = value;
		this.enabled = enabled;
	}
}
