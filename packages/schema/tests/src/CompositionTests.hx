import std.document.ImportResolver;
import std.expression.Units;
import std.schema.Binding;
import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.HxonDocument;
import std.schema.HxonPath;
import std.schema.HxonSession;
import std.schema.Quantity;
import std.schema.Schema;
import std.test.Expect;

struct PlanLayer {
	public final header:BlockHeader;
	public final thickness:Quantity;
	public final material:Null<String>;
}

struct PlanAssembly {
	public final header:BlockHeader;
	public final layer:Array<PlanLayer>;
}

struct PlanMaterial {
	public final header:BlockHeader;
	public final color:String;
}

struct PlanSpace {
	public final header:BlockHeader;
	public final ceilingHeight:Quantity;
	public final finish:String;
}

struct PlanWall {
	public final header:BlockHeader;
	public final assembly:Null<String>;
	public final path:Null<Array<String>>;
	public final note:Null<String>;
}

struct Plan {
	public final header:BlockHeader;
	public final assembly:Array<PlanAssembly>;
	public final material:Array<PlanMaterial>;
	public final space:Array<PlanSpace>;
	public final wall:Array<PlanWall>;
}

final PLAN_SCHEMA =
	'schema "plan" {
  block "plan" { children = ["assembly", "material", "space", "wall"] }
  block "assembly" { labels = 1 children = ["layer"] }
  block "layer" {
    field "thickness" { type = "quantity:length" }
    field "material" { type = "reference:material" required = false }
  }
  block "material" { field "color" { type = "String" default = "#ffffff" } }
  block "space" {
    field "ceilingHeight" { type = "quantity:length" default = 2400mm }
    field "finish" { type = "String" default = "paint" }
  }
  block "wall" {
    field "assembly" { type = "reference:assembly" required = false }
    field "path" { type = "List<reference>" required = false }
    field "note" { type = "String" required = false }
  }
}';

function bindPlan(source:String):Result<Binding<Plan>, String>
	return Hxon.bind<Plan>(source, Schema.parse(PLAN_SCHEMA).unwrap(), Units.metricMm(), HxonPath.blockPath);

function planError(source:String):String return switch bindPlan(source) {
	case Err(message): message;
	case Ok(_): throw Exception('Expected an error in $source');
}

@:test function anonymousBlocksShareAPath():Void {
	final bound =
		bindPlan('plan {
  assembly "Outer" { layer "Core" { thickness = 150mm } layer "Core" { thickness = 20mm } layer { thickness = 1mm } layer { thickness = 2mm } }
  assembly "Inner" { layer "Core" { thickness = assembly_total.x } }
}'
		.replace("assembly_total.x", "90mm"))
		.unwrap();
	final outer = bound.value.assembly[0];
	Expect.equal(outer.layer.map(layer -> '${layer.thickness.amount}').join(","), "150,20,1,2");
	Expect.equal(bound.value.assembly[1].layer[0].thickness.amount, 90.0);
	final blocks = bound.document.roots[0].children[0].children;
	Expect.that(bound.key(blocks[0]) == "layer.core~1" && bound.key(blocks[3]) == "layer.layer~2");
	Expect.that(bound.block("layer.core~2") == blocks[1] && bound.owner("layer.core~2.thickness") == blocks[1]);
	Expect.that(bound.key(bound.document.roots[0]) == "plan.plan");
	final edited = bound.edit([{field: blocks[1].fields[0], value: Number(25, "length")}]).unwrap();
	Expect.equal(edited.value.assembly[0].layer[1].thickness.amount, 25.0);
	Expect.equal(edited.model.evaluatedKeys().join(","), "layer.core~2.thickness");
	Expect.equal(edited.restructure([Delete(edited.document.roots[0].children[0].children[0])]).unwrap()
		.value.assembly[0].layer[0].thickness.amount, 25.0);
	// A shared path only fails a formula that uses it, at the formula.
	Expect.equal(planError('plan { assembly "A" { layer "x" { thickness = 1mm } layer "x" { thickness = layer.x.thickness } } }'),
		"Line 1, column 77 (byte 76): Ambiguous reference layer.x.thickness (2 blocks are layer.x) in layer.x~2.thickness");
}

