import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.editing.EditorDocument;
import haxeon.ui.hxon.HxonSchemaInspector;
import haxeon.ui.properties.PropertyBinding;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyDescriptor.PropertyEditResult;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.PropertyValue.PropertyType;
import std.document.Block;
import std.document.Document;
import std.expression.Units;
import std.expression.Value;
import std.schema.Schema;
import std.test.Expect;

final WIDGET_SCHEMA =
	'schema "Widget" {
  block "Widget" { labels = 1 children = ["material", "layer", "panel"] }
  block "material" { labels = 1 }
  block "layer" { labels = 1 }
  block "panel" {
    labels = 1
    field "width" { type = "quantity:length" default = 800mm description = "Clear panel width." }
    field "count" { type = "Int" default = 2 description = "Bay count." }
    field "ratio" { type = "Float" default = 1.5 }
    field "insulated" { type = "Bool" default = false }
    field "note" { type = "String" default = "" }
    field "face" {
      type = "String" values = ["", "north", "east", "south", "west"] default = "" description = "Cardinal facing."
    }
    field "finish" { type = "Null<reference:material>" required = false description = "Surface material block." }
    field "tags" { type = "List<String>" required = false }
  }
}';

final WIDGET_DOCUMENT =
	'Widget "Root" #r0 {
  defaults panel { width = 1200mm insulated = true }
  material "Oak" #m1 { }
  material "Steel" #m2 { }
  layer "Core" #l1 { }
  panel "Explicit" #p1 {
    width = 1500mm count = 4 ratio = 2.25 face = "east" finish = #m1 note = "Front"
  }
  panel "Defaults" #p2 { width = 500mm + 400mm }
}';

/** A document, its schema, and what its inspector committed. */
private class InspectorCase {
	public final document:Document;
	public final policy:HxonSchemaFieldPolicy;
	public final committed:Array<{name:String, value:Null<Value>}> = [];

	public function new(schemaText:String, source:String) {
		final schema = Schema.parse(schemaText).unwrap();
		final context = Units.metricMm();
		final key = (block:Block) -> '${block.kind}.id_${block.id ?? ""}';
		document = Document.parse(source).unwrap();
		final model = schema.validate(document, context, key).unwrap();
		final edits = committed;
		policy = new HxonSchemaFieldPolicy(schema, document, model, context, key, (_, name, rule, value) -> {
			edits.push({name: name, value: HxonSchemaInspector.toExpressionValue(rule, value)});
			return PropertyEditResult.Applied;
		});
	}

	public static function widget():InspectorCase
		return new InspectorCase(WIDGET_SCHEMA, WIDGET_DOCUMENT);

	public function block(id:String):Block
		return document.byId(id) ?? throw new Exception('Missing #$id');

	/** The row of the field `name` of the block `id`. */
	public function row(id:String, name:String):PropertyDescriptor
		return HxonSchemaInspector.singleField(block(id), name, policy) ?? throw new Exception('No row for $name');
}

function expectRow(row:PropertyDescriptor, type:PropertyType, value:PropertyValue):Void {
	Expect.that(row.type == type, '${row.id} is ${row.type}, not $type');
	Expect.that(PropertyValue.same(row.readValue(), value), '${row.id} reads ${row.readValue()}, not $value');
}

function expectDescription(row:PropertyDescriptor, part:String):Void
	Expect.that((row.description ?? "").contains(part), 'Expected "$part" in "${row.description}"');

function optionKeys(row:PropertyDescriptor):String
	return [for (option in row.options) option.key].join(",");

@:test function eachTypeHasItsControl():Void {
	final widget = InspectorCase.widget();
	final width = widget.row("p1", "width");
	expectRow(width, PropertyType.Float, PropertyValue.Float(1500.0));
	Expect.that(width.unit == "mm" && width.step == 10.0);
	expectRow(widget.row("p1", "count"), PropertyType.Int, PropertyValue.Int(4));
	expectRow(widget.row("p1", "ratio"), PropertyType.Float, PropertyValue.Float(2.25));
	expectRow(widget.row("p1", "note"), PropertyType.Text, PropertyValue.Text("Front"));
	expectRow(widget.row("p1", "insulated"), PropertyType.Bool, PropertyValue.Bool(true));
	final face = widget.row("p1", "face");
	expectRow(face, PropertyType.Enum, PropertyValue.Enum("east"));
	Expect.equal(optionKeys(face), "none,north,east,south,west");
	expectRow(widget.row("p2", "face"), PropertyType.Enum, PropertyValue.Enum(HxonSchemaInspector.NONE_KEY));
	Expect.that(HxonSchemaInspector.singleField(widget.block("p1"), "tags", widget.policy) == null,
		"a list has no control");
	Expect.that(HxonSchemaInspector.singleField(widget.block("p1"), "nope", widget.policy) == null);
}

