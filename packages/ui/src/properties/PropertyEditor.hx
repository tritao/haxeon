package haxeon.ui.properties;

import haxeon.ui.LengthUnit;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.layout.Box;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Component;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.core.NodeId;
import haxeon.ui.icons.IconName;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyValue;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.Insets;

/** Descriptor-driven inspector that routes edits through the active document. */
struct PropertyEditor implements Stateful<PropertyEditorState> implements Equatable {
	/** The kind of component it is, "property-editor". */
	public static final Kind = StyleType("property-editor");

	/** The class of a property's text field. */
	public static final InputClass = StyleClass("property-input");

	/** The theme's rules for the inputs, over its tokens. */
	@:processWide("the theme's rules, only ever read")
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(TextField.Kind, InputClass), [
			StyleValue.height(LayoutAxis.fixed(2.0), Rem),
			StyleValue.padding(Insets(0.5, 0.3125, 0.5, 0.3125), Rem),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		]),
		ThemeRules.textColor(TextField.Kind, \ThemeTokens.textDisabled, InputClass, StyleState.Disabled),
		ThemeRules.rule(ThemeRules.select(TextField.Kind, InputClass, StyleState.Hovered), [
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.borderStrong)
		]),
		ThemeRules.rule(ThemeRules.select(TextField.Kind, InputClass, StyleState.Focused), [
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.focusRing)
		])
	];

	/** Private input templates: their consumers copy the style before exposing it. */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final GrowInputStyle:LayoutStyle = makeInputStyle(0.0);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final FieldInputStyle:LayoutStyle = makeInputStyle(64.0);
	/** A slider keeps enough track to drag; its text field gives way first. */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final SliderStyle:LayoutStyle = makeInputStyle(40.0);
	/** A numeric field with an inset unit suffix reserves room for both digits and the unit badge. */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final UnitInputStyle:LayoutStyle = makeInputStyle(88.0);
	/** A compact axis field inside an inline vector row (e.g. Position X/Y or Size W/H/D). */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final InlineAxisInputStyle:LayoutStyle = makeInlineAxisInputStyle();
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final NumericRowStyle:LayoutStyle = makeNumericRowStyle();
	static final UnitTextStyle = TextStyleOverride.paragraph(TextWrap.None);

	static function makeInputStyle(min:Float):LayoutStyle {
		var result = LayoutStyle();
		result.width = LayoutAxis.grow(min);
		return result;
	}

	static function makeInlineAxisInputStyle():LayoutStyle {
		var result = LayoutStyle();
		result.width = LayoutAxis.grow(76.0, 0.0, 1.0, 0.0);
		return result;
	}

	static function makeNumericRowStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		};
		return result;
	}

	/** The properties edited, in order. */
	public final descriptors:Array<Shared<PropertyDescriptor>>;

	/** The editor's box. */
	public final style:LayoutStyle;

	/** Which control edits each kind of value, including the application's own. */
	public final registry:Shared<PropertyEditorRegistry>;

	/** Whether the rows take input. */
	public final enabled:Bool;

	/** Sentinel `labelWidth` that auto-sizes the label column from the widest visible single-line row label. */
	public static inline final AutoLabelWidth:Float = 0.0;
	/** Minimum width used when auto-sizing row labels. */
	public static inline final MinAutoLabelWidth:Float = 72.0;
	/** Maximum width used when auto-sizing row labels. */
	public static inline final MaxAutoLabelWidth:Float = 160.0;

	/** The label column's width, in logical pixels. Values `<= 0` auto-size from the widest visible row label. */
	public final labelWidth:Float;

	/** Whether labels sit above their controls rather than beside them, for narrow panes. */
	public final stackedRows:Bool;

	/** Text that filters the rows by label, and that their labels mark. */
	public final searchQuery:String;

	/** Whether category headings separate the rows. */
	public final showCategories:Bool;

	/**
	 * The rows' drafts, errors and edits in flight, kept by the caller beyond the editor's mount (a `PropertyInspectorController`
	 * keeps one per section); with none, the editor keeps its own while it is mounted.
	 */
	public final editState:Null<Shared<PropertyEditorState>>;

	/** An editor of `descriptors`, one row each. */
	public function new(descriptors:Array<PropertyDescriptor>,
			?style:LayoutStyle,
			?registry:PropertyEditorRegistry,
			enabled:Bool = true,
			labelWidth:Float = 140.0,
			stackedRows:Bool = false,
			searchQuery:String = "",
			showCategories:Bool = true,
			?editState:PropertyEditorState) {
		this.descriptors = descriptors == null ? [] : [for (descriptor in descriptors) Shared(descriptor)];
		var ids:Map<String, Bool> = Map();
		for (descriptor in descriptors ?? []) {
			if (descriptor == null
				|| ids.exists(descriptor.id)) {
				throw Exception("Property descriptor IDs must be unique");
			}
			ids.set(descriptor.id, true);
		}
		this.style = defaultStyle().overriddenBy(style);
		this.registry = Shared(registry ?? PropertyEditorRegistry());
		this.enabled = enabled;
		this.labelWidth = labelWidth;
		this.stackedRows = stackedRows;
		this.searchQuery = searchQuery;
		this.showCategories = showCategories;
		this.editState = editState == null ? null : Shared(editState);
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):PropertyEditorState {
		var state = PropertyEditorState();
		rowsOf(state).take(this);
		return state;
	}

	public function updateState(state:PropertyEditorState):Void
		rowsOf(state).take(this);

	/** The state the rows use: the caller's (`editState`), or the mount's own. */
	inline function rowsOf(own:PropertyEditorState):PropertyEditorState {
		return editState?.value ?? own;
	}

	public function body(context:BuildContext, own:PropertyEditorState):ViewRoot {
		var state = rowsOf(own);
		var children:Array<Keyed> = [];
		var categoryKeys:Map<String, Bool> = Map();
		var singleRows:Array<PropertyDescriptor> = [];
		var index = 0;
		while (index < descriptors.length) {
			var descriptor = descriptors[index].value;
			if (isInlineGroupCandidate(descriptor) && descriptor.inlineGroup != null
				&& !descriptor.inlineGroup.isEmpty()) {
				var groupEnd = inlineGroupEnd(descriptors, index);
				if (groupEnd - index >= 2) {
					index = groupEnd;
					continue;
				}
			}
			singleRows.push(descriptor);
			index++;
		}
		var effectiveLabelWidth = (labelWidth <= 0.0 && !stackedRows)
			? measureLabelWidth(singleRows, context)
			: labelWidth;
		index = 0;
		while (index < descriptors.length) {
			var descriptor = descriptors[index].value;
			var category = descriptor.category;
			if (showCategories && !category.isEmpty() && !categoryKeys.exists(category)) {
				categoryKeys.set(category, true);
				children.push(Keyed("category:" + category, Text(category)));
			}
			var groupName = descriptor.inlineGroup;
			if (groupName != null && !groupName.isEmpty() && isInlineGroupCandidate(descriptor)) {
				var groupEnd = inlineGroupEnd(descriptors, index);
				if (groupEnd - index >= 2) {
					var members:Array<PropertyDescriptor> = [
						for (memberIdx in index...groupEnd) descriptors[memberIdx].value
					];
					children.push(Keyed("group:" + groupName + ":" + descriptor.id,
						PropertyEditorInlineGroup(this, state, groupName, members)));
					index = groupEnd;
					continue;
				}
			}
			// Each build describes the rows with the current options; a row whose inputs are unchanged keeps its body.
			children.push(Keyed("property:" + descriptor.id,
				PropertyEditorRow(this, state, descriptor, effectiveLabelWidth)));
			index++;
		}
		return Column(children, style).build(context);
	}

	static function inlineGroupEnd(list:Array<Shared<PropertyDescriptor>>, start:Int):Int {
		var head = list[start].value;
		var groupName = head.inlineGroup;
		var category = head.category;
		var next = start + 1;
		while (next < list.length) {
			var candidate = list[next].value;
			if (candidate.inlineGroup == groupName && candidate.category == category
				&& isInlineGroupCandidate(candidate)) {
				next++;
			} else {
				break;
			}
		}
		return next;
	}

	static function inlineDescriptorGroupEnd(list:Array<PropertyDescriptor>, start:Int):Int {
		var head = list[start];
		var groupName = head.inlineGroup;
		var category = head.category;
		var next = start + 1;
		while (next < list.length) {
			var candidate = list[next];
			if (candidate.inlineGroup == groupName && candidate.category == category
				&& isInlineGroupCandidate(candidate)) {
				next++;
			} else {
				break;
			}
		}
		return next;
	}

	/**
	 * Measures the widest single-line row label among `descriptors` (skipping inline-grouped vector rows),
	 * clamped to `[MinAutoLabelWidth, MaxAutoLabelWidth]`.
	 */
	@:allow(haxeon.ui.properties)
	static function measureLabelWidth(descriptors:Array<PropertyDescriptor>, context:BuildContext):Float {
		var fonts = context.fonts;
		var textStyle:Null<haxeon.ui.TextStyle> = null;
		var paragraphStyle:Null<haxeon.ui.ParagraphStyle> = null;
		if (fonts != null) {
			var computed = context.resolveStyle(Text.roleTarget(TextRole.Body), null);
			textStyle = computed.textStyle();
			paragraphStyle = computed.paragraphStyle().withWrap(TextWrap.None);
		}
		var maxWidth = 0.0;
		var index = 0;
		while (index < descriptors.length) {
			var descriptor = descriptors[index];
			if (isInlineGroupCandidate(descriptor) && descriptor.inlineGroup != null
				&& !descriptor.inlineGroup.isEmpty()) {
				var groupEnd = inlineDescriptorGroupEnd(descriptors, index);
				if (groupEnd - index >= 2) {
					index = groupEnd;
					continue;
				}
			}
			var label = hasInlineUnit(descriptor) ? descriptor.label : accessibleName(descriptor);
			if (!label.isEmpty()) {
				var measured = if (fonts != null && textStyle != null && paragraphStyle != null) {
					var layout = TextLayout.create(fonts, label, 10000.0, textStyle, paragraphStyle);
					var w = layout.measure().width;
					layout.dispose();
					w;
				} else {
					label.codePointCount() * 7.5;
				};
				if (measured > maxWidth) maxWidth = measured;
			}
			index++;
		}
		if (maxWidth <= 0.0) return MinAutoLabelWidth;
		// Add a small buffer for subpixel rounding and glyph overhang.
		return (maxWidth + 4.0).ceil().clamp(MinAutoLabelWidth, MaxAutoLabelWidth);
	}

	static inline function isInlineGroupCandidate(descriptor:PropertyDescriptor):Bool
		return descriptor.type == PropertyType.Int || descriptor.type == PropertyType.Float;

	/** The row's visible label, which also names its control for assistive technology. */
	public static function accessibleName(descriptor:PropertyDescriptor):String return descriptor.unit
		== null ? descriptor.label : descriptor.label + " (" + descriptor.unit + ")";

	/** Whether a numeric property displays its unit inline beside its input rather than in the left label. */
	@:allow(haxeon.ui.properties)
	static inline function hasInlineUnit(descriptor:PropertyDescriptor):Bool
		return descriptor.unit != null && !descriptor.unit.isEmpty()
			&& (descriptor.type == PropertyType.Int || descriptor.type == PropertyType.Float);

	@:allow(haxeon.ui.properties)
	function editorView(context:BuildContext, state:PropertyEditorState, descriptor:PropertyDescriptor,
			value:PropertyValue):View {
		var editorKey = "editor:" + descriptor.id;
		var writable = enabled && !descriptor.readOnly && state.rowState(descriptor).pending == null;
		if (isMixed(value)) {
			switch (descriptor.type) {
				case PropertyType.Custom(typeId):
					var extension = registry.value.get(typeId);
					return extension == null ? Text("No editor for " + typeId) : extension.build(descriptor, value,
						context, writable, next -> {
							state.applyValue(context, descriptor, next);
						});
				case PropertyType.Bool | PropertyType.Enum:
					return mixedChoice(context, state, descriptor, editorKey, writable);
				default:
					return textField(context, state, descriptor, value, editorKey, writable);
			}
		}
		var result:View;
		switch (descriptor.type) {
			case PropertyType.Bool:
				var checked = false;
				switch (value) {
					case Bool(data):
						checked = data;
					default:
						checked = false;
				}
				var checkbox = Checkbox("", checked, next -> {
					state.applyValue(context, descriptor, PropertyValue.Bool(next));
				}, accessibilityLabel: accessibleName(descriptor), enabled: writable);
				result = checkbox;
			case PropertyType.Enum:
				var selected = descriptor.options.length == 0 ? "" : descriptor.options[0].key;
				if (value is Enum(data)) {
					selected = data;
				}
				var enumOptions:Array<SelectOption<String>> = [];
				for (option in descriptor.options) {
					enumOptions.push(SelectOption<String>(option.key,
						option.label,
						option.key,
						option.enabled));
				}
				var select = Select<String>(enumOptions, selected, next -> {
					state.applyValue(context, descriptor, PropertyValue.Enum(next));
				}, GrowInputStyle, enabled: writable, accessibilityLabel: accessibleName(descriptor));
				result = select;
			case PropertyType.Int | PropertyType.Float:
				result = numericEditor(context, state, descriptor, value, editorKey, writable);
			case PropertyType.Text:
				result = textField(context, state, descriptor, value, editorKey, writable);
			case PropertyType.Custom(typeId):
				var extension = registry.value.get(typeId);
				result = extension == null ? Text("No editor for " + typeId) : extension.build(descriptor, value,
					context, writable, next -> {
						state.applyValue(context, descriptor, next);
					});
		}
		return result;
	}

	function mixedChoice(context:BuildContext, state:PropertyEditorState, descriptor:PropertyDescriptor,
			editorKey:String,
			writable:Bool):View {
		var choices:Array<SelectOption<String>> = [];
		if (descriptor.type == PropertyType.Bool) {
			choices.push(SelectOption<String>("__mixed__", "Mixed", "__mixed__"));
			choices.push(SelectOption<String>("false", "false", "false"));
			choices.push(SelectOption<String>("true", "true", "true"));
		} else {
			choices.push(SelectOption<String>("__mixed__", "Mixed", "__mixed__"));
			for (option in descriptor.options) {
				choices.push(SelectOption<String>(option.key,
					option.label,
					option.key,
					option.enabled));
			}
		}
		var select = Select<String>(choices, "__mixed__", next -> {
			if (next == "__mixed__") return;
			if (descriptor.type == PropertyType.Bool) {
				state.applyValue(context, descriptor,
					PropertyValue.Bool(next == "true"));
			}
			else {
				state.applyValue(context, descriptor, PropertyValue.Enum(next));
			}
		}, enabled: writable, accessibilityLabel: accessibleName(descriptor));
		return select;
	}

	function numericEditor(context:BuildContext,
			state:PropertyEditorState,
			descriptor:PropertyDescriptor,
			value:PropertyValue,
			editorKey:String,
			writable:Bool):View {
		var number:Null<Float> = null;
		switch (value) {
			case PropertyValue.Int(data):
				number = data;
			case PropertyValue.Float(data):
				number = data;
			default:
				number = null;
		}
		if (number == null || descriptor.minimum == null || descriptor.maximum == null) {
			return textField(context,
				state,
				descriptor,
				value,
				editorKey,
				writable);
		}
		var step = descriptor.step ?? (descriptor.type == PropertyType.Int ? 1.0 : 0.01);
		// A finer step would leave a whole number as it is.
		var fineStep:Null<Float> = descriptor.type == PropertyType.Int ? (step / 10.0).round().max(1.0) : null;
		var coalesceKey = "slider:" + descriptor.id;
		var slider = Slider(accessibleName(descriptor), number, descriptor.minimum, descriptor.maximum, step,
			next -> {
				if (descriptor.type == PropertyType.Int) {
					state.applyValue(context, descriptor,
						PropertyValue.Int(next.round().toInt()), coalesceKey);
				}
				else {
					state.applyValue(context, descriptor, PropertyValue.Float(next), coalesceKey);
				}
			}, SliderStyle, enabled: writable, fineStep:);
		return Row([
			Keyed("slider", slider),
			Keyed("text", textField(context, state, descriptor, value, editorKey + ":text", writable))
		],
			NumericRowStyle);
	}

	function textField(context:BuildContext,
			state:PropertyEditorState,
			descriptor:PropertyDescriptor,
			value:PropertyValue,
			editorKey:String,
			writable:Bool):View {
		var unit = descriptor.unit;
		var inlineUnit = hasInlineUnit(descriptor) && unit != null;
		var number:Null<Float> = switch value {
			case PropertyValue.Int(data): data;
			case PropertyValue.Float(data): data;
			default: null;
		};
		var trailingUnit:Null<View> = if (inlineUnit && unit != null) {
			if (writable && number != null) {
				NumericScrubUnit(unit, number, descriptor.type == PropertyType.Int,
					descriptor.step ?? (descriptor.type == PropertyType.Int ? 1.0 : 0.1),
					descriptor.minimum, descriptor.maximum, next -> {
						var coalesceKey = "scrub:" + descriptor.id;
						if (descriptor.type == PropertyType.Int) {
							state.applyValue(context, descriptor, PropertyValue.Int(next.round().toInt()), coalesceKey);
						} else {
							var clean = (next * 10000.0).round() / 10000.0;
							state.applyValue(context, descriptor, PropertyValue.Float(clean), coalesceKey);
						}
					});
			} else {
				Text(unit, null, context.theme.tokens.textSecondary, UnitTextStyle, TextRole.Caption);
			}
		} else {
			null;
		};
		return TextField(state.draftOrValue(descriptor, value), next -> state.setDraft(descriptor, next),
			inlineUnit ? UnitInputStyle : FieldInputStyle, accessibleName(descriptor),
			placeholder: isMixed(value) ? "Mixed" : null,
			enabled: writable,
			classes: [InputClass],
			onSubmit: next -> state.commitText(context, descriptor, next),
			trailing: trailingUnit);
	}

	@:allow(haxeon.ui.properties)
	function inlineAxisField(context:BuildContext,
			state:PropertyEditorState,
			descriptor:PropertyDescriptor,
			value:PropertyValue,
			showTrailingUnit:Bool):View {
		var writable = enabled && !descriptor.readOnly && state.rowState(descriptor).pending == null;
		var axis = descriptor.inlineAxis ?? descriptor.label;
		var tokens = context.theme.tokens;
		var axisColor = axisTextColor(axis, tokens);
		var pipColor = axisPipColor(axis, tokens);
		var number:Null<Float> = switch value {
			case PropertyValue.Int(data): data;
			case PropertyValue.Float(data): data;
			default: null;
		};
		var leadingView:View = if (writable && number != null) {
			NumericScrubUnit(axis, number, descriptor.type == PropertyType.Int,
				descriptor.step ?? (descriptor.type == PropertyType.Int ? 1.0 : 0.1),
				descriptor.minimum, descriptor.maximum, next -> {
					var coalesceKey = "scrub:" + descriptor.id;
					if (descriptor.type == PropertyType.Int) {
						state.applyValue(context, descriptor, PropertyValue.Int(next.round().toInt()), coalesceKey);
					} else {
						var clean = (next * 10000.0).round() / 10000.0;
						state.applyValue(context, descriptor, PropertyValue.Float(clean), coalesceKey);
					}
				}, axisColor, pipColor);
		} else {
			axisChipContent(axis, axisColor, pipColor);
		};
		var unit = descriptor.unit;
		var trailingView:Null<View> = (showTrailingUnit && unit != null && !unit.isEmpty())
			? Text(unit, null, tokens.textSecondary, UnitTextStyle, TextRole.Caption) : null;
		return TextField(state.draftOrValue(descriptor, value), next -> state.setDraft(descriptor, next),
			InlineAxisInputStyle, accessibleName(descriptor),
			placeholder: isMixed(value) ? "Mixed" : null,
			enabled: writable,
			classes: [InputClass],
			onSubmit: next -> state.commitText(context, descriptor, next),
			leading: leadingView,
			trailing: trailingView);
	}

	@:allow(haxeon.ui.properties)
	static function axisChipContent(label:String, textColor:Color, pipColor:Null<Color>):View {
		var labelView = Text(label, null, textColor, UnitTextStyle, TextRole.Caption);
		if (pipColor == null) return labelView;
		return Row([
			Keyed("pip", Box(LayoutAxis.fixed(3.0), LayoutAxis.fixed(13.0), pipColor, 1.5)),
			Keyed("axis", labelView)
		], LayoutStyle {
			childGap = 4.0,
			childAlignY = LayoutAlignmentY.Center
		});
	}

	static function axisTextColor(axis:String, tokens:ThemeTokens):Color {
		return switch axis.toUpperCase() {
			case "X" | "W" | "R": tokens.danger;
			case "Y" | "H" | "G": tokens.success;
			case "Z" | "D" | "B": tokens.isDark ? tokens.info : tokens.accent;
			default: tokens.textSecondary;
		};
	}

	static function axisPipColor(axis:String, tokens:ThemeTokens):Color {
		return switch axis.toUpperCase() {
			case "X" | "W" | "R": tokens.axisX;
			case "Y" | "H" | "G": tokens.axisY;
			case "Z" | "D" | "B": tokens.axisZ;
			default: tokens.borderStrong;
		};
	}

	static function isMixed(value:PropertyValue):Bool {
		var result = false;
		switch (value) {
			case Mixed:
				result = true;
			default:
				result = false;
		}
		return result;
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.TopToBottom,
			childGap = 6.0
		};
		return result;
	}
}

