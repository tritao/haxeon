package haxeon.ui.properties;

import haxeon.ui.Length;
import haxeon.ui.style.StyleType;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyValue;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Structured editor for `JsonValue` payloads. Nested lists expose individual items; each action
 * stages a new value, leaving the one it started from unchanged. Apply submits the entire value as one transaction.
 * Domain validation, model mutation and undo history remain application-owned.
 */
class StructuredPropertyEditor implements PropertyEditorExtension {
	/** The kind of component it is, "structured-property-editor". */
	public static final Kind = StyleType("structured-property-editor");

	/** Optional host chooser; selected paths join the staged list until Apply. */
	public var chooseItems:Null < (@:escaping Array<String>->Void) -> Void >;
	/** Keep drafts when an inspector is rebuilt or changes category. */
	public var retainDrafts:Bool = false;

	/** Called when a staged draft changes. */
	public var onDraftChanged:Null<() -> Void>;
	final retainedDrafts:Map<String, StructuredPropertyDrafts> = Map();

	/** Whether any staged edit has not been applied. */
	public function hasDrafts():Bool {
		for (draft in retainedDrafts) {
			if (draft.dirty) return true;
		}
		return false;
	}

	/** Drops every staged edit. */
	public function discardDrafts():Void {
		retainedDrafts.clear();
		if (onDraftChanged != null) onDraftChanged();
	}
	internal function new(final id:String, final vector:Bool = false, final record:Bool = false) {}
	public function typeId():String return id;
	public function same(a:Dynamic, b:Dynamic):Bool {
		var first = json(a), second = json(b);
		return first != null && second != null ? jsonEquals(first, second) : a == b;
	}

	static function jsonEquals(first:JsonValue, second:JsonValue):Bool {
		return switch ([first, second]) {
			case [Null, Null]: true;
			case [Bool(a), Bool(b)]: a == b;
			case [Integer(a), Integer(b)]: a == b;
			case [Number(a), Number(b)]: a == b;
			case [Integer(a), Number(b)]: a.toFloat() == b;
			case [Number(a), Integer(b)]: a == b.toFloat();
			case [Text(a), Text(b)]: a == b;
			case [List(a), List(b)]:
				if (a.length != b.length) return false;
				for (index in 0...a.length) {
					if (!jsonEquals(a[index], b[index])) return false;
				}
				true;
			case [Object(a), Object(b)]:
				if (a.length != b.length) return false;
				for (index in 0...a.length) {
					var fa = a.fieldAt(index), fb = b.fieldAt(index);
					if (fa.name != fb.name || !jsonEquals(fa.value, fb.value)) return false;
				}
				true;
			default: false;
		};
	}
	public function display(value:Dynamic):String {
		var tree = json(value);
		return tree != null ? Json.print(tree) : '$value';
	}
	public function editableText(value:Dynamic):String return display(value);
	public function parse(text:String):Null<Dynamic> {
		return switch Json.parse(text) {
			case Ok(value) if (validRoot(value)): value;
			case _: null;
		}
	}
	public function validate(context:CommandContext, descriptor:PropertyDescriptor, value:Dynamic):Null<String> {
		var root = json(value);
		if (root == null || !validRoot(root)) return record ? "A record is required" : "A list is required";
		if (vector) {
			for (item in root.asList() ?? []) {
				var number = item.asNumber();
				if (number == null) return "Vector components must be numbers";
				if (descriptor.minimum != null && number < descriptor.minimum) return "Component is below the minimum";
				if (descriptor.maximum != null && number > descriptor.maximum) return "Component is above the maximum";
			}
		}
		return null;
	}
	/** The payload as a JSON tree, or null when it is not one. */
	static function isAllDigits(text:String):Bool {
		if (text.isEmpty()) return false;
		for (cp in text.codePoints()) {
			if (cp < 48 || cp > 57) return false;
		}
		return true;
	}

