import haxeon.ui.core.*;
import std.json.Json;
import haxeon.ui.editing.EditorDocument;
import haxeon.ui.properties.*;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.LayoutFrame;
import haxeon.ui.FontCollection;

/** The JSON value `text` holds. */
function json(text:String):std.json.JsonValue
	return Json.parse(text).unwrap();

@:access(haxeon.ui.core.ViewRoot)
class PropertyTests {
	static function check(value:Bool, message:String):Void {
		if (!value) throw message;
	}
	static function rejected(result:PropertyEditResult):Bool return switch result {
		case Rejected(_): true;
		default: false;
	};
	public static function checkAsynchronousBindingAndHistory():Void {
		var value = 1;
		var writes = 0;
		var submissions = 0;
		var ticket = new PropertyPendingEdit();
		var options = new PropertyDescriptorOptions {minimum = 0, maximum = 10, commit = (_, next, _) -> {
			submissions++;
			return Pending(ticket);
		}
		};
		var descriptor = new PropertyDescriptor("size", "Size", PropertyType.Int,
			() -> PropertyValue.Int(value), (_, _) -> {
				writes++;
			}, options);
		var document = new EditorDocument("external");
		var commands = new CommandContext(document);
		var events:Array<String> = [];
		commands.onPropertyEdit = event -> events.push(cast event.result);
		var binding = new PropertyBinding(descriptor, commands);
		check(rejected(binding.apply(PropertyValue.Int(11))) && submissions == 0, "Validation precedes submission");
		check((switch binding.apply(PropertyValue.Int(1)) {
			case Unchanged: true;
			default: false;
		}) && submissions == 0, "Equality precedes submission");
		events.truncate(0);
		var result = binding.apply(PropertyValue.Int(2));
		check(switch result {
			case Pending(edit): edit == ticket;
			default: false;
		}, "Submission is pending");
		check(value == 1 && writes == 0 && document.history.undoCount == 0,
			"External transaction does not mutate UI history");
		ticket.resolve(Rejected("Evaluation failed"));
		check(events.length == 2 && events[1] == "Rejected(Evaluation failed)", "Observer sees eventual failure");
		var late = 0;
		ticket.onComplete(_ -> {
			late++;
		});
		check(late == 1, "Late subscription receives completion");
		var twice = false;
		try ticket.resolve(Applied) catch (_:Exception) twice = true;
		check(twice, "Completion is one-shot");
		var before = value;
		var sync = new PropertyDescriptor("sync", "Sync", PropertyType.Int, () -> PropertyValue.Int(value),
			(_, next) -> {
				switch next {
					case Int(number): value = number;
					default:
				}
			});
		check(new PropertyBinding(sync, commands).apply(PropertyValue.Int(7)).isApplied(),
			"Synchronous editing still applies");
		check(document.history.undoCount == 1 && document.undo() && value == before && document.redo() && value == 7,
			"Synchronous undo and redo remain intact");
		var vector = new NumericVectorPropertyEditor();
		var list = new ListPropertyEditor();
		var registry = new PropertyEditorRegistry([vector, list]);
		var vectorDescriptor = new PropertyDescriptor("vector", "Vector",
			PropertyType.Custom(NumericVectorPropertyEditor.TYPE),
			() -> Custom(NumericVectorPropertyEditor.TYPE, json("[1.0,2.0]")), (_, _) -> {}, options);
		var valid = registry.parse(vectorDescriptor.type, "[2,3]");
		check(valid != null && registry.validate(commands, vectorDescriptor, valid) == null,
			"Vector JSON import and validation");
		check(registry.validate(commands, vectorDescriptor,
			Custom(NumericVectorPropertyEditor.TYPE, json("[20.0,2.0]")))
			!= null, "Component bounds validated");
		check(registry.parse(PropertyType.Custom(ListPropertyEditor.TYPE), "[[[0,0],[4,0],[4,3]]]") != null,
			"Nested lists import without domain dependencies");
		check(registry.parse(PropertyType.Custom(ListPropertyEditor.TYPE), "{}") == null,
			"List import rejects objects");
	}
	/** An editor row blocks a second submission while an edit is pending, and shows the owner's rejection. */
	public static function checkPendingEditorRows():Void {
		var value = 1, submissions = 0;
		var ticket = new PropertyPendingEdit();
		var options = new PropertyDescriptorOptions {minimum = 0, maximum = 10, commit = (_, next, _) -> {
			submissions++;
			return Pending(ticket);
		}
		};
		var descriptor = new PropertyDescriptor("size", "Size", PropertyType.Int,
			() -> PropertyValue.Int(value), (_, _) -> {}, options);
		var document = new EditorDocument("external");
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		defer ui.dispose();
		ui.buildContext.setCommandContext(new CommandContext(document));
		var root = ui.submit(new PropertyEditor([descriptor]), new LayoutFrame(320.0, 120.0));
		var editor:Null<PropertyEditorState> = ui.mountState(root.id, PropertyEditorState);
		if (editor == null) throw new Exception("A property editor keeps its rows in its mount");
		var context = ui.buildContext;
		check(!editor.applyValue(context, descriptor, PropertyValue.Int(3)), "Pending is not reported as applied");
		var count = submissions;
		editor.applyValue(context, descriptor, PropertyValue.Int(4));
		check(submissions == count, "Duplicate row submission is blocked until acknowledgment");
		ticket.resolve(Rejected("Rejected"));
		check(editor.errorFor(descriptor.id) == "Rejected" && value == 1,
			"Rejection reaches the row without changing model");
		ticket = new PropertyPendingEdit();
		editor.applyValue(context, descriptor, PropertyValue.Int(4));
		value = 4;
		ticket.resolve(Applied);
		check(editor.errorFor(descriptor.id) == null && document.history.undoCount == 0,
			"Acceptance updates row without second undo stack");
	}

