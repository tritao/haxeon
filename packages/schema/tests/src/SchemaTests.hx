import std.document.Document;
import std.expression.Context;
import std.schema.Schema;
import std.test.Expect;
import std.thread.Once;

struct Settings {
	public final title:String;
	public final count:Int;
}

@:test function contracts():Void {
	final info = typeInfo<Settings>();
	final derived = Schema.fromFields(info.name, [for (f in info.fields) {name: f.name, type: f.type}]).unwrap();
	final runtime =
		Schema.parse('schema "Settings" { block "Settings" { field "title" { type = "String" } field "count" { type = "Int" } } }')
		.unwrap();
	for (schema in [derived, runtime]) {
		final context = new Context();
		final doc = Document.parse('Settings { title = "House" count = 2 }').unwrap();
		Expect.that(schema.validate(doc, context, b -> b.kind).isOk());
		for (bad in [
			'Settings { count=2 }',
			'Settings { title="Test" count=0.2 }',
			'Settings { title="Test" count=2 extra=true }'
		]) {
			Expect.that(schema.validate(Document.parse(bad).unwrap(), context, b -> b.kind).isErr());
		}
	}
}

@:test function selfDescription():Void {
	final schema = Schema.parse(Embed.text("../../src/hxon.schema.hxon")).unwrap();
	Expect.equal(schema.root, "schema");
	for (input in [
		'schema "A" { block "A" { children = ["B"] } }',
		'schema "A" { block "A" { field "x" { type="Typo" } } }',
		'schema "A" { block "A" { field "x" { type="String" require=true } } }',
		'schema "A" { block "A" {} block "A" {} }'
	]) {
		Expect.that(Schema.parse(input).isErr(), input);
	}
}

@:test function house():Void {
	final schema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final doc = Document.parse(Embed.text("../../../document/examples/house.hxon")).unwrap();
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	final model = schema.validate(doc, ctx,
		b -> b.kind == "Building" ? "building" : "room." + b.labels[0].toLowerCase()).unwrap();
	Expect.equal(schema.kinds().join(","), "Building,room");
	Expect.that(model.resolve("room.kitchen.width").unwrap().match(Number(3000.0, "length")));
	Expect.equal(model.dependencies("room.kitchen.width").join(","), "building.width,room.living.width");
	Expect.that(model.resolve("room.living.depth").unwrap().match(Number(4000.0, "length")));
	Expect.that(model.resolve("room.kitchen.depth").unwrap().match(Number(4000.0, "length")));
}

@:test function controlledCalls():Void {
	final schema = Schema.parse('schema "A" { block "A" { field "config" { type="Record" } } }').unwrap();
	final doc = Document.parse('A { config = { enabled = allowed(true), size = 1 + 2 } }').unwrap();
	final ctx = new Context();
	Expect.that(schema.validate(doc, ctx, b -> b.kind).isErr());
	ctx.functions.set("allowed", args -> args.length == 1 ? Ok(args[0]) : Err("Expected one argument"));
	Expect.that(schema.validate(doc, ctx, b -> b.kind).isOk());
	Expect.that(Document.parse('A { config = { k=1,k=2 } }').isErr());
}

@:test function typedEdits():Void {
	final schema =
		Schema.parse('schema "Panel" { block "Panel" { labels=1 field "size" { type="quantity:length" } } }').unwrap();
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	final unlabelled = Document.parse("Panel { size=1mm }").unwrap();
	Expect.that(schema.validate(unlabelled, ctx, b -> b.labels[0]).isErr());
	final original = Document.parse('Panel "wide" #a { size=2mm }').unwrap();
	final candidate = original.edit([{field: original.roots[0].fields[0], text: "true"}]).unwrap();
	Expect.that(schema.validate(candidate, ctx, b -> b.labels[0]).isErr());
	Expect.that(schema.validate(original, ctx, b -> b.labels[0]).isOk());
}

final CACHED_SCHEMA = Once<Schema>();