@:test function sessionWithoutIds():Void {
	final schema = Schema.parse(PLAN_SCHEMA).unwrap();
	final session = HxonSession.open<Plan>('plan { space { finish = "a" } space { finish = "b" } space #s { } }',
		schema,
		Units.metricMm()).unwrap();
	Expect.equal(session.sceneTree().map(node -> node.id).join(","), "plan.plan,space.space~1,space.space~2,s");
	Expect.equal(session.inspectorRow("space.space~2", "finish")?.displayValue ?? "", "b");
	session.editField("space.space~2", "finish", Text("c")).unwrap();
	session.setFieldExpression("space.space~1", "ceilingHeight", "3m").unwrap();
	Expect.equal(session.source,
		'plan { space { finish = "a" ceilingHeight = 3m } space { finish = "c" } space #s { } }');
	Expect.that(session.undo().unwrap() && session.undo().unwrap() && !session.dirty);
}

@:test function references():Void {
	final source =
		'plan {
  material #brick { color = "#41484D" }
  assembly "Exterior" #ext-153 { layer { thickness = 150mm material = #brick } layer { thickness = 1mm material = "brick" } }
  wall #w1 { assembly = #ext-153 path = [#w2, "w1"] note = #w2 }
  wall #w2 { assembly = "ext-153" note = "not-an-id" }
}';
	final bound = bindPlan(source).unwrap();
	final wall = bound.value.wall[0];
	Expect.that(wall.assembly == "ext-153" && wall.path?.join(",") == "w2,w1" && wall.note == "w2");
	Expect.that(bound.value.wall[1].assembly == "ext-153" && bound.value.assembly[0].layer[0].material == "brick");
	Expect.equal(bound.value.material[0].color, "#41484D");

	Expect.equal(planError('plan { wall { assembly = #gone } }'),
		"Line 1, column 26 (byte 25): No block has the ID #gone, used in wall.wall.assembly");
	Expect.equal(planError('plan { wall { note = #gone } }'),
		"Line 1, column 22 (byte 21): No block has the ID #gone, used in wall.wall.note");
	Expect.equal(planError('plan { wall { path = [#gone] } }'),
		"Line 1, column 22 (byte 21): No block has the ID #gone, used in wall.wall.path");
	Expect.equal(planError('plan { wall { assembly = "gone" } }'),
		"Line 1, column 26 (byte 25): Wrong reference in wall.wall.assembly: no block has the ID #gone");
	Expect.equal(planError('plan { wall #w { assembly = #w } }'),
		"Line 1, column 29 (byte 28): Wrong reference in wall.w.assembly: #w is a wall, expected assembly");
	Expect.that(planError('plan { wall { assembly = 3 } }')
		.contains("Expected reference:assembly for wall.wall.assembly"));
	Expect.that(planError('plan { defaults wall { note = #gone } }').contains("No block has the ID #gone"));

	// Editing keeps the spelling, and a failed one keeps the snapshot.
	final field = bound.document.byId("w1")?.field("assembly");
	if (field == null) throw Exception("Missing assembly");
	Expect.that(bound.edit([{field: field, value: Text("gone")}]).isErr());
	Expect.that(bound.edit([{field: field, value: Text("no id")}]).isErr());
	Expect.equal(bound.edit([{field: field, value: Text("ext-153")}]).unwrap().document.source, source);
	final opened = new HxonDocument(bound);
	final renamed = opened.identifyBlock("w2", "south").unwrap();
	Expect.that(renamed.source.contains("path = [#south, \"w1\"] note = #south")
		&& renamed.value.wall[0].note == "south");
	Expect.that(opened.deleteBlock("w2").isErr());
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "reference:b" } } }').isErr());
}