private class NumericScrubState {
	public var active:Bool = false;
	public var dragging:Bool = false;
	public var pointerId:Int = -1;
	public var startX:Float = 0.0;
	public var startValue:Float = 0.0;
	public var lastApplied:Float = 0.0;

	public function new() {}
}

/**
 * Inset unit suffix inside a numeric `TextField` that doubles as a horizontal drag-scrub handle
 * (Shift = 0.1x fine, Ctrl = 10x coarse).
 */
private struct NumericScrubUnit implements Stateful<NumericScrubState> implements Equatable {
	static final Kind = StyleType("numeric-scrub-unit");
	static final UnitTextStyle = TextStyleOverride.paragraph(TextWrap.None);

	public final onScrub:haxeon.ui.core.Handler<(Float) -> Void>;
	public final labelColor:Null<Color>;
	public final pipColor:Null<Color>;

	public function new(public final unit:String, public final value:Float, public final integer:Bool,
			public final step:Float, public final minimum:Null<Float>, public final maximum:Null<Float>,
			escaping onScrub:(Float) -> Void, ?labelColor:Color, ?pipColor:Color) {
		this.onScrub = haxeon.ui.core.Handler(onScrub);
		this.labelColor = labelColor;
		this.pipColor = pipColor;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):NumericScrubState return NumericScrubState();

