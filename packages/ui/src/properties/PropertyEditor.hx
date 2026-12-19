package haxeon.ui.properties;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Component;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.NodeId;
import haxeon.ui.icons.IconName;
import haxeon.ui.properties.PropertyBinding;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyValue;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.Insets;

/** Descriptor-driven inspector that routes edits through the active document. */
struct PropertyEditor implements Stateful<PropertyEditorState> implements Equatable {
	/** The kind of component it is, "property-editor". */
	public static final Kind = new StyleType("property-editor");

	/** The class of a property's text field. */
	public static final InputClass = new StyleClass("property-input");

	/** The theme's rules for the inputs, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(TextField.Kind, InputClass), [
			StyleValue.height(LayoutAxis.fixed(32.0)),
			StyleValue.padding(new Insets(8.0, 5.0, 8.0, 5.0)),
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
	static final GrowInputStyle:LayoutStyle = makeInputStyle(0.0);
	static final FieldInputStyle:LayoutStyle = makeInputStyle(64.0);
	static final NumericRowStyle:LayoutStyle = makeNumericRowStyle();

	static function makeInputStyle(min:Float):LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.grow(min);
		return result;
	}

	static function makeNumericRowStyle():LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		};
		return result;
	}


	/** The properties edited, in order. */
	public final descriptors:Array<PropertyDescriptor>;

	/** The editor's box. */
	public final style:LayoutStyle;

	/** Which control edits each kind of value, including the application's own. */
	public final registry:PropertyEditorRegistry;

	/** Whether the rows take input. */
	public final enabled:Bool;

	/** The label column's width, in logical pixels. */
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
	public final editState:Null<PropertyEditorState>;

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
		this.descriptors = descriptors == null ? [] : descriptors.copy();
		var ids:Map<String, Bool> = new Map();
		for (descriptor in this.descriptors) {
			if (descriptor == null
				|| ids.exists(descriptor.id)) throw new Exception("Property descriptor IDs must be unique");
			ids.set(descriptor.id, true);
		}
		this.style = defaultStyle().overriddenBy(style);
		this.registry = registry == null ? new PropertyEditorRegistry() : registry;
		this.enabled = enabled;
		this.labelWidth = labelWidth;
		this.stackedRows = stackedRows;
		this.searchQuery = searchQuery;
		this.showCategories = showCategories;
		this.editState = editState;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same PropertyEditor. */
	public function equals(other:PropertyEditor):Bool {
		if (registry != other.registry || enabled != other.enabled || labelWidth != other.labelWidth
			|| stackedRows != other.stackedRows || searchQuery != other.searchQuery
			|| showCategories != other.showCategories || editState != other.editState
			|| descriptors.length != other.descriptors.length
			|| std.Diff.mask(style, other.style) != 0) return false;
		for (index in 0...descriptors.length) if (descriptors[index] != other.descriptors[index]) return false;
		return true;
	}

	public function createState(context:BuildContext):PropertyEditorState {
		var state = new PropertyEditorState();
		rowsOf(state).take(this);
		return state;
	}

	public function updateState(state:PropertyEditorState):Void
		rowsOf(state).take(this);

	/** The state the rows use: the caller's (`editState`), or the mount's own. */
	inline function rowsOf(own:PropertyEditorState):PropertyEditorState {
		var given = editState;
		return given != null ? given : own;
	}

	public function body(context:BuildContext, own:PropertyEditorState):ViewRoot {
		var state = rowsOf(own);
		var children:Array<Keyed> = [];
		var categoryKeys:Map<String, Bool> = new Map();
		for (descriptor in descriptors) {
			var category = descriptor.category;
			if (showCategories && !category.isEmpty() && !categoryKeys.exists(category)) {
				categoryKeys.set(category, true);
				children.push(new Keyed("category:" + category, new Text(category)));
			}
			// Each build describes the rows with the current options; a row whose inputs are unchanged keeps its body.
			children.push(new Keyed("property:" + descriptor.id, new PropertyEditorRow(this, state, descriptor)));
		}
		return new Column(children, style).build(context);
	}

	/** The row's visible label, which also names its control for assistive technology. */
	public static function accessibleName(descriptor:PropertyDescriptor):String return descriptor.unit
		== null ? descriptor.label : descriptor.label + " (" + descriptor.unit + ")";