	public static function checkRecordControls():Void {
		var editor = new RecordPropertyEditor(), options = new PropertyDescriptorOptions();
		options.structure = Record([
			new PropertyRecordField("enabled", Value(Bool)),
			new PropertyRecordField("nested", Record([new PropertyRecordField("flag", Value(Bool))])),
			new PropertyRecordField("extra", Value(Bool), true, json("false"))
		]);
		var original = json('{"enabled":true,"nested":{"flag":true}}');
		var current = original, submissions = 0, reject = true;
		var descriptor = new PropertyDescriptor("settings", "Settings", Custom(RecordPropertyEditor.TYPE),
			() -> Custom(RecordPropertyEditor.TYPE, current), (_, _) -> {}, options);
		var context = new BuildContext(new StateStore());
		function action(label:String, enabled:Bool = true):Void {
			context.beginFrame();
			var root = editor.build(descriptor, Custom(RecordPropertyEditor.TYPE, current), context,
				enabled, next -> {
					submissions++;
					if (!reject) {
						switch next {
							case Custom(_, data): current = cast data;
							default:
						}
					}
				}).build(context).node();
			var labelled:Null<RenderNode> = null;
			root.walk(node -> {
				if (node.semantics != null && node.semantics.label == label) labelled = node;
			});
			var target = labelled;
			if (target == null) throw new Exception("Record action exists: " + label);
			var dispatcher = new EventDispatcher(new FocusManager());
			dispatcher.setRoot(root);
			dispatcher.targetEvent(UiEventKind.Activate, target.id);
		}
		action("Settings item extra Add");
		action("Settings item enabled");
		action("Settings item nested.flag");
		check(Json.print(current) == Json.print(original) && submissions == 0,
			"Record changes stage without submitting");
		action("Apply Settings");
		check(submissions == 1 && Json.print(current) == Json.print(original), "Rejected record remains uncommitted");
		reject = false;
		action("Apply Settings");
		check(submissions == 2 && Json.print(current) == '{"enabled":false,"nested":{"flag":false},"extra":false}',
			"Rejected record draft retains related nested changes for one retry");
		check(Json.print(original) == '{"enabled":true,"nested":{"flag":true}}', "Original nested record is unchanged");
		action("Settings item extra Remove");
		action("Apply Settings");
		check(current.field("extra") == null, "Optional record presence can be removed");
		action("Settings item extra Add");
		action("Revert record draft");
		action("Apply Settings");
		check(current.field("extra") == null, "Revert restores absent optional field");
		action("Settings item extra Add", false);
		action("Apply Settings");
		check(current.field("extra") == null, "Disabled record controls cannot stage edits");
		check(editor.parse("[]") == null && editor.parse("{}") != null, "Record root type is enforced");
	}