	public function updateState(state:NumericScrubState):Void {}

	public function body(context:BuildContext, state:NumericScrubState):ViewRoot {
		var label = PropertyEditor.axisChipContent(unit, labelColor ?? context.theme.tokens.textSecondary, pipColor);
		var modifier = RootModifier();
		modifier.hitTestSelf = true;
		modifier.on(UiEventKind.PointerDown, event -> {
			if (event.button != 0) return;
			state.active = true;
			state.dragging = false;
			state.pointerId = event.pointerId;
			state.startX = event.x;
			state.startValue = value;
			state.lastApplied = value;
			event.capturePointer();
			event.preventDefault();
			event.stopPropagation();
		});
		modifier.on(UiEventKind.PointerMove, event -> {
			if (!state.active || event.pointerId != state.pointerId) return;
			var dx = event.x - state.startX;
			if (!state.dragging && dx.abs() < 3.0) return;
			state.dragging = true;
			var scale = event.modifiers.contains(UiModifier.Shift) ? 0.1
				: (event.modifiers.contains(UiModifier.Control) ? 10.0 : 1.0);
			var inc = integer ? (step * scale).round().max(1.0) : step * scale;
			var steps = (dx / 4.0).round();
			var next = state.startValue + steps * inc;
			if (minimum != null && next < minimum) next = minimum;
			if (maximum != null && next > maximum) next = maximum;
			if (integer) next = next.round();
			if (next != state.lastApplied) {
				state.lastApplied = next;
				onScrub.call(next);
			}
			event.preventDefault();
			event.stopPropagation();
		});
		var finish = (event:UiEvent) -> {
			if (!state.active || event.pointerId != state.pointerId) return;
			state.active = false;
			state.dragging = false;
			state.pointerId = -1;
			event.releasePointer();
			event.stopPropagation();
		};
		modifier.on(UiEventKind.PointerUp, finish);
		modifier.on(UiEventKind.PointerCancel, finish);
		return context.build(label, modifier);
	}
}