	static function json(value:Dynamic):Null<JsonValue> return value is JsonValue ? value : null;
	function validRoot(value:JsonValue):Bool return record ? value.asObject() != null : value.asList() != null;
	static function style():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 4};
		return result;
	}
	public function build(descriptor:PropertyDescriptor,
			value:PropertyValue,
			context:BuildContext,
			enabled:Bool,
			escaping apply:(PropertyValue) -> Void):View
		return StructuredValueEditor(this, descriptor, value, enabled, apply);

	/** The editor's controls for `value`, with the drafts staged in `state`'s mount or kept by this editor. */
	@:allow(haxeon.ui.properties.StructuredValueEditor)
	function describe(state:StructuredValueEditorState,
			descriptor:PropertyDescriptor,
			value:PropertyValue,
			enabled:Bool,
			escaping apply:(PropertyValue) -> Void):View {
		var committed:JsonValue = switch value {
			case Custom(_, data) if (data is JsonValue): data;
			default: JsonValue.List([]);
		};
		var base = Json.print(committed), root = committed;
		var _ = state.version;
		var found = retainDrafts ? retainedDrafts.get(descriptor.id) : state.drafts;
		if (found != null && found.base != base) {
			found.reset(base, committed);
		}
		// Revert's closure replaces `local`, so it is declared non-null rather than null-checked.
		var local:StructuredPropertyDrafts = found ?? StructuredPropertyDrafts(base, committed);
		if (retainDrafts) retainedDrafts.set(descriptor.id, local);
		else state.drafts = local;
		var drafts = local.drafts;
		if (!vector) root = local.current;
		/** The value with every draft in place, or null when a draft is not JSON or its item is gone. */
		function candidate():Null<JsonValue> {
			var result:Null<JsonValue> = vector ? committed : local.current;
			for (draft in drafts) {
				if (result == null) return null;
				var previous = at(result, draft.path);
				var next = if (previous != null
					&& previous.asText() != null) JsonValue.Text(draft.text) else switch Json.parse(draft.text) {
						case Ok(parsed): parsed;
						case Err(_): return null;
					}
				result = put(result, draft.path, next);
			}
			return result;
		}
		function invalid():Void apply(Custom(id, "Invalid structured value"));
		function changed():Void {
			var next = candidate();
			local.dirty = next == null || Json.print(next) != base;
			state.changed();
			if (onDraftChanged != null) onDraftChanged();
		}
		function commit():Void {
			var next = candidate();
			if (next == null) {
				invalid();
				return;
			}
			apply(Custom(id, next));
			var saved = descriptor.readValue();
			if (switch saved {
				case Custom(_, data):
					same(data, next);
				default:
					false;
			}) {
				local.dirty = false;
				if (retainDrafts) retainedDrafts.remove(descriptor.id);
				state.changed();
			}
			if (onDraftChanged != null) onDraftChanged();
		}
		function stage(copy:JsonValue):Void {
			if (vector) {
				apply(Custom(id, copy));
			}
			else {
				local.current = copy;
				drafts.clear();
				changed();
			}
		}
		/** Stages `edit` of the current candidate, or reports an invalid value when it has none. */
		function stageEdit(edit:(JsonValue) -> Null<JsonValue>):Void {
			var copy = candidate(), next = copy == null ? null : edit(copy);
			if (next == null) invalid();
			else stage(next);
		}
		function send(path:Array<String>, next:JsonValue):Void
			stageEdit(copy -> put(copy, path, next));
		function editList(path:Array<String>, edit:(Array<JsonValue>) -> Void):Void
			stageEdit(copy -> {
				var list = at(copy, path), items = list?.asList();
				if (items == null) return null;
				var edited = items.copy();
				edit(edited);
				return put(copy, path, JsonValue.List(edited));
			});
		function leaf(path:Array<String>,
				item:JsonValue,
				compact:Bool = false,
				component:Null<String> = null,
				inlineField:Bool = false):View {
			var address = addressOf(path), draftKey = address;
			var label = component == null ? descriptor.label + " " + ((vector
				&& path.length == 1) ? (Int.parse(path[0]).unwrapOr(4) < 4 ? [
					"X",
					"Y",
					"Z",
					"W"
				][Int.parse(path[0]).unwrap()] : '${path[0]}')
				: "item " + path.join(".")) : descriptor.label + (path.length == 1 ? "" : " item " + path.slice(0,
				path.length - 1).join(".")) + " " + component;
			switch item {
				case Bool(checked):
					return Checkbox(label, checked, next -> send(path, JsonValue.Bool(next)),
						enabled:);
				default:
			}
			var initial = switch item {
				case Text(text): text;
				case other: Json.print(other);
			}
			var field = TextField(drafts.exists(draftKey) ? drafts.get(draftKey).text : initial, text -> {
				drafts.set(draftKey, StructuredDraft(path, text));
				changed();
			}, compact ? LayoutStyle() : style(), label, enabled:, onSubmit: text -> {
				drafts.set(draftKey, StructuredDraft(path, text));
				commit();
			});
			if (inlineField) return field;
			var displayLabel = compact && component != null ? component : label;
			if (!compact
				&& path.length > 0 && !isAllDigits(path[path.length - 1])) {
				displayLabel = path[path.length - 1];
			}
			return Column([
				Keyed("label", Text(displayLabel)),
				Keyed("input", field)
			],
				style());
		}
		function tree(path:Array<String>, item:JsonValue, structure:Null<PropertyStructure>):View {
			if (path.length >= 8) return leaf(path, item);
			if (structure != null) {
				if (structure is Record(fields)) {
					if (item.asObject() == null) return leaf(path, item);
					var children:Array<Keyed> = [];
					for (field in fields) {
						var fieldPath = path.concat([field.name]);
						var label = descriptor.label + " item " + fieldPath.join(".");
						switch field.structure {
							case Value(_):
							default:
								children.push(Keyed("label:" + field.name, Text(field.name)));
						}
						var fieldValue = item.field(field.name);
						if (fieldValue != null) {
							children.push(Keyed("field:" + field.name,
								tree(fieldPath, fieldValue, field.structure)));
							if (field.optional) {
								var remove = Button("Remove " + field.name,
									onClick: () -> stageEdit(copy -> without(copy, path, field.name)),
									enabled:,
									accessibilityLabel: label + " Remove");

								children.push(Keyed("remove:" + field.name, remove));
							}
						} else {
							var add = Button("Add " + field.name,
								onClick: () -> send(fieldPath, field.initialValue()),
								enabled:,
								accessibilityLabel: label + " Add");

							children.push(Keyed("add:" + field.name, add));
						}
					}
					return Column(children, style());
				}
			}
			var items = item.asList();
			if (items == null) return leaf(path, item);
			var itemStructure:Null<PropertyStructure> = null;
			var minimumLength:Null<Int> = null, maximumLength:Null<Int> = null;
			var itemLabel = "Item";
			if (structure != null) {
				switch structure {
					case Vector(components):
						if (components <= 0 || items.length != components) return Text("Invalid vector dimensions");
						var columns:Array<Keyed> = [];
						for (index in 0...components) {
							var label = index < 4 ? ["X", "Y", "Z", "W"][index] : '$index';
							columns.push(Keyed("component:" + index,
								leaf(path.concat(['$index']), items[index], true, label)));
						}
						return Row(columns, style());
					case List(child, minimum, maximum, label):
						itemStructure = child;
						minimumLength = minimum;
						maximumLength = maximum;
						itemLabel = label == null || label.isEmpty() ? "Item" : label;
					default:
				}
			}
			var children:Array<Keyed> = [];
			for (index in 0...items.length) {
				var childPath = path.concat(['$index']);
				var simple = !vector && switch items[index] {
					case Text(_) | Integer(_) | Number(_): true;
					default: false;
				}
				var row:Array<Keyed> = [];
				if (simple) {
					var numberStyle = LayoutStyle();
					numberStyle.width = LayoutAxis.fixed(24);
					row.push(Keyed("number", Text((index + 1) + ".", numberStyle)));
					row.push(Keyed("value",
						leaf(childPath, items[index], false, itemLabel + " " + (index + 1), true)));
				} else {
					if (structure != null && !vector) {
						var start = itemLabel.startIndex();
						var rest = itemLabel.isEmpty() ? start : itemLabel.indexAfter(start);
						var heading = itemLabel.slice(start, rest).toUpperCase() + itemLabel.slice(rest);
						children.push(Keyed("heading:" + index, Text(heading + " " + (index + 1))));
					}
					children.push(Keyed("item:" + index, tree(childPath, items[index], itemStructure)));
				}
				if (!vector) {
					var actions:Array<Keyed> = [];
					function action(label:String,
							suffix:String,
							icon:haxeon.ui.icons.IconName,
							escaping edit:(Array<JsonValue>) -> Void,
							available:Bool):Void {
						var buttonStyle = LayoutStyle {
							width = LayoutAxis.fixed(28),
							height = LayoutAxis.fixed(28),
							padding = haxeon.ui.Insets(4, 4, 4, 4)
						};
						var button = Button("",
							buttonStyle,
							() -> editList(path, edit),
							enabled: enabled && available,
							leadingIcon: icon,
							iconSize: Length.rem(0.875),
							accessibilityLabel: descriptor.label + " item " + childPath.join(".") + " " + label);

						(simple ? row : actions).push(Keyed(suffix, button));
					}
					action("Up", "up", haxeon.ui.icons.IconName.ArrowUp, copy -> {
						var previous = copy[index - 1];
						copy[index - 1] = copy[index];
						copy[index] = previous;
					}, index > 0);
					action("Remove", "remove", haxeon.ui.icons.IconName.Trash, copy -> {
						copy.splice(index, 1);
					}, minimumLength == null || items.length > minimumLength);
					if (!simple) children.push(Keyed("actions:" + index, Row(actions, style())));
				}
				if (simple) {
					var rowStyle = style();
					rowStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
					children.push(Keyed("item:" + index, Row(row, rowStyle)));
				}
			}
			if (!vector) {
				var add = Button("Add " + itemLabel.toLowerCase(), onClick: () -> editList(path, copy -> {
					// Duplicate the last item; typed empty lists start from presentation metadata.
					copy.push(copy.length == 0 ? initial(itemStructure) : copy[copy.length - 1]);
				}),
					enabled: enabled && (maximumLength == null || items.length < maximumLength),
					accessibilityLabel: descriptor.label + (path.length == 0 ? "" : " item " + path.join("."))
					+ " Add item");
				children.push(Keyed("add", add));
			}
			return Column(children, style());
		}
		var children:Array<Keyed> = [];
		if (!vector) {
			if (local.dirty) children.push(Keyed("unsaved", Text("Unsaved changes")));
			var applyButton = Button("Apply",
				onClick: commit,
				enabled: enabled && local.dirty,
				accessibilityLabel: "Apply " + descriptor.label);
			var revert = Button("Revert", onClick: () -> {
				local.reset(base, committed);
				state.changed();
				if (onDraftChanged != null) onDraftChanged();
			}, enabled: enabled && local.dirty,
				accessibilityLabel: record ? "Revert record draft" : "Revert list draft");
			children.push(Keyed("draft-actions",
				Row([
					Keyed("apply", applyButton),
					Keyed("revert", revert)
				], style())));
		}
		children.push(Keyed("items", tree(Array<String>(), root, descriptor.structure)));
		var choose = chooseItems;
		if (!vector && choose != null) {
			var browse = Button("Choose files…", onClick: () -> choose(paths -> {
				if (paths.length == 0) return;
				editList([], copy -> for (path in paths) copy.push(JsonValue.Text(path)));
			}), enabled:);
			children.push(Keyed("choose-files", browse));
		}
		return Column(children, style());
	}
	static function initial(structure:Null<PropertyStructure>):JsonValue {
		if (structure == null) return JsonValue.Null;
		return switch structure {
			case Value(type):
				switch type {
					case Bool: JsonValue.Bool(false);
					case Int, Float: JsonValue.Integer(0);
					case Text: JsonValue.Text("");
					default: JsonValue.Null;
				};
			case Vector(components):
				JsonValue.List([for (_ in 0...components) JsonValue.Integer(0)]);
			case List(items, minimum, _, _):
				JsonValue.List([for (_ in 0...(minimum ?? 0)) initial(items)]);
			case Record(fields):
				JsonValue.Object(JsonObject.of([
					for (field in fields) if (!field.optional) JsonField(field.name, field.initialValue())
				]));
		};
	}

	/** A key naming `path` that no other path shares. */
	static function addressOf(path:Array<String>):String
		return Json.print(JsonValue.List([for (part in path) JsonValue.Text(part)]));

	/** The value at `path` inside `value`, or null when there is none. */
	static function at(value:JsonValue, path:Array<String>):Null<JsonValue> {
		var current:Null<JsonValue> = value;
		for (part in path) {
			if (current == null) return null;
			current = switch current {
				case List(_): current.at(Int.parse(part).unwrapOr(-1));
				case Object(fields): fields.field(part);
				default: null;
			}
		}
		return current;
	}

	/**
		`value` with the item at `path` (from `depth` on) replaced by `next`, or a record field added; null when `path`
		does not lead to an item or a record field.
	 **/
	static function put(value:JsonValue, path:Array<String>, next:JsonValue, depth:Int = 0):Null<JsonValue> {
		if (depth == path.length) return next;
		var part = path[depth];
		switch value {
			case List(items):
				var index = Int.parse(part).unwrapOr(-1);
				if (index < 0 || index >= items.length) return null;
				var child = put(items[index], path, next, depth + 1);
				if (child == null) return null;
				var copy = items.copy();
				copy[index] = child;
				return JsonValue.List(copy);
			case Object(fields):
				var existing = fields.field(part);
				var child = existing == null ? depth + 1 == path.length ? next : null : put(existing, path, next,
					depth + 1);
				if (child == null) return null;
				var copy = [for (field in fields) field.name == part ? JsonField(part, child) : field];
				if (existing == null) copy.push(JsonField(part, child));
				return JsonValue.Object(JsonObject.of(copy));
			default:
				return null;
		}
	}

	/** `value` with the field `name` of the record at `path` left out, or null when there is no record there. */
	static function without(value:JsonValue, path:Array<String>, name:String):Null<JsonValue> {
		var record = at(value, path), fields = record?.asObject();
		return fields == null ? null : put(value, path,
			JsonValue.Object(JsonObject.of([for (field in fields) if (field.name != name) field])));
	}
}