@:test function referenceFieldExpressionsInSchema():Void {
	final schema =
		Schema.parse('schema "plan" {
  block "plan" { children = ["space", "wall"] }
  block "space" {
    field "width" { type = "quantity:length" }
    field "depth" { type = "quantity:length" default = 4m }
  }
  block "wall" {
    field "target" { type = "Null<reference:space>" required = false }
    field "path" { type = "List<reference:space>" required = false }
    field "length" { type = "quantity:length" }
  }
}')
		.unwrap();
	final source =
		'plan {
  space "Bedroom" #bedroom_1 { width = 4m }
  space "Bedroom" #bedroom_2 { width = 3m }
  space "Hall" #hall { width = #bedroom_1.width + #bedroom_2.width }
  wall #w1 { target = #bedroom_1 path = [#bedroom_1, #hall] length = #hall.width * 2 }
  wall #w2 { target = null path = ["bedroom_2"] length = 2m }
}';
	final ctx = Units.metricMm();
	final doc = std.document.Document.parse(source).unwrap();
	final model = schema.validate(doc, ctx, HxonPath.blockPath).unwrap();
	// `#bedroom_1.width` and `#bedroom_2.width` disambiguate blocks that share path `space.bedroom`!
	Expect.that(model.resolve("space.hall.width").unwrap().match(Number(7000.0, "length")));
	Expect.that(model.resolve("wall.w1.length").unwrap().match(Number(14000.0, "length")));
	Expect.equal(model.dependencies("space.hall.width").join(","), "space.bedroom~1.width,space.bedroom~2.width");
	Expect.equal(model.dependencies("wall.w1.length").join(","), "space.hall.width");

	// Incremental re-evaluation + HxonSession drivingTargets + Identify / Rename!
	final sessionSchema = Schema.parse(PLAN_SCHEMA).unwrap();
	final planSource =
		'plan {
  assembly "Outer" #ext_153 { layer { thickness = 150mm } }
  space "Bedroom" #bedroom_1 { ceilingHeight = 3m }
  space "Hall" #hall { ceilingHeight = #bedroom_1.ceilingHeight - 200mm }
  space "Attic" #attic { ceilingHeight = #hall.ceilingHeight / 2 }
  space "Unrelated" #other { ceilingHeight = 2500mm }
  wall #w1 { assembly = #ext_153 path = [#bedroom_1, #hall] note = #bedroom_1 }
}';
	final bound = Hxon.bind<Plan>(planSource, sessionSchema, ctx, HxonPath.blockPath).unwrap();
	Expect.equal(bound.value.space[1].ceilingHeight.amount, 2800.0);
	Expect.equal(bound.value.space[2].ceilingHeight.amount, 1400.0);
	Expect.equal(bound.value.wall[0].assembly ?? "", "ext_153");
	Expect.equal(bound.value.wall[0].path?.join(",") ?? "", "bedroom_1,hall");

	// Edit `#bedroom_1.ceilingHeight`: transitive dependents re-evaluate, `#other` is reused!
	final bedHeight = bound.document.byId("bedroom_1")?.field("ceilingHeight");
	if (bedHeight == null) throw Exception("Missing ceilingHeight");
	final edited = bound.edit([{field: bedHeight, value: Number(3400.0, "length")}]).unwrap();
	Expect.equal(edited.value.space[1].ceilingHeight.amount, 3200.0);
	Expect.equal(edited.value.space[2].ceilingHeight.amount, 1600.0);
	Expect.that(edited.model.evaluatedKeys().contains("space.hall.ceilingHeight"));
	Expect.that(edited.model.evaluatedKeys().contains("space.attic.ceilingHeight"));
	Expect.that(edited.model.reusedKeys().contains("space.unrelated.ceilingHeight"));

	// Identify rewrites BOTH `#id` refs AND `#id.field` expressions!
	final hdoc = new HxonDocument(edited);
	final reidentified = hdoc.identifyBlock("bedroom_1", "master_bed").unwrap();
	Expect.that(reidentified.source.contains("ceilingHeight = #master_bed.ceilingHeight - 200mm"));
	Expect.that(reidentified.source.contains("path = [#master_bed, #hall] note = #master_bed"));
	Expect.equal(reidentified.value.space[1].ceilingHeight.amount, 3200.0);

	// Label Rename does NOT break `#id.field` and updates dependency keys cleanly!
	final renamed = reidentified.renameBlock("master_bed", "Primary Suite").unwrap();
	Expect.that(renamed.source.contains("ceilingHeight = #master_bed.ceilingHeight - 200mm"));
	Expect.equal(renamed.value.space[1].ceilingHeight.amount, 3200.0);
	Expect.equal(renamed.model.dependencies("space.hall.ceilingHeight").join(","),
		"space.primary_suite.ceilingHeight");
	Expect.that(renamed.owner("space.primary_suite.ceilingHeight") == renamed.blockById("master_bed"));

	// HxonSession inspector rows expose `#id.field` as formula with resolved drivingTargets.
	final session = new HxonSession<Plan>(renamed);
	final hallRow = session.inspectorRow("hall", "ceilingHeight");
	if (hallRow == null) throw Exception("Missing hall ceilingHeight row");
	Expect.that(hallRow.isFormula && !hallRow.isEditableLiteral);
	Expect.equal(hallRow.drivingTargets.length, 1);
	Expect.equal(hallRow.drivingTargets[0].blockId, "master_bed");
	Expect.equal(hallRow.drivingTargets[0].fieldName, "ceilingHeight");
	Expect.that(session.beginDrag("hall", "ceilingHeight").isErr());

	// Diagnostics: missing `#id` in `#id.field` and unknown field on valid `#id`.
	Expect.equal(planError('plan { space #s { ceilingHeight = #ghost.ceilingHeight } }'),
		"Line 1, column 35 (byte 34): No block has the ID #ghost, used in space.s.ceilingHeight");
	Expect.that(planError('plan { space #a { ceilingHeight = 3m } space #b { ceilingHeight = #a.nonexistent } }')
		.contains("Unknown reference"));

	// Schema default using `#id.field` protects against deleting or re-identifying the target block.
	final defaultRefSchema = Schema.parse(PLAN_SCHEMA.replace("2400mm", "#master.ceilingHeight / 2")).unwrap();
	final defBound = Hxon.bind<Plan>('plan { space #master { ceilingHeight = 4m } space #loft {} }',
		defaultRefSchema, ctx, HxonPath.blockPath).unwrap();
	Expect.equal(defBound.value.space[1].ceilingHeight.amount, 2000.0);
	final master = defBound.document.byId("master");
	if (master == null) throw Exception("Missing master");
	Expect.that(defBound.restructure([Delete(master)]).isErr());
	Expect.that(defBound.restructure([Identify(master, "main")]).isErr());
}