/**
 * Compact multi-axis row for consecutive numeric descriptors sharing an `inlineGroup` (e.g. Position X/Y or Size W/H/D).
 */
private struct PropertyEditorInlineGroup implements Component implements Equatable {
	public static final Kind = StyleType("property-editor-inline-group");

	@:processWide("a template, only ever read: whoever shows it copies it")
	static final GroupStyle:LayoutStyle = makeGroupStyle();
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final HeaderStyle:LayoutStyle = makeHeaderStyle();
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final AxesRowStyle:LayoutStyle = makeAxesRowStyle();
	static final UnitTextStyle = TextStyleOverride.paragraph(TextWrap.None);

	static function makeGroupStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.TopToBottom,
			childGap = 4.0
		};
		return result;
	}

	static function makeHeaderStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childDistribution = LayoutDistribution.SpaceBetween,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		};
		return result;
	}

	static function makeAxesRowStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		};
		result.wrapMode = LayoutWrapMode.Wrap;
		result.rowGap = 4.0;
		return result;
	}

	public function new(final owner:PropertyEditor, final state:PropertyEditorState,
			final groupLabel:String, final members:Array<PropertyDescriptor>) {}

	public function kind():StyleType return Kind;

	public function equals(other:PropertyEditorInlineGroup):Bool {
		if (state != other.state || groupLabel != other.groupLabel || members.length != other.members.length
			|| owner.registry != other.owner.registry || owner.enabled != other.owner.enabled
			|| owner.stackedRows != other.owner.stackedRows || owner.searchQuery != other.owner.searchQuery) {
			return false;
		}
		for (i in 0...members.length) {
			if (members[i] != other.members[i]) return false;
		}
		return true;
	}

	public function body(context:BuildContext):ViewRoot {
		var values = [for (descriptor in members) descriptor.readValue()];
		var sharedUnit:Null<String> = members[0].unit;
		if (sharedUnit != null && sharedUnit.isEmpty()) sharedUnit = null;
		if (sharedUnit != null) {
			for (descriptor in members) {
				if (descriptor.unit != sharedUnit) {
					sharedUnit = null;
					break;
				}
			}
		}
		var tokens = context.theme.tokens;
		var headerChildren:Array<Keyed> = [
			Keyed("label", haxeon.ui.widgets.text.HighlightedText(groupLabel, owner.searchQuery))
		];
		if (sharedUnit != null) {
			headerChildren.push(Keyed("unit",
				Text(sharedUnit, null, tokens.textSecondary, UnitTextStyle, TextRole.Caption)));
		}
		var axisViews:Array<Keyed> = [];
		var errors:Array<Keyed> = [];
		for (i in 0...members.length) {
			var descriptor = members[i];
			axisViews.push(Keyed(descriptor.id,
				owner.inlineAxisField(context, state, descriptor, values[i], sharedUnit == null)));
			var error = state.errorFor(descriptor.id);
			if (error != null) {
				errors.push(Keyed("error:" + descriptor.id,
					Text(descriptor.label + ": " + error, LayoutStyle {width = LayoutAxis.grow()}, tokens.danger,
					null, TextRole.Caption)));
			}
		}
		var rows:Array<Keyed> = [
			Keyed("header", Row(headerChildren, HeaderStyle)),
			Keyed("axes", Row(axisViews, AxesRowStyle))
		];
		for (error in errors) rows.push(error);
		return Column(rows, GroupStyle).build(context);
	}
}