/** A staged edit: the text typed for the item at `path`. */
private class StructuredDraft {

	public function new(public final path:Array<String>, public final text:String) {}
}

/** A structured value's controls, as a component whose mount keeps the drafts staged in them. */
internal struct StructuredValueEditor implements Stateful<StructuredValueEditorState> implements Equatable {
	/** The kind of component it is, "structured-value-editor". */
	public static final Kind = StyleType("structured-value-editor");

	final editor:Shared<StructuredPropertyEditor>;
	final descriptor:Shared<PropertyDescriptor>;
	final apply:Handler<(PropertyValue) -> Void>;

	public function new(editor:StructuredPropertyEditor, descriptor:PropertyDescriptor,
			final value:PropertyValue,
			final enabled:Bool, escaping apply:(PropertyValue) -> Void) {
		this.editor = Shared(editor);
		this.descriptor = Shared(descriptor);
		this.apply = Handler(apply);
	}

	/**
	 * Whether `other` describes the same editor. Hand-written: its value is the editor's own payload, which only the editor
	 * can compare (`StructuredPropertyEditor.same`), not `PropertyValue`.
	 */
	public function equals(other:StructuredValueEditor):Bool {
		var same = switch ([value, other.value]) {
			case [Custom(typeA, a), Custom(typeB, b)]: typeA == typeB && editor.value.same(a, b);
			case [first, second]: PropertyValue.same(first, second);
		};
		return same && editor == other.editor && descriptor == other.descriptor && enabled == other.enabled
			&& apply == other.apply;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):StructuredValueEditorState
		return StructuredValueEditorState();