@:test function scopedDefaults():Void {
	final bound =
		bindPlan('plan {
  defaults space { ceilingHeight = space.hall.ceilingHeight / 2 finish = "wood" }
  space "Hall" { ceilingHeight = 5m }
  space "Den" { finish = "tile" }
  space "Attic" { }
}')
		.unwrap();
	Expect.equal(bound.value.space.map(space -> '${space.ceilingHeight.amount} ${space.finish}').join(","),
		"5000 wood,2500 tile,2500 wood");
	final attic = bound.document.roots[0].children[2];
	Expect.that(bound.owner("space.attic.finish") == attic);
	final session = new HxonSession<Plan>(new HxonDocument(bound));
	final row = session.inspectorRow("space.attic", "ceilingHeight");
	Expect.that(row != null && !row.isSet && row.isFormula && row.drivingTargets[0].blockPath == "space.hall");
	// The defaults block takes part in renames, and its field can be edited.
	final renamed = bound.restructure([Rename(bound.document.roots[0].children[0], 0, "Lobby")]).unwrap();
	Expect.that(renamed.document.source.contains("ceilingHeight = space.lobby.ceilingHeight / 2"));
	Expect.that(bound.restructure([Delete(bound.document.roots[0].children[0])]).isErr());
	final finish = bound.document.roots[0].defaults[0].fields[1];
	final edited = bound.edit([{field: finish, value: Text("cork")}]).unwrap();
	Expect.equal(edited.value.space.map(space -> space.finish).join(","), "cork,tile,cork");

	Expect.that(planError('plan { defaults room { } }').contains("Unknown block room in defaults"));
	Expect.that(planError('plan { defaults space { depth = 1 } }').contains("Unknown defaults space.depth"));
	Expect.that(planError('plan { defaults space { finish = 1 } space { } }')
		.contains("Expected String for space.space.finish"));
	Expect.that(Schema.parse('schema "a" { defaults field { required = false } block "a" { } }').isErr());
	Expect.that(Schema.parse('import "x.hxon" schema "a" { block "a" { } }').isErr());
}