/**
 * One property's row, as a component: its inputs are the editor options it lays out with, and its body depends on the
 * property's value and on the error and pending edit of its row state.
 */
private struct PropertyEditorRow implements Component implements Equatable {
	/** The kind of component it is, "property-editor-row". */
	public static final Kind = StyleType("property-editor-row");

	public function new(final owner:PropertyEditor, final state:PropertyEditorState,
			final descriptor:PropertyDescriptor, final labelWidth:Float) {}

	public function kind():StyleType
		return Kind;

	/**
	 * Whether `other` describes the same PropertyEditorRow. Hand-written: a row reads only some of its editor's inputs,
	 * so the editor's other fields, such as its other descriptors, do not build it again.
	 */
	public function equals(other:PropertyEditorRow):Bool {
		return state == other.state && descriptor == other.descriptor && owner.registry == other.owner.registry
			&& owner.enabled == other.owner.enabled && labelWidth == other.labelWidth
			&& owner.stackedRows == other.owner.stackedRows && owner.searchQuery == other.owner.searchQuery;
	}

	public function body(context:BuildContext):ViewRoot {
		var value = descriptor.readValue();
		return PropertyEditorRowContent(owner, state, descriptor, value, labelWidth).buildWithId(context,
			context.rootId("property-row-root"));
	}

}