	public function body(context:BuildContext, state:StructuredValueEditorState):ViewRoot
		return editor.value.describe(state, descriptor.value, value, enabled, next -> apply.call(next)).build(context);
}

/**
 * A structured value editor's mount: the drafts it stages, unless its editor keeps them (`retainDrafts`), and a count of
 * the changes to them, which its body reads since the drafts change in place.
 */
internal class StructuredValueEditorState implements Observable {
	public private(set) var version:Int = 0;
	@:unobservable public var drafts:Null<StructuredPropertyDrafts> = null;

	public function new() {}

	public function changed():Void
		version++;
}

internal class StructuredPropertyDrafts {
	public var dirty:Bool = false;
	public final drafts:Map<String, StructuredDraft> = Map();
	public function new(public var base:String, public var current:JsonValue) {}
	public function reset(base:String, current:JsonValue):Void {
		this.base = base;
		this.current = current;
		dirty = false;
		drafts.clear();
	}
}

/** Staged list controls share recursive structured-value editing. */
class ListPropertyEditor extends StructuredPropertyEditor {
	/** The custom property type id it edits. */
	public static inline final TYPE = "ui.list";

	/** A list editor for `TYPE` values. */
	public function new() {
		super(TYPE);
	}
}

/** A staged named-field object editor sharing the list transaction/draft owner. */
class RecordPropertyEditor extends StructuredPropertyEditor {
	/** The custom property type id it edits. */
	public static inline final TYPE = "ui.record";

	/** A record editor for `TYPE` values. */
	public function new() {
		super(TYPE, false, true);
	}
}

/** Fixed component controls for numeric vectors; dimensions remain schema-owned. */
class NumericVectorPropertyEditor extends StructuredPropertyEditor {
	/** The custom property type id it edits. */
	public static inline final TYPE = "ui.numeric-vector";

	/** A vector editor for `TYPE` values. */
	public function new() {
		super(TYPE, true);
	}
}