final PLAN_FILES = [
	"catalog.hxon"
		=> 'import "materials.hxon"\nassembly "Exterior" #ext { layer { thickness = 150mm material = #brick } }\n',
	"materials.hxon" => "material #brick { }\n",
	"spaces.hxon" => 'space "Hall" #hall { }\n'
];

final PLAN_MAIN =
	'import "catalog.hxon"\nplan {\n  defaults space { finish = "oak" }\n  import "spaces.hxon"\n  wall #w { assembly = #ext }\n}\n';

function planFiles(changed:Map<String, String>):ImportResolver return path -> {
	final text = changed.get(path) ?? PLAN_FILES.get(path);
	return text == null ? Err("no such file") : Ok(text);
};

@:test function boundImports():Void {
	final schema = Schema.parse(PLAN_SCHEMA).unwrap();
	function open(source:String, files:Map<String, String>):Result<Binding<Plan>, String>
		return Hxon.bindWithImports<Plan>(source, schema, Units.metricMm(), HxonPath.blockPath, planFiles(files));
	final bound = open(PLAN_MAIN, []).unwrap();
	Expect.that(bound.value.assembly[0].layer[0].material == "brick" && bound.value.space[0].finish == "oak");
	Expect.equal(bound.document.byId("hall")?.file == bound.document.files[3], true);
	Expect.that(Hxon.bind<Plan>(PLAN_MAIN, schema, Units.metricMm(), HxonPath.blockPath).isErr());
	function failure(files:Map<String, String>):String return switch open(PLAN_MAIN, files) {
		case Err(message): message;
		case Ok(_): throw Exception("Expected a failure");
	}
	Expect.equal(failure(["spaces.hxon" => "\nspace { finish = 3 }"]),
		"spaces.hxon: Line 2, column 18 (byte 18): Expected String for space.space.finish");
	Expect.equal(failure(["spaces.hxon" => "layer { thickness = 1mm }"]),
		"spaces.hxon: Line 1, column 1 (byte 0): Unexpected layer in plan.plan");
	Expect.that(failure(["materials.hxon" => 'import "catalog.hxon"'])
		.contains("Import cycle: the main document -> catalog.hxon -> materials.hxon -> catalog.hxon"));

	// A session edits, saves and undoes changes to any of the files.
	final document = HxonDocument.openWithImports<Plan>(PLAN_MAIN, schema, Units.metricMm(), planFiles([])).unwrap();
	final session = new HxonSession<Plan>(document);
	session.setFieldExpression("hall", "ceilingHeight", "3m").unwrap();
	Expect.that(session.dirty && session.undoCount == 1 && session.source == PLAN_MAIN);
	Expect.equal(session.document.document.files[3].text, 'space "Hall" #hall { ceilingHeight = 3m }\n');
	Expect.equal(session.inspectorRow("hall", "ceilingHeight")?.rawExpression ?? "", "3m");
	session.identifyBlock("brick", "clay").unwrap();
	Expect.that(session.value.assembly[0].layer[0].material == "clay" && session.source == PLAN_MAIN);
	Expect.that(session.undo().unwrap() && session.undo().unwrap() && !session.dirty);
	Expect.equal(session.document.rebindSource(PLAN_MAIN.replace("oak", "elm")).unwrap().value.space[0].finish, "elm");
}