	@:allow(haxeon.ui.properties)
	function editorView(context:BuildContext, state:PropertyEditorState, descriptor:PropertyDescriptor,
			value:PropertyValue):View {
		var editorKey = "editor:" + descriptor.id;
		var writable = enabled && !descriptor.readOnly && state.rowState(descriptor).pending == null;
		if (isMixed(value)) {
			switch (descriptor.type) {
				case PropertyType.Custom(typeId):
					var extension = registry.get(typeId);
					return extension == null ? new Text("No editor for " + typeId) : extension.build(descriptor, value,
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
				var checkbox = new Checkbox("", checked, next -> {
					state.applyValue(context, descriptor, PropertyValue.Bool(next));
				}, accessibilityLabel: accessibleName(descriptor), enabled: writable);
				result = checkbox;
			case PropertyType.Enum:
				var selected = descriptor.options.length == 0 ? "" : descriptor.options[0].key;
				switch (value) {
					case Enum(data):
						selected = data;
					default:
						selected = selected;
				}
				var enumOptions:Array<SelectOption<String>> = [];
				for (option in descriptor.options) enumOptions.push(new SelectOption<String>(option.key,
					option.label,
					option.key,
					option.enabled));
				var select = new Select<String>(enumOptions, selected, next -> {
					state.applyValue(context, descriptor, PropertyValue.Enum(next));
				}, GrowInputStyle, enabled: writable, accessibilityLabel: accessibleName(descriptor));
				result = select;
			case PropertyType.Int | PropertyType.Float:
				result = numericEditor(context, state, descriptor, value, editorKey, writable);
			case PropertyType.Text:
				result = textField(context, state, descriptor, value, editorKey, writable);
			case PropertyType.Custom(typeId):
				var extension = registry.get(typeId);
				result = extension == null ? new Text("No editor for " + typeId) : extension.build(descriptor, value,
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
			choices.push(new SelectOption<String>("__mixed__", "Mixed", "__mixed__"));
			choices.push(new SelectOption<String>("false", "false", "false"));
			choices.push(new SelectOption<String>("true", "true", "true"));
		} else {
			choices.push(new SelectOption<String>("__mixed__", "Mixed", "__mixed__"));
			for (option in descriptor.options) choices.push(new SelectOption<String>(option.key,
				option.label,
				option.key,
				option.enabled));
		}
		var select = new Select<String>(choices, "__mixed__", next -> {
			if (next == "__mixed__") return;
			if (descriptor.type == PropertyType.Bool) state.applyValue(context, descriptor,
				PropertyValue.Bool(next == "true"));
			else state.applyValue(context, descriptor, PropertyValue.Enum(next));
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
		if (number == null || descriptor.minimum == null || descriptor.maximum == null) return textField(context,
			state,
			descriptor,
			value,
			editorKey,
			writable);
		var step = descriptor.step == null ? (descriptor.type == PropertyType.Int ? 1.0 : 0.01) : descriptor.step;
		var coalesceKey = "slider:" + descriptor.id;
		var slider = new Slider(accessibleName(descriptor), number, descriptor.minimum, descriptor.maximum, step,
			next -> {
				if (descriptor.type == PropertyType.Int) state.applyValue(context, descriptor,
					PropertyValue.Int(next.round().toInt()), coalesceKey);
				else state.applyValue(context, descriptor, PropertyValue.Float(next), coalesceKey);
			}, GrowInputStyle, enabled: writable);
		return new Row([
			new Keyed("slider", slider),
			new Keyed("text", textField(context, state, descriptor, value, editorKey + ":text", writable))
		],
			NumericRowStyle);
	}

	function textField(context:BuildContext,
			state:PropertyEditorState,
			descriptor:PropertyDescriptor,
			value:PropertyValue,
			editorKey:String,
			writable:Bool):View {
		return new TextField(state.draftOrValue(descriptor, value), next -> state.setDraft(descriptor, next),
			FieldInputStyle, accessibleName(descriptor), placeholder: isMixed(value) ? "Mixed" : null,
			enabled: writable,
			classes: [InputClass], onSubmit: next -> state.commitText(context, descriptor, next));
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
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.TopToBottom,
			childGap = 6.0
		};
		return result;
	}
}

/**
 * One property's row, as a component: its inputs are the editor options it lays out with, and its body depends on the
 * property's value and on the error and pending edit of its row state.
 */
private struct PropertyEditorRow implements Component implements Equatable {
	/** The kind of component it is, "property-editor-row". */
	public static final Kind = new StyleType("property-editor-row");

	final owner:PropertyEditor;
	final state:PropertyEditorState;
	final descriptor:PropertyDescriptor;

	public function new(owner:PropertyEditor, state:PropertyEditorState, descriptor:PropertyDescriptor) {
		this.owner = owner;
		this.state = state;
		this.descriptor = descriptor;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same PropertyEditorRow. */
	public function equals(other:PropertyEditorRow):Bool {
		return state == other.state && descriptor == other.descriptor && owner.registry == other.owner.registry
			&& owner.enabled == other.owner.enabled && owner.labelWidth == other.owner.labelWidth
			&& owner.stackedRows == other.owner.stackedRows && owner.searchQuery == other.owner.searchQuery;
	}

	public function body(context:BuildContext):ViewRoot {
		var value = descriptor.readValue();
		return new PropertyEditorRowContent(owner, state, descriptor, value).buildWithId(context,
			context.rootId("property-row-root"));
	}

}

private class PropertyEditorRowContent implements View {
	static final RootKey:Key = new Key("row");
	/** Row and detail constructors copy these private templates; text views only read the detail template. */
	static final RowCenter:LayoutStyle = makeRow(false, false);
	static final RowStart:LayoutStyle = makeRow(false, true);
	static final ColumnCenter:LayoutStyle = makeRow(true, false);
	static final ColumnStart:LayoutStyle = makeRow(true, true);
	static final DetailTextStyle:LayoutStyle = makeDetail(false);
	static final DetailColumnStyle:LayoutStyle = makeDetail(true);

	static function makeRow(stacked:Bool, custom:Bool):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = stacked ? LayoutDirection.TopToBottom : LayoutDirection.LeftToRight,
			childAlignY = custom ? LayoutAlignmentY.Start : LayoutAlignmentY.Center,
			childGap = 8.0
		};
		return result;
	}

	static function makeDetail(column:Bool):LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.grow();
		if (column) {
			result.height = LayoutAxis.fit();
			result.childGap = 2.0;
		}
		return result;
	}

	final owner:PropertyEditor;
	final state:PropertyEditorState;
	final descriptor:PropertyDescriptor;
	final value:PropertyValue;

	public function new(owner:PropertyEditor, state:PropertyEditorState, descriptor:PropertyDescriptor,
			value:PropertyValue) {
		this.owner = owner;
		this.state = state;
		this.descriptor = descriptor;
		this.value = value;
	}

	public function build(context:BuildContext):ViewRoot return buildWithId(context, null);

	function buildRoot(context:BuildContext, id:Null<NodeId>, children:Array<Keyed>,
			style:LayoutStyle):RenderNode {
		return context.withSlot(RootKey, () -> {
			var rootId = id == null ? context.id("column") : id;
			var node = context.styled(rootId, LayoutVisualKind.Box,
				new StyleIdentity(Column.Kind, "row"), style);
			var computed = node.computedStyle;
			for (child in children) node.add(context.withStyleParent(computed, () -> child.build(context)));
			return node;
		});
	}

	public function buildWithId(context:BuildContext, id:Null<NodeId>):RenderNode {
		var observed = context.buildProbe != null;
		var started = observed ? PlatformClock.now() : 0.0;
		var labelStyle = state.labelStyle(owner.labelWidth, owner.stackedRows);
		var custom = switch descriptor.type {
			case Custom(_):
				true;
			default:
				false;
		};
		var rowStyle = owner.stackedRows
			? (custom ? ColumnStart : ColumnCenter) : (custom ? RowStart : RowCenter);
		var children:Array<Keyed> = [
			new Keyed("label",
				new haxeon.ui.widgets.text.HighlightedText(PropertyEditor.accessibleName(descriptor),
				owner.searchQuery,
				labelStyle)),
			new Keyed("value", owner.editorView(context, state, descriptor, value))
		];
		var isModified = descriptor.modified;
		var modified = isModified != null ? isModified() : descriptor.defaultValue != null
			&& !owner.registry.same(value,
			descriptor.defaultValue);
		if (descriptor.modified != null && modified) children.push(new Keyed("modified", new Text("Modified")));
		if (descriptor.defaultValue != null && !descriptor.readOnly && modified) {
			var reset = new IconButton(IconName.Reset,
				"Reset " + descriptor.label + " to default",
				() -> state.resetValue(context, descriptor),
				null,
				owner.enabled && state.rowState(descriptor).pending == null);
			children.push(new Keyed("reset", reset));
		}
		var error = state.errorFor(descriptor.id);
		if (error == null && descriptor.description == null
			&& !descriptor.restartRequired && owner.searchQuery.trim().isEmpty()) {
			var result = buildRoot(context, id, children, rowStyle);
			if (observed) context.reportBuild("property:" + descriptor.id, 0.0, PlatformClock.now() - started, result);
			return result;
		}
		var row:View = owner.stackedRows ? new Column(children, rowStyle) : new Row(children,
			rowStyle);
		var errorStyle = DetailTextStyle;
		var details:Array<Keyed> = [new Keyed("field", row)];
		if (descriptor.description != null
			&& !descriptor.description.isEmpty()) details.push(new Keyed("description",
			new haxeon.ui.widgets.text.HighlightedText(descriptor.description,
			owner.searchQuery,
			errorStyle,
			context.theme.tokens.textSecondary,
			haxeon.ui.core.TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter),
			haxeon.ui.theme.TextRole.Caption)));
		if (!owner.searchQuery.trim().isEmpty()) details.push(new Keyed("path",
			new haxeon.ui.widgets.text.HighlightedText(descriptor.id,
			owner.searchQuery,
			errorStyle,
			context.theme.tokens.textSecondary,
			null,
			haxeon.ui.theme.TextRole.Caption)));
		if (descriptor.restartRequired) details.push(new Keyed("restart",
			new Text("Requires restart", errorStyle)));
		if (error != null) details.push(new Keyed("message", new Text(error, errorStyle)));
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
	final rows:Map<String, PropertyRowState> = new Map();
	var registry:PropertyEditorRegistry = new PropertyEditorRegistry();
	var enabled:Bool = true;
	var labelStyleCache:Null<LayoutStyle> = null;
	var labelStyleWidth:Float = 0.0;
	var labelStyleStacked:Bool = false;

	internal function new() {}

	/** Takes the editor's registry and input switch, and drops the rows of properties it no longer describes. */
	internal function take(editor:PropertyEditor):Void {
		registry = editor.registry;
		enabled = editor.enabled;
		var described:Map<String, Bool> = new Map();
		for (descriptor in editor.descriptors) described.set(descriptor.id, true);
		for (id in [for (id in rows.keys()) id]) if (!described.exists(id)) rows.remove(id);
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
		var commandContext = context.commandContext == null ? new CommandContext() : context.commandContext;
		var result = new PropertyBinding(descriptor, commandContext, registry).apply(next, coalesceKey);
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
		return row == null ? null : row.error;
	}

	static function finish(row:PropertyRowState, result:PropertyEditResult):Bool {
		switch result {
			case Rejected(message):
				row.error = message;
			case Applied | Unchanged:
				row.draft = null;
				row.error = null;
			case Pending(_):
				throw new Exception("Expected a completed edit");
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
		rowState(descriptor).draft = value == null ? "" : value;

	internal function draftOrValue(descriptor:PropertyDescriptor, value:PropertyValue):String {
		var draft = rowState(descriptor).draft;
		return draft != null ? draft : registry.editableText(value);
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
		var made = new PropertyRowState();
		rows.set(descriptor.id, made);
		return made;
	}

	/** The label column's style, which the rows' text views read and never change. */
	internal function labelStyle(labelWidth:Float, stacked:Bool):LayoutStyle {
		var cached = labelStyleCache;
		if (cached != null && labelStyleStacked == stacked && labelStyleWidth == labelWidth) return cached;
		var made = new LayoutStyle();
		made.width = stacked ? LayoutAxis.grow() : LayoutAxis.fixed(labelWidth);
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