	public static function checkStructuredControls():Void {
		var list = new ListPropertyEditor();
		list.retainDrafts = true;
		var original = json("[true,false,true]");
		var current = original;
		var descriptor = new PropertyDescriptor("items", "Items", PropertyType.Custom(ListPropertyEditor.TYPE),
			() -> Custom(ListPropertyEditor.TYPE, current), (_, _) -> {});
		var context = new BuildContext(new StateStore());
		function action(label:String, enabled:Bool = true, ?expectedEnabled:Bool):Void {
			context.beginFrame();
			var view = list.build(descriptor, Custom(ListPropertyEditor.TYPE, current), context, enabled,
				next -> {
					switch next {
						case Custom(_, value): current = cast value;
						default: throw new Exception("Wrong custom value");
					}
				});
			var root = view.build(context).node();
			var labelled:Null<RenderNode> = null;
			root.walk(node -> {
				if (node.semantics != null && node.semantics.label == label) labelled = node;
			});
			var control = labelled;
			if (control == null) throw new Exception("Structured action has an accessible label: " + label);
			var dispatcher = new EventDispatcher(new FocusManager());
			dispatcher.setRoot(root);
			if (expectedEnabled != null) {
				check(control.enabled == expectedEnabled,
					"Draft action enabled state: " + label);
			}
			dispatcher.targetEvent(UiEventKind.Activate, control.id);
		}
		action("Apply Items", true, false);
		action("Revert list draft", true, false);
		action("Items Add item");
		check(Json.print(current) == "[true,false,true]", "List changes are staged before application");
		check(list.hasDrafts(), "Staged edits report unsaved changes");
		context = new BuildContext(new StateStore());
		action("Apply Items", true, true);
		check(Json.print(current) == "[true,false,true,true]" && Json.print(original) == "[true,false,true]",
			"Add produces a new candidate");
		check(!list.hasDrafts(), "Successful Apply clears unsaved changes after rebuilding the inspector");
		action("Items item 2 Remove");
		action("Apply Items");
		check(Json.print(current) == "[true,false,true]", "Remove addresses the selected item");
		action("Items item 1 Up");
		action("Apply Items");
		check(Json.print(current) == "[false,true,true]", "Reorder moves the selected item");
		action("Items Add item");
		check(list.hasDrafts(), "Adding another item is unsaved");
		list.discardDrafts();
		check(!list.hasDrafts(), "Discard clears pending list changes");
		action("Items Add item", false);
		check(Json.print(current) == "[false,true,true]", "Disabled controls cannot submit");
		var options = new PropertyDescriptorOptions();
		options.structure = PropertyStructure.List(PropertyStructure.Value(PropertyType.Bool), 3, 3, "toggle");
		descriptor = new PropertyDescriptor("items", "Items", PropertyType.Custom(ListPropertyEditor.TYPE),
			() -> Custom(ListPropertyEditor.TYPE, current), (_, _) -> {}, options);
		action("Items Add item");
		action("Items item 0 Remove");
		action("Apply Items");
		check(Json.print(current) == "[false,true,true]",
			"Typed list cardinality disables invalid add/remove actions");

	}

	public static function checkInlineVectorGroups():Void {
		var x = 1.0;
		var y = 2.0;
		var z = 3.0;
		function axis(id:String, label:String, tag:String, read:() -> Float, write:(Float) -> Void):PropertyDescriptor {
			var opts = new PropertyDescriptorOptions();
			opts.category = "Transform";
			opts.unit = "m";
			opts.step = 0.1;
			opts.inlineGroup = "Position";
			opts.inlineAxis = tag;
			return new PropertyDescriptor(id, label, PropertyType.Float, () -> PropertyValue.Float(read()),
				(_, value) -> switch value {
					case Float(v): write(v);
					case Int(v): write(v);
					default:
				}, opts);
		}
		var descriptors = [
			axis("pos-x", "Position X", "X", () -> x, v -> x = v),
			axis("pos-y", "Position Y", "Y", () -> y, v -> y = v),
			axis("pos-z", "Position Z", "Z", () -> z, v -> z = v)
		];
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		defer ui.dispose();
		var root = ui.submit(new PropertyEditor(descriptors, showCategories: false), new LayoutFrame(320.0, 120.0));
		var fields:Array<RenderNode> = [];
		var hasGroupHeader = false;
		root.walk(node -> {
			if (node.text == "Position") hasGroupHeader = true;
			if (node.semantics != null && node.semantics.role == AccessibilityRole.TextField
				&& node.semantics.label != null) {
				fields.push(node);
			}
		});
		check(hasGroupHeader, "Inline vector group renders its shared group header");
		check(fields.length == 3 && fields[0].semantics?.label == "Position X (m)"
			&& fields[1].semantics?.label == "Position Y (m)" && fields[2].semantics?.label == "Position Z (m)",
			"Inline vector fields preserve exact per-axis accessible names");
		var b0 = fields[0].resolved, b1 = fields[1].resolved, b2 = fields[2].resolved;
		check(b0 != null && b1 != null && b2 != null
			&& Math.abs(b0.y - b1.y) < 1.0 && Math.abs(b1.y - b2.y) < 1.0
			&& b0.x < b1.x && b1.x < b2.x,
			"Inline vector fields lay out horizontally on a single row");
		var leadingBorderLeaked = false;
		fields[0].walk(node -> {
			if (node != fields[0] && node.computedStyle != null
				&& node.computedStyle.getNumber(haxeon.ui.style.StyleProperty.BorderWidth) > 0.0) {
				leadingBorderLeaked = true;
			}
		});
		check(!leadingBorderLeaked, "Leading axis chip inside TextField does not inherit parent border");
	}