/** Builds one property row's nodes for its row component: a builder, not a description. */
private class PropertyEditorRowContent {
	static final RootKey:Key = Key("row");
	/** The least width of a control beside its label: a slider and its text field. Narrower, it goes below the label. */
	static inline final MinControlWidth:Float = 110.0;
	/** Row and detail constructors copy these private templates; text views only read the detail template. */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final RowCenter:LayoutStyle = makeRow(false, false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final RowStart:LayoutStyle = makeRow(false, true);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ColumnCenter:LayoutStyle = makeRow(true, false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ColumnStart:LayoutStyle = makeRow(true, true);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ControlCenter:LayoutStyle = makeControl(MinControlWidth, false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ControlUnitCenter:LayoutStyle = makeControl(136.0, false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ControlStart:LayoutStyle = makeControl(MinControlWidth, true);
	/** A checkbox needs no more than its own width, so it stays beside its label. */
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final ControlCompact:LayoutStyle = makeControl(0.0, false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final DetailTextStyle:LayoutStyle = makeDetail(false);
	@:processWide("a template, only ever read: whoever shows it copies it")
	static final DetailColumnStyle:LayoutStyle = makeDetail(true);

	static function makeRow(stacked:Bool, custom:Bool):LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = stacked ? LayoutDirection.TopToBottom : LayoutDirection.LeftToRight,
			childAlignY = custom ? LayoutAlignmentY.Start : LayoutAlignmentY.Center,
			childGap = 8.0
		};
		if (!stacked) {
			result.wrapMode = LayoutWrapMode.Wrap;
			result.rowGap = 4.0;
		}
		return result;
	}

	/** The box of a row's control and its trailing actions, which wraps below the label as one. */
	static function makeControl(minimum:Float, custom:Bool):LayoutStyle {
		var result = LayoutStyle {
		// From a zero basis, only the minimum decides whether it fits beside the label, not how long its value is.
		width = LayoutAxis.grow(minimum, 0.0, 1.0, 0.0),
			height = LayoutAxis.fit(),
			childAlignY = custom ? LayoutAlignmentY.Start : LayoutAlignmentY.Center,
			childGap = 8.0};
		return result;
	}

	static function makeDetail(column:Bool):LayoutStyle {
		var result = LayoutStyle();
		result.width = LayoutAxis.grow();
		if (column) {
			result.height = LayoutAxis.fit();
			result.childGap = 2.0;
		}
		return result;
	}

	public function new(final owner:PropertyEditor, final state:PropertyEditorState,
			final descriptor:PropertyDescriptor,
			final value:PropertyValue,
			final resolvedLabelWidth:Float) {}

	function buildRoot(context:BuildContext, id:Null<NodeId>, children:Array<Keyed>,
			style:LayoutStyle):RenderNode {
		return context.withSlot(RootKey, () -> {
			var rootId = id ?? context.id("column");
			var node = context.styled(rootId, LayoutVisualKind.Box,
				StyleIdentity(Column.Kind, "row"), style);
			var computed = node.computedStyle;
			for (child in children) node.add(context.withStyleParent(computed, () -> child.build(context)));
			return node;
		});
	}

	public function buildWithId(context:BuildContext, id:Null<NodeId>):RenderNode {
		var observed = context.buildProbe != null;
		var started = observed ? PlatformClock.now() : 0.0;
		var labelStyle = state.labelStyle(resolvedLabelWidth, owner.stackedRows);
		var custom = switch descriptor.type {
			case Custom(_):
				true;
			default:
				false;
		};
		var rowStyle = owner.stackedRows
			? (custom ? ColumnStart : ColumnCenter) : (custom ? RowStart : RowCenter);
		var displayLabel = PropertyEditor.hasInlineUnit(descriptor)
			? descriptor.label : PropertyEditor.accessibleName(descriptor);
		var label = Keyed("label",
			haxeon.ui.widgets.text.HighlightedText(displayLabel,
			owner.searchQuery,
			labelStyle));
		var controls:Array<Keyed> = [Keyed("value", owner.editorView(context, state, descriptor, value))];
		var isModified = descriptor.modified;
		var modified = isModified != null ? isModified() : descriptor.defaultValue != null
			&& !owner.registry.value.same(value,
			descriptor.defaultValue);
		if (descriptor.modified != null && modified) {
			controls.push(Keyed("modified",
				Box(LayoutAxis.fixed(6.0), LayoutAxis.fixed(6.0), context.theme.tokens.accent, 3.0)));
		}
		if (descriptor.defaultValue != null && !descriptor.readOnly && modified) {
			var reset = IconButton(IconName.Reset,
				"Reset " + descriptor.label + " to default",
				() -> state.resetValue(context, descriptor),
				null,
				owner.enabled && state.rowState(descriptor).pending == null);
			controls.push(Keyed("reset", reset));
		}
		var children:Array<Keyed> = [label];
		if (owner.stackedRows) {
			for (control in controls) children.push(control);
		}
		else {
			var controlStyle = custom ? ControlStart
				: descriptor.type == PropertyType.Bool ? ControlCompact
				: PropertyEditor.hasInlineUnit(descriptor) ? ControlUnitCenter : ControlCenter;
			children.push(Keyed("control", Row(controls, controlStyle)));
		}
		var error = state.errorFor(descriptor.id);
		var hasSearch = !owner.searchQuery.trim().isEmpty();
		var desc = descriptor.description;
		var showDescription = desc != null && !desc.isEmpty()
			&& (hasSearch || !descriptor.quietDescription);
		if (error == null && !showDescription
			&& !descriptor.restartRequired && !hasSearch) {
			var result = buildRoot(context, id, children, rowStyle);
			if (observed) context.reportBuild("property:" + descriptor.id, 0.0, PlatformClock.now() - started, result);
			return result;
		}
		var row:View = owner.stackedRows ? Column(children, rowStyle) : Row(children,
			rowStyle);
		var errorStyle = DetailTextStyle;
		var details:Array<Keyed> = [Keyed("field", row)];
		if (showDescription && desc != null) {
			details.push(Keyed("description",
				haxeon.ui.widgets.text.HighlightedText(desc,
				owner.searchQuery,
				errorStyle,
				context.theme.tokens.textSecondary,
				TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter),
				haxeon.ui.theme.TextRole.Caption)));
		}
		if (hasSearch) {
			details.push(Keyed("path",
				haxeon.ui.widgets.text.HighlightedText(descriptor.id,
				owner.searchQuery,
				errorStyle,
				context.theme.tokens.textSecondary,
				null,
				haxeon.ui.theme.TextRole.Caption)));
		}
		if (descriptor.restartRequired) {
			details.push(Keyed("restart",
				Text("Requires restart", errorStyle)));
		}
		if (error != null) details.push(Keyed("message", Text(error, errorStyle)));
		var result = buildRoot(context, id, details, DetailColumnStyle);
		if (observed) context.reportBuild("property:" + descriptor.id, 0.0, PlatformClock.now() - started, result);
		return result;
	}
}

/**
 * A property editor's state while it is mounted: each row's draft, error and edit in flight, by descriptor id, kept while
 * the editor describes that property.
 */
class PropertyEditorState {
	/** The label's share of a row's spare room against its control's 1. */
	static inline final LabelGrowWeight:Float = 0.001;

	final rows:Map<String, PropertyRowState> = Map();
	var registry:PropertyEditorRegistry = PropertyEditorRegistry();
	var enabled:Bool = true;
	var labelStyleCache:Null<LayoutStyle> = null;
	var labelStyleWidth:Float = 0.0;
	var labelStyleStacked:Bool = false;

	internal function new() {}

	/** Takes the editor's registry and input switch, and drops the rows of properties it no longer describes. */
	internal function take(editor:PropertyEditor):Void {
		registry = editor.registry.value;
		enabled = editor.enabled;
		var described:Map<String, Bool> = Map();
		for (descriptor in editor.descriptors) described.set(descriptor.value.id, true);
		for (id in [for (id in rows.keys()) id]) {
			if (!described.exists(id)) rows.remove(id);
		}
	}

	/**
	 * Applies `next` to `descriptor` through the document or its external transaction owner, as the row's control does,
	 * and reports whether it was applied; an edit still pending reports false.
	 */
	public function applyValue(context:BuildContext,
			descriptor:PropertyDescriptor,
			next:PropertyValue,
			?coalesceKey:String):Bool {
		if (!enabled || context == null || descriptor == null) return false;
		var row = rowState(descriptor);
		if (row.pending != null) return false;
		var commandContext = context.commandContext ?? CommandContext();
		var result = PropertyBinding(descriptor, commandContext, registry).apply(next, coalesceKey);
		switch result {
			case Pending(edit):
				row.pending = edit;
				edit.onComplete(done -> {
					if (row.pending != edit) return;
					row.pending = null;
					finish(row, done);
				});
				return false;
			default:
				return finish(row, result);
		}
	}

	/** The current validation or edit error of the property `id`, or null. */
	public function errorFor(id:String):Null<String> {
		var row = rows.get(id);
		return row?.error;
	}

	static function finish(row:PropertyRowState, result:PropertyEditResult):Bool {
		switch result {
			case Rejected(message):
				row.error = message;
			case Applied | Unchanged:
				row.draft = null;
				row.error = null;
			case Pending(_):
				throw Exception("Expected a completed edit");
		}
		return switch result {
			case Applied:
				true;
			default:
				false;
		};
	}

	/** Sets the property back to its default, through the document like an edit. */
	internal function resetValue(context:BuildContext, descriptor:PropertyDescriptor):Void {
		var row = rowState(descriptor);
		if (!enabled || descriptor.readOnly || row.pending != null) return;
		var reset = descriptor.reset;
		if (reset == null) {
			var fallback = descriptor.defaultValue;
			if (fallback != null) applyValue(context, descriptor, fallback);
			return;
		}
		reset();
		row.draft = null;
		row.error = null;
	}

	internal function setDraft(descriptor:PropertyDescriptor, value:String):Void
		rowState(descriptor).draft = value ?? "";

	internal function draftOrValue(descriptor:PropertyDescriptor, value:PropertyValue):String {
		var draft = rowState(descriptor).draft;
		return draft ?? registry.editableText(value);
	}

	internal function commitText(context:BuildContext, descriptor:PropertyDescriptor, text:String):Void {
		var parsed = registry.parse(descriptor.type, text);
		if (parsed == null) {
			rowState(descriptor).error = "Value is not valid";
			return;
		}
		applyValue(context, descriptor, parsed);
	}

	internal function rowState(descriptor:PropertyDescriptor):PropertyRowState {
		var row = rows.get(descriptor.id);
		if (row != null) return row;
		var made = PropertyRowState();
		rows.set(descriptor.id, made);
		return made;
	}

	/**
	 * The label column's style, which the rows' text views read and never change. Beside its control the label keeps
	 * `labelWidth`, as its weight leaves the control practically all the spare room; alone on its line, once the control
	 * wraps below it, it takes the whole row.
	 */
	internal function labelStyle(labelWidth:Float, stacked:Bool):LayoutStyle {
		var cached = labelStyleCache;
		if (cached != null && labelStyleStacked == stacked && labelStyleWidth == labelWidth) return cached;
		var made = LayoutStyle();
		made.width = stacked ? LayoutAxis.grow() : LayoutAxis.grow(labelWidth, 0.0, LabelGrowWeight, labelWidth);
		labelStyleCache = made;
		labelStyleWidth = labelWidth;
		labelStyleStacked = stacked;
		return made;
	}
}

/**
 * One row's edit state. The draft is what the user typed, which the row's field already shows, so no row depends on it;
 * a row shows the error and whether an edit is in flight.
 */
internal class PropertyRowState implements Observable {
	@:unobservable public var draft:Null<String> = null;
	public var error:Null<String> = null;
	public var pending:Null<PropertyPendingEdit> = null;

	public function new() {}
}