@:test function aReferencePicksBlocksOfItsKind():Void {
	final widget = InspectorCase.widget();
	final finish = widget.row("p1", "finish");
	expectRow(finish, PropertyType.Enum, PropertyValue.Enum("m1"));
	Expect.equal(optionKeys(finish), "none,m1,m2");
	Expect.equal(finish.options[1].label, "Oak #m1");
	expectRow(widget.row("p2", "finish"), PropertyType.Enum, PropertyValue.Enum("none"));
	widget.policy.referencePickers = false;
	expectRow(widget.row("p1", "finish"), PropertyType.Text, PropertyValue.Text("m1"));
}

@:test function rowsSayWhereTheirValueComesFrom():Void {
	final widget = InspectorCase.widget();
	final width = widget.row("p1", "width");
	Expect.equal(width.label, "Width");
	expectDescription(width, "Clear panel width. · Overrides defaults panel");
	final insulated = widget.row("p1", "insulated");
	Expect.equal(insulated.label, "Insulated (defaults)");
	expectDescription(insulated, "Inherited from defaults panel");
	final count = widget.row("p2", "count");
	Expect.equal(count.label, "Count (default)");
	expectDescription(count, "Schema default");
	final formula = widget.row("p2", "width");
	Expect.that(formula.readOnly && formula.label == "Width (fx)");
	expectRow(formula, PropertyType.Float, PropertyValue.Float(900.0));
	expectDescription(formula, "Formula · Overrides defaults panel");
}

@:test function committedValuesFitTheField():Void {
	final widget = InspectorCase.widget();
	final document = new EditorDocument("hxon-schema-inspector");
	function commit(name:String, value:PropertyValue):Null<Value> {
		final binding = new PropertyBinding(widget.row("p1", name), new CommandContext(document));
		Expect.that(binding.apply(value).isApplied(), '$name was not applied');
		final last = widget.committed[widget.committed.length - 1];
		Expect.equal(last.name, name);
		return last.value;
	}
	Expect.that(commit("width", PropertyValue.Float(1800.0)).match(Number(1800.0, "length")));
	Expect.that(commit("count", PropertyValue.Int(3)).match(Number(3.0, "")));
	Expect.that(commit("insulated", PropertyValue.Bool(false)).match(Boolean(false)));
	Expect.that(commit("finish", PropertyValue.Enum("m2")).match(Text("m2")));
	Expect.that(commit("finish", PropertyValue.Enum("none")).match(Nil), "no block is null");
	Expect.that(commit("face", PropertyValue.Enum("none")).match(Text("")), "no choice is the empty text");
	final rule = widget.policy.schema.fieldRule("panel", "face") ?? throw new Exception("Missing the rule");
	Expect.that(HxonSchemaInspector.toExpressionValue(rule, PropertyValue.Enum("none"), true).match(Text("none")));
}

@:test function aFieldTheBlockSetsCanBeReset():Void {
	final widget = InspectorCase.widget();
	Expect.that(widget.row("p1", "width").reset == null, "there is a reset without onReset");
	var reset = "";
	widget.policy.onReset = (block, name, _) -> reset = '${block.id}.$name';
	final width = widget.row("p1", "width");
	Expect.that(width.modified != null && width.modified());
	Expect.that(PropertyValue.same(width.defaultValue ?? PropertyValue.Bool(false), PropertyValue.Float(1200.0)));
	final run = width.reset ?? throw new Exception("There is no reset");
	run();
	Expect.equal(reset, "p1.width");
	Expect.that(widget.row("p1", "insulated").reset == null, "a value from defaults has nothing to reset");
	Expect.that(widget.row("p2", "width").reset == null, "a read-only row has a reset");
	widget.policy.canResetFor = (_, name, _, _) -> name != "width";
	Expect.that(widget.row("p1", "width").reset == null && widget.row("p1", "count").reset != null);
}