	public static function checkAutoLabelWidthAndTokens():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		defer ui.dispose();

		function findLabelWidth(descriptors:Array<PropertyDescriptor>, labelText:String,
				labelWidth:Float):Float {
			var root = ui.submit(new PropertyEditor(descriptors, labelWidth: labelWidth, showCategories: false),
				new LayoutFrame(360.0, 160.0));
			var found:Null<Float> = null;
			root.walk(node -> {
				var resolved = node.resolved;
				if (found == null && node.text == labelText && resolved != null) {
					found = resolved.width;
				}
			});
			if (found == null) throw Exception('Label "$labelText" was not rendered');
			return found;
		}

		var shortDesc = [
			new PropertyDescriptor("mass", "Mass", PropertyType.Float, () -> PropertyValue.Float(1.0),
				(_, _) -> {}, new PropertyDescriptorOptions {unit = "kg"})
		];
		var shortW = findLabelWidth(shortDesc, "Mass", PropertyEditor.AutoLabelWidth);
		check(shortW >= PropertyEditor.MinAutoLabelWidth && shortW <= 82.0,
			'Short auto-sized label stays tight (got $shortW)');

		var longDesc = [
			new PropertyDescriptor("inner_bend_radius", "Inner bend radius", PropertyType.Float,
				() -> PropertyValue.Float(0.002), (_, _) -> {}, new PropertyDescriptorOptions {unit = "mm"})
		];
		var longW = findLabelWidth(longDesc, "Inner bend radius", PropertyEditor.AutoLabelWidth);
		check(longW > shortW && longW <= PropertyEditor.MaxAutoLabelWidth,
			'Long auto-sized label grows to fit single line (short=$shortW, long=$longW)');

		var explicitW = findLabelWidth(longDesc, "Inner bend radius", 52.0);
		check(Math.abs(explicitW - 52.0) < 1.0,
			'Explicit narrow labelWidth is still honored (got $explicitW)');

		for (theme in [haxeon.ui.theme.Theme.light(), haxeon.ui.theme.Theme.dark()]) {
			var t = theme.tokens;
			check(haxeon.ui.theme.Theme.contrastRatio(t.axisX, t.surface) >= 3.0
				&& haxeon.ui.theme.Theme.contrastRatio(t.axisY, t.surface) >= 3.0
				&& haxeon.ui.theme.Theme.contrastRatio(t.axisZ, t.surface) >= 3.0,
				"Semantic axis tokens maintain >= 3:1 contrast on theme surface");
		}

		var regularCaps = ui.submit(new haxeon.ui.widgets.commands.ShortcutKeycaps("Ctrl+K", false, false),
			new LayoutFrame(200.0, 40.0));
		var compactCaps = ui.submit(new haxeon.ui.widgets.commands.ShortcutKeycaps("Ctrl+K", false, true),
			new LayoutFrame(200.0, 40.0));
		function firstCapHeight(root:RenderNode):Float {
			var h = 0.0;
			root.walk(node -> {
				var parentResolved = node.parent?.resolved;
				if (h == 0.0 && node.resolved != null && node.text == "Ctrl" && parentResolved != null) {
					h = parentResolved.height;
				}
			});
			return h;
		}
		var regH = firstCapHeight(regularCaps);
		var cmpH = firstCapHeight(compactCaps);
		check(regH == 24.0 && cmpH == 18.0,
			'Compact ShortcutKeycaps renders slimmer caps (regular=$regH, compact=$cmpH)');
	}

}

#if !wasm
@:test function inlineVectorGroups():Void
	PropertyTests.checkInlineVectorGroups();

@:test function autoLabelWidthAndTokens():Void
	PropertyTests.checkAutoLabelWidthAndTokens();
#end

@:test function asynchronousBindingAndHistory():Void
	PropertyTests.checkAsynchronousBindingAndHistory();

#if !wasm
@:test function pendingEditorRows():Void
	PropertyTests.checkPendingEditorRows();
#end

@:test function structuredControls():Void
	PropertyTests.checkStructuredControls();

@:test function recordControls():Void
	PropertyTests.checkRecordControls();