@:test function onceSchemaCache():Void {
	final first = CACHED_SCHEMA.getOrTry(() -> Schema.fromType<Settings>("Settings")).unwrap();
	final second = CACHED_SCHEMA.getOrTry(() -> Err("should not rebuild")).unwrap();
	Expect.that(first == second);
	Expect.equal(first.root, "Settings");
}

@:test function letBindingsAndListOperators():Void {
	final schema = Schema.parse('schema "Plan" {\n'
		+ '  block "Plan" {\n'
		+ '    children = ["room"]\n'
		+ '    field "tags" { type = "List<String>" }\n'
		+ '    field "featured" { type = "Bool" }\n'
		+ '  }\n'
		+ '  block "room" {\n'
		+ '    labels = 1\n'
		+ '    field "width" { type = "quantity:length" }\n'
		+ '    field "insulated" { type = "Bool" }\n'
		+ '    field "height" { type = "quantity:length" }\n'
		+ '  }\n'
		+ '}\n').unwrap();
	final source = 'let base_tags = ["core", "legacy", "north"]\n'
		+ 'let std_height = 2600mm\n'
		+ 'let margin = 100mm\n'
		+ 'defaults room { height = std_height }\n'
		+ 'Plan {\n'
		+ '  let active_tags = base_tags - ["legacy"] + ["v2"]\n'
		+ '  tags = active_tags\n'
		+ '  featured = "v2" in active_tags && !("legacy" in active_tags)\n'
		+ '  room "Living" {\n'
		+ '    let margin = 250mm\n'
		+ '    width = 4m - 2 * margin\n'
		+ '    insulated = "north" in active_tags\n'
		+ '  }\n'
		+ '  room "Bath" {\n'
		+ '    width = 2m - 2 * margin\n'
		+ '    insulated = "south" in active_tags\n'
		+ '  }\n'
		+ '}\n';
	final ctx = new Context();
	ctx.units.set("m", {factor: 1000.0, dimension: "length"});
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	final doc = Document.parse(source).unwrap();
	final model = schema.validate(doc, ctx,
		b -> b.kind == "Plan" ? "plan" : "room." + b.labels[0].toLowerCase()).unwrap();
	Expect.that(model.resolve("plan.tags").unwrap().equals(List([Text("core"), Text("north"), Text("v2")])));
	Expect.that(model.resolve("plan.featured").unwrap().match(Boolean(true)));
	Expect.that(model.resolve("room.living.width").unwrap().match(Number(3500.0, "length")));
	Expect.that(model.resolve("room.living.insulated").unwrap().match(Boolean(true)));
	Expect.that(model.resolve("room.living.height").unwrap().match(Number(2600.0, "length")));
	Expect.that(model.resolve("room.bath.width").unwrap().match(Number(1800.0, "length")));
	Expect.that(model.resolve("room.bath.insulated").unwrap().match(Boolean(false)));

	// Incremental update: editing the top-level `margin` invalidates room.bath.width, not room.living.width (which shadows `margin`).
	final edited = Document.parse(source.replace("let margin = 100mm", "let margin = 150mm")).unwrap();
	final next = schema.validate(edited, ctx,
		b -> b.kind == "Plan" ? "plan" : "room." + b.labels[0].toLowerCase(), model).unwrap();
	Expect.that(next.resolve("room.bath.width").unwrap().match(Number(1700.0, "length")));
	Expect.that(next.resolve("room.living.width").unwrap().match(Number(3500.0, "length")));
	Expect.that(next.reusedKeys().contains("room.living.width"));
	Expect.that(!next.reusedKeys().contains("room.bath.width"));

	// Cyclic let and bad `#id` reference in let fail cleanly.
	final cyclic = Document.parse('let a = b\nlet b = a\nPlan { tags = [] featured = false }').unwrap();
	Expect.that(schema.validate(cyclic, ctx, b -> b.kind).isErr());
	final badRef = Document.parse('let bad = #missing\nPlan { tags = [] featured = false }').unwrap();
	Expect.that(schema.validate(badRef, ctx, b -> b.kind).isErr());
}