@:test function hooksChangeTheRows():Void {
	final widget = InspectorCase.widget();
	final policy = widget.policy;
	policy.fieldOrder = (_, _) -> ["finish", "width", "count", "note"];
	policy.includeField = (_, name, _) -> name != "count";
	policy.descriptorIdFor = (block, name, _) -> 'custom.${block.id}.$name';
	policy.descriptionFor = (_, _, _, _, _, usual) -> (usual ?? "") + " [custom]";
	policy.categoryFor = (_, _, _) -> "Panel";
	policy.labelFor = (_, name, _, _, _) -> name.toUpperCase();
	policy.unitFor = (_, name, _) -> name == "width" ? "" : null;
	policy.stepFor = (_, _, _) -> 5.0;
	policy.noneLabelFor = (_, _, _) -> "No material";
	policy.referenceFilter = (_, _, _, candidate) -> candidate.id == "m2" || candidate.id == "m1";
	policy.referenceLabelFor = (_, _, _, candidate) -> candidate.labels[0] + "!";
	policy.customDescriptor = (_, name, _, id) -> name == "note"
		? HxonSchemaInspector.readOnlyRow(id, "Note", "mine", "Panel") : null;
	final rows = HxonSchemaInspector.blockDescriptors(widget.block("p1"), policy);
	Expect.equal([for (row in rows) row.id].join(","), "custom.p1.finish,custom.p1.width,custom.p1.note");
	Expect.equal([for (option in rows[0].options) option.label].join(","), "No material,Oak!,Steel!");
	final width = rows[1];
	Expect.that(width.unit == null && width.step == 5.0 && width.label == "WIDTH" && width.category == "Panel");
	expectDescription(width, "[custom]");
	expectRow(rows[2], PropertyType.Text, PropertyValue.Text("mine"));
	policy.referenceFilter = (_, _, _, candidate) -> candidate.id == "m1";
	Expect.equal(optionKeys(HxonSchemaInspector.blockDescriptors(widget.block("p1"), policy)[0]), "none,m1");
	policy.readOnlyAll = true;
	Expect.that(HxonSchemaInspector.blockDescriptors(widget.block("p1"), policy).all(row -> row.readOnly));
}

@:test function anUntypedFieldTakesTheTypeOfItsValue():Void {
	final parts =
		new InspectorCase('schema "Parts" {
  block "Parts" { labels = 1 children = ["param"] }
  block "param" { labels = 1 field "value" { type = "Any" required = false } }
}',
		'Parts "Root" #r0 {
  param "Reach" #p1 { value = 60mm }
  param "Flag" #p2 { value = true }
  param "Label" #p3 { value = "front" }
  param "Unset" #p4 { }
}');
	expectRow(parts.row("p1", "value"), PropertyType.Float, PropertyValue.Float(60.0));
	Expect.equal(parts.row("p1", "value").unit ?? "", "mm");
	expectRow(parts.row("p2", "value"), PropertyType.Bool, PropertyValue.Bool(true));
	expectRow(parts.row("p3", "value"), PropertyType.Text, PropertyValue.Text("front"));
	Expect.that(HxonSchemaInspector.singleField(parts.block("p4"), "value", parts.policy) == null);
}

@:test function rendersItsRows():Void {
	final widget = InspectorCase.widget();
	final rows = HxonSchemaInspector.blockDescriptors(widget.block("p1"), widget.policy);
	final note = HxonSchemaInspector.readOnlyRow("derived.area", "Area", "12 m²", "Measurements", "Net usable area");
	Expect.that(note.readOnly && note.category == "Measurements" && note.description == "Net usable area");
	rows.push(note);
	Expect.equal(HxonSchemaInspector.render(rows, options: {label: "Panel"}).label ?? "", "Panel");
}

@:test function humanizesFieldNames():Void {
	Expect.equal(HxonSchemaInspector.humanize("frameWidth"), "Frame width");
	Expect.equal(HxonSchemaInspector.humanize("frame_width"), "Frame width");
	Expect.equal(HxonSchemaInspector.humanize("DXF"), "DXF");
	Expect.equal(HxonSchemaInspector.humanize(""), "");
}
