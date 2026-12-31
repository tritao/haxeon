import std.document.Document;
import std.expression.Units;
import std.json.JsonValue;
import std.schema.BlockHeader;
import std.schema.FieldProvenance;
import std.schema.Hxon;
import std.schema.HxonPath;
import std.schema.Quantity as QuantityValue;
import std.schema.Schema;
import std.schema.StructSchema;
import std.schema.meta.Block;
import std.schema.meta.Choice;
import std.schema.meta.Default;
import std.schema.meta.Doc;
import std.schema.meta.Labels;
import std.schema.meta.Quantity;
import std.schema.meta.Range;
import std.schema.meta.Reference;
import std.test.Expect;
import std.units.Angle;
import std.units.Length;

enum WallRole:String {
	Interior = "interior";
	Exterior = "exterior";
	Partition = "partition";
}

enum abstract FinishKind(String) {
	var Matte = "matte";
	var Satin = "satin";
	var Gloss = "gloss";
}

enum FireRating:Int {
	None = 0;
	OneHour = 60;
	TwoHour = 120;
}

abstract Millimetres(Float) {
	inline function new(value:Float) this = value;
	public var value(get, never):Float;
	inline function get_value():Float return this;
	public static inline function of(value:Float):Millimetres return new Millimetres(value);
}

@:Block("wall")
@:Labels(1)
struct WallSpec {
	@:Quantity("length", "mm")
	@:Range(min: 50.0, max: 5000.0)
	@:Doc("Total wall thickness.")
	public final thickness:Float = 150.0;

	@:Range(min: 1, max: 12)
	@:Doc("Number of core layers.")
	public final layers:Int = 3;

	/** Wall classification inferred from raw enum. */
	@:Default("\"exterior\"")
	public final role:WallRole;

	@:Default("60")
	public final rating:FireRating = FireRating.OneHour;

	@:Choice("paint,plaster,brick")
	public final finish:String = "plaster";

	public final insulated:Bool = true;
	public final note:Null<String>;
	public final backupRole:Null<WallRole>;
	public final allowedRoles:Array<WallRole>;
}

@:Block("building")
struct DerivedBuilding {
	public final header:BlockHeader;

	@:Quantity("length", "mm")
	@:Range(min: 1000.0)
	public final width:Float = 8000.0;

	public final material:Array<DerivedMaterial>;
	public final room:Array<DerivedRoom>;
}

struct DerivedMaterial {
	public final header:BlockHeader;

	@:Doc("Hex surface color.")
	public final color:String = "#cccccc";
}

@:Labels(1)
struct DerivedRoom {
	public final header:BlockHeader;

	@:Quantity("length")
	@:Range(min: 500.0, max: 50000.0)
	public final width:Millimetres;

	@:Quantity("length")
	@:Default("4m")
	public final depth:QuantityValue;

	/** Documented quantity field keeps its own doc. */
	@:Quantity("length")
	@:Default("2.8m")
	public final ceiling:QuantityValue;

	@:Reference("material")
	public final floorMaterial:Null<String>;

	public final role:WallRole;
}

@:Block("door")
@:Labels(1)
struct UnitRangeDoor {
	/** Door leaf clear width. */
	@:Range(min: 0.4, max: 3.0)
	public final width:Length = 900mm;

	/** Minimum sill clearance. */
	@:Range(min: 0.01)
	public final sill:Length = 20mm;

	@:Range(min: -3.141592653589793, max: 3.141592653589793)
	public final swing:Angle = 90deg;

	public final finishKind:FinishKind = FinishKind.Matte;
	public final meta:Null<JsonValue>;
	public final extras:Array<JsonValue>;
}

struct DecodeSpec {
	@:Quantity("length", "mm")
	@:Range(min: 50.0, max: 5000.0)
	public final thickness:Float = 150.0;

	@:Range(min: 1, max: 12)
	public final layers:Int = 3;

	@:Default("\"exterior\"")
	public final role:WallRole;

	public final allowedRoles:Array<WallRole>;
}

struct BadQuantityOnInt {
	@:Quantity("length")
	public final count:Int;
}

struct BadRangeOrder {
	@:Range(min: 10.0, max: 5.0)
	public final ratio:Float;
}

struct BadUnknownRef {
	@:Reference("missing_kind")
	public final target:Null<String>;
}

struct MissingQuantityDim {
	public final span:QuantityValue;
}

struct UnannotatedQuantityDefault {
	@:Quantity("length")
	public final span:Float = 100.0;
}

@:Block("service")
struct RenamedService {
	public final header:BlockHeader;

	@:rename("function")
	@:Doc("Entry handler name.")
	public final method:String = "main";

	@:rename("default")
	public final isDefault:Bool = false;

	@:rename("span")
	@:Range(min: 0.5, max: 10.0)
	public final rawSpan:Length = 2m;

	@:rename("gap")
	@:Quantity("length", "mm")
	@:Range(min: 10.0, max: 500.0)
	public final gapMm:Float = 20.0;

	@:rename("role_kind")
	@:Default("\"interior\"")
	public final role:WallRole;

	@:rename("primary")
	@:Reference("package")
	public final primaryPkg:Null<String>;

	@:rename("package")
	public final packages:Array<RenamedPkg>;
}

@:Labels(1)
struct RenamedPkg {
	public final header:BlockHeader;

	@:rename("class")
	@:Choice("core,plugin,tool")
	public final kind:String = "core";

	@:rename("return")
	public final exitCode:Int = 0;

	@:rename("width")
	@:Quantity("length", "mm")
	@:Range(min: 100.0, max: 5000.0)
	public final widthMm:Float = 500.0;
}

@:Block("flat_spec")
struct RenamedFlatSpec {
	@:rename("function")
	public final method:String = "run";

	@:rename("span")
	@:Range(min: 0.1, max: 5.0)
	public final rawSpan:Length = 1m;

	@:rename("class")
	public final role:WallRole;
}

struct BadEmptyRename {
	@:rename("")
	public final a:String;
}

struct BadIdentifierRename {
	@:rename("bad-name")
	public final a:String;
}

struct BadDuplicateRename {
	@:rename("dup")
	public final a:String;
	@:rename("dup")
	public final b:String;
}

struct BadChildDuplicateRename {
	@:rename("item")
	public final a:String;
	@:rename("item")
	public final items:Array<RenamedPkg>;
}

@:test function fromStructAndFromTypeDerivation():Void {
	// 1. Schema.fromType<WallSpec>() infers enum:String choices, doc comments, Int vs Float, bounds, and defaults.
	final schema = Schema.fromType<WallSpec>().unwrap();
	Expect.equal(schema.root, "wall");
	Expect.equal(schema.rule("wall")?.labels ?? -1, 1);

	final thickness = schema.fieldRule("wall", "thickness");
	Expect.that(thickness != null && thickness.type == "quantity:length" && !thickness.required);
	Expect.equal(thickness?.min ?? -1.0, 50.0);
	Expect.equal(thickness?.max ?? -1.0, 5000.0);
	Expect.equal(thickness?.description ?? "", "Total wall thickness.");
	Expect.that(thickness?.fallback?.match(Decimal("150", "mm")) == true);

	final layers = schema.fieldRule("wall", "layers");
	Expect.that(layers != null && layers.type == "Int" && !layers.required);
	Expect.equal(layers?.min ?? -1.0, 1.0);
	Expect.equal(layers?.max ?? -1.0, 12.0);
	Expect.that(layers?.fallback?.match(Decimal("3", "")) == true);

	// enum:String choices inferred automatically without @:Choice!
	final role = schema.fieldRule("wall", "role");
	Expect.equal(role?.type ?? "", "String");
	Expect.equal(role?.values?.join(",") ?? "", "interior,exterior,partition");
	Expect.equal(role?.description ?? "", "Wall classification inferred from raw enum.");
	Expect.that(role?.fallback?.match(Text("exterior")) == true);

	final backupRole = schema.fieldRule("wall", "backupRole");
	Expect.equal(backupRole?.type ?? "", "Null<String>");
	Expect.that(backupRole != null && !backupRole.required && backupRole.fallback == null);
	Expect.equal(backupRole?.values?.join(",") ?? "", "interior,exterior,partition");

	final allowedRoles = schema.fieldRule("wall", "allowedRoles");
	Expect.equal(allowedRoles?.type ?? "", "List<String>");
	Expect.equal(allowedRoles?.values?.join(",") ?? "", "interior,exterior,partition");

	final finish = schema.fieldRule("wall", "finish");
	Expect.equal(finish?.values?.join(",") ?? "", "paint,plaster,brick");

	final rating = schema.fieldRule("wall", "rating");
	Expect.equal(rating?.type ?? "", "Int");

	// 2. Schema.fromStruct(typeInfo<WallSpec>()) is 100% self-contained: enumValues and doc come natively from TypeInfo!
	final fromInfo = Schema.fromStruct(typeInfo<WallSpec>()).unwrap();
	Expect.equal(fromInfo.root, "wall");
	Expect.equal(fromInfo.fieldRule("wall", "thickness")?.type ?? "", "quantity:length");
	Expect.equal(fromInfo.fieldRule("wall", "layers")?.type ?? "", "Int");
	Expect.equal(fromInfo.fieldRule("wall", "finish")?.values?.join(",") ?? "", "paint,plaster,brick");
	Expect.equal(fromInfo.fieldRule("wall", "role")?.values?.join(",") ?? "", "interior,exterior,partition");
	Expect.equal(fromInfo.fieldRule("wall", "backupRole")?.values?.join(",") ?? "", "interior,exterior,partition");
	Expect.equal(fromInfo.fieldRule("wall", "allowedRoles")?.values?.join(",") ?? "", "interior,exterior,partition");
	Expect.equal(fromInfo.fieldRule("wall", "role")?.description ?? "", "Wall classification inferred from raw enum.");
	Expect.equal(fromInfo.fieldRule("wall", "thickness")?.min ?? -1.0, 50.0);
	Expect.equal(StructSchema.exportHxon(StructSchema.fromTypeInfo(typeInfo<WallSpec>()).unwrap()),
		Schema.exportHxon(fromInfo));
	Expect.equal(Schema.exportHxon(fromInfo), Schema.exportHxon(schema));

	// 3. Nested struct annotations (@:Labels on DerivedRoom) and Quantity doc guard work natively from TypeInfo!
	final buildingFromInfo = Schema.fromStruct(typeInfo<DerivedBuilding>()).unwrap();
	Expect.equal(buildingFromInfo.rule("room")?.labels ?? -1, 1);
	Expect.equal(buildingFromInfo.fieldRule("room", "role")?.values?.join(",") ?? "", "interior,exterior,partition");
	// Undocumented Quantity field must NOT inherit std.schema.Quantity's own struct doc; documented one keeps its own doc.
	Expect.that(buildingFromInfo.fieldRule("room", "depth")?.description == null);
	Expect.equal(buildingFromInfo.fieldRule("room", "ceiling")?.description ?? "",
		"Documented quantity field keeps its own doc.");
	final buildingFromType = Schema.fromType<DerivedBuilding>().unwrap();
	Expect.equal(buildingFromType.rule("room")?.labels ?? -1, 1);
	Expect.that(buildingFromType.fieldRule("room", "depth")?.description == null);
	Expect.equal(buildingFromType.fieldRule("room", "ceiling")?.description ?? "",
		"Documented quantity field keeps its own doc.");

	// 4. Native JsonValue -> "Any", closed enum abstract(String), and unit-aware FieldRange derivation from TypeInfo!
	final doorInfo = typeInfo<UnitRangeDoor>();
	final doorSchema = Schema.fromStruct(doorInfo).unwrap();
	Expect.equal(doorSchema.root, "door");
	Expect.equal(doorSchema.rule("door")?.labels ?? -1, 1);
	Expect.equal(doorSchema.fieldRule("door", "finishKind")?.values?.join(",") ?? "", "matte,satin,gloss");
	Expect.equal(doorSchema.fieldRule("door", "meta")?.type ?? "", "Null<Any>");
	Expect.equal(doorSchema.fieldRule("door", "extras")?.type ?? "", "List<Any>");
	Expect.equal(doorSchema.fieldRule("door", "width")?.description ?? "", "Door leaf clear width.");
	Expect.equal(doorSchema.fieldRule("door", "width")?.range?.canonicalUnit ?? "", "m");
	Expect.equal(doorSchema.fieldRule("door", "sill")?.minUnit ?? "", "m");
}

@:test function unitAwareRangesExportAndValidation():Void {
	// 1. Struct-derived unit ranges export with canonicalUnit (`min = 0.4m`, `max = 3m`) and round-trip losslessly!
	final doorSchema = Schema.fromStruct(typeInfo<UnitRangeDoor>()).unwrap();
	final exported = Schema.exportHxon(doorSchema);
	Expect.that(exported.contains("min = 0.4m"));
	Expect.that(exported.contains("max = 3m"));
	Expect.that(exported.contains("min = 0.01m"));
	final reparsed = Schema.parse(exported).unwrap();
	Expect.equal(Schema.exportHxon(reparsed), exported);
	Expect.equal(reparsed.fieldRule("door", "width")?.range?.canonicalUnit ?? "", "m");
	Expect.equal(reparsed.fieldRule("door", "width")?.range?.min ?? -1.0, 0.4);
	Expect.equal(reparsed.fieldRule("door", "width")?.range?.max ?? -1.0, 3.0);
	Expect.equal(reparsed.fieldRule("door", "sill")?.minUnit ?? "", "m");

	// Validate reparsed unit-aware schema under BOTH Units.metricMm() and Units.si()!
	final okDoc =
		Document.parse('door "Entry" { width = 900mm sill = 15mm swing = 45deg finishKind = "matte" extras = [] }')
		.unwrap();
	final lowDoc =
		Document.parse('door "Entry" { width = 300mm sill = 15mm swing = 45deg finishKind = "matte" extras = [] }')
		.unwrap();
	final highDoc =
		Document.parse('door "Entry" { width = 3500mm sill = 15mm swing = 45deg finishKind = "matte" extras = [] }')
		.unwrap();
	final lowSillDoc =
		Document.parse('door "Entry" { width = 900mm sill = 5mm swing = 45deg finishKind = "matte" extras = [] }')
		.unwrap();
	for (ctx in [Units.metricMm(), Units.si()]) {
		Expect.that(reparsed.validate(okDoc, ctx, HxonPath.blockPath).isOk());
		Expect.that(reparsed.validate(lowDoc, ctx, HxonPath.blockPath).isErr());
		Expect.that(reparsed.validate(highDoc, ctx, HxonPath.blockPath).isErr());
		Expect.that(reparsed.validate(lowSillDoc, ctx, HxonPath.blockPath).isErr());
	}

	// 2. Hand-authored `.schema.hxon` with `min = 400mm` / `max = 3000mm`, mixed units, negative units, and plain numbers!
	final handAuthored =
		Schema.parse('schema "panel" {
  block "panel" {
    field "width" { type = "quantity:length" min = 400mm max = 3000mm }
    field "height" { type = "quantity:length" min = 400mm max = 3m }
    field "angle" { type = "quantity:angle" min = -90deg max = 90deg }
    field "count" { type = "Int" min = 0 max = 100 }
  }
}')
		.unwrap();
	final handExported = Schema.exportHxon(handAuthored);
	Expect.that(handExported.contains("min = 400mm"));
	Expect.that(handExported.contains("max = 3000mm"));
	Expect.that(handExported.contains("max = 3m"));
	Expect.that(handExported.contains("min = -90deg"));
	Expect.equal(Schema.exportHxon(Schema.parse(handExported).unwrap()), handExported);

	final validPanel = Document.parse('panel { width = 1.2m height = 2400mm angle = -45deg count = 10 }').unwrap();
	final badWidth = Document.parse('panel { width = 0.2m height = 2400mm angle = 0deg count = 10 }').unwrap();
	final badHeight = Document.parse('panel { width = 1m height = 3500mm angle = 0deg count = 10 }').unwrap();
	final badAngle = Document.parse('panel { width = 1m height = 2m angle = -120deg count = 10 }').unwrap();
	final badCount = Document.parse('panel { width = 1m height = 2m angle = 0deg count = 101 }').unwrap();
	for (ctx in [Units.metricMm(), Units.si()]) {
		Expect.that(handAuthored.validate(validPanel, ctx, HxonPath.blockPath).isOk());
		Expect.that(handAuthored.validate(badWidth, ctx, HxonPath.blockPath).isErr());
		Expect.that(handAuthored.validate(badHeight, ctx, HxonPath.blockPath).isErr());
		Expect.that(handAuthored.validate(badAngle, ctx, HxonPath.blockPath).isErr());
		Expect.that(handAuthored.validate(badCount, ctx, HxonPath.blockPath).isErr());
	}

	// 3. Reject unit on non-quantity field and mismatched dimension in unit bound.
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "Int" min = 5mm } } }').isErr());
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "Float" max = 2m } } }').isErr());
	final mismatchedDim =
		Schema.parse('schema "a" { block "a" { field "x" { type = "quantity:length" min = 10deg max = 90deg } } }')
		.unwrap();
	Expect.that(mismatchedDim.validate(Document.parse('a { x = 500mm }').unwrap(), Units.metricMm(),
		HxonPath.blockPath).isErr());
}

@:test function exportHxonRoundTripAndDeterminism():Void {
	final schema = Schema.fromType<WallSpec>().unwrap();
	final exported = Schema.exportHxon(schema);
	Expect.equal(exported, schema.toHxon());
	// Canonical formatting: Document.format() changes nothing.
	Expect.equal(Document.parse(exported).unwrap().format().unwrap().source, exported);
	// Round-trip: Schema.parse(exported) succeeds and re-exports identically!
	final reparsed = Schema.parse(exported).unwrap();
	Expect.equal(Schema.exportHxon(reparsed), exported);
	Expect.equal(reparsed.root, "wall");
	Expect.equal(reparsed.rule("wall")?.labels ?? -1, 1);
	Expect.equal(reparsed.fieldRule("wall", "thickness")?.min ?? -1.0, 50.0);
	Expect.equal(reparsed.fieldRule("wall", "thickness")?.max ?? -1.0, 5000.0);
	Expect.equal(reparsed.fieldRule("wall", "role")?.values?.join(",") ?? "", "interior,exterior,partition");

	// Multi-block hierarchy export + round-trip!
	final buildingSchema = Schema.fromType<DerivedBuilding>().unwrap();
	final buildingExported = Schema.exportHxon(buildingSchema);
	Expect.equal(buildingSchema.kinds().join(","), "building,material,room");
	final buildingReparsed = Schema.parse(buildingExported).unwrap();
	Expect.equal(Schema.exportHxon(buildingReparsed), buildingExported);
	Expect.equal(buildingReparsed.fieldRule("room", "floorMaterial")?.type ?? "", "Null<reference:material>");
	Expect.equal(buildingReparsed.fieldRule("room", "role")?.values?.join(",") ?? "", "interior,exterior,partition");

	// Complex default expression formatting (comparison precedence + conditionals + `#id.field`).
	final complex =
		Schema.parse('schema "a" {
  block "a" {
    field "x" { type = "Int" default = 2 * (1 + 3) min = 0 max = 100 }
    field "y" { type = "Bool" default = (1 < 2) == true }
    field "z" { type = "Int" default = if (#ref.x > 1) #ref.x - (3 - 1) else -5 }
  }
}')
		.unwrap();
	final complexText = Schema.exportHxon(complex);
	Expect.equal(Schema.exportHxon(Schema.parse(complexText).unwrap()), complexText);
}

@:test function typedStructBindingAndValidation():Void {
	final ctx = Units.metricMm();

	// 1. Flat headerless struct binding with zero hand-written `.schema.hxon`!
	final wallSource = 'wall "North" #n1 { thickness = 200mm layers = 4 allowedRoles = ["interior", "exterior"] }';
	final boundWall = Hxon.bindStruct<WallSpec>(wallSource, ctx).unwrap();
	Expect.equal(boundWall.value.thickness, 200.0);
	Expect.equal(boundWall.value.layers, 4);
	Expect.that(boundWall.value.role == WallRole.Exterior);
	Expect.that(boundWall.value.rating == FireRating.OneHour);
	Expect.equal(boundWall.value.finish, "plaster");
	Expect.that(boundWall.value.insulated);
	Expect.that(boundWall.value.note == null && boundWall.value.backupRole == null);
	Expect.equal(boundWall.value.allowedRoles.length, 2);
	Expect.that(boundWall.value.allowedRoles[0] == WallRole.Interior);
	// FieldProvenance works seamlessly on struct-derived schemas!
	final wallBlock = boundWall.document.roots[0];
	Expect.that(boundWall.fieldProvenance(wallBlock, "thickness")?.match(Explicit(_)) == true);
	Expect.that(boundWall.fieldProvenance(wallBlock, "role")?.match(SchemaDefault(_)) == true);
	Expect.that(boundWall.fieldProvenance(wallBlock, "note") == null);
	// Lossless edit on bound struct!
	final thickField = wallBlock.field("thickness");
	if (thickField == null) throw Exception("Missing thickness");
	final editedWall = boundWall.edit([{field: thickField, value: Number(250.0, "length")}]).unwrap();
	Expect.equal(editedWall.value.thickness, 250.0);
	Expect.that(editedWall.document.source.contains("thickness = 250mm"));

	// Validation errors: Float into Int, out-of-range, invalid enum:String, invalid enum:Int, wrong labels!
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { layers = 2.5 allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { thickness = 10mm allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { thickness = 9m allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { layers = 0 allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { layers = 99 allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { role = "bogus" allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall "North" { rating = 45 allowedRoles = [] }', ctx).isErr());
	Expect.that(Hxon.bindStruct<WallSpec>('wall { allowedRoles = [] }', ctx).isErr());

	// 2. Multi-block hierarchy struct binding with `#id` refs, `#id.field` formulas, and zero hand-written schema!
	final buildingSource =
		'building #b1 {
  width = 10m
  material #oak { color = "#c19a6b" }
  room "Living" #living { width = 5m floorMaterial = #oak role = "interior" }
  room "Kitchen" #kitchen { width = #b1.width - #living.width role = "interior" }
}';
	final boundBuilding = Hxon.bindStruct<DerivedBuilding>(buildingSource, ctx).unwrap();
	Expect.equal(boundBuilding.value.width, 10000.0);
	Expect.equal(boundBuilding.value.material[0].color, "#c19a6b");
	Expect.equal(boundBuilding.value.room[0].width.value, 5000.0);
	Expect.equal(boundBuilding.value.room[0].depth.amount, 4000.0);
	Expect.equal(boundBuilding.value.room[0].floorMaterial ?? "", "oak");
	Expect.equal(boundBuilding.value.room[1].width.value, 5000.0);
	Expect.that(boundBuilding.value.room[1].floorMaterial == null);
	// Wrong reference kind caught automatically!
	final badRef =
		'building #b1 {
  material #oak {}
  room "Living" #living { width = 5m floorMaterial = #b1 role = "interior" }
}';
	Expect.that(Hxon.bindStruct<DerivedBuilding>(badRef, ctx).isErr());
	// Diagnostics work on derived schema too!
	final diagDoc =
		Document.parse('building #b1 {
  width = 500mm
  material #oak {}
  room "Living" #living { width = 100mm floorMaterial = #gone role = "bogus" }
}')
		.unwrap();
	final problems = Schema.fromType<DerivedBuilding>().unwrap().diagnose(diagDoc, ctx, HxonPath.blockPath);
	Expect.that(problems.length >= 3);

	// 3. Multi-file bindStructWithImports resolves imported blocks and #id refs without a separate schema!
	final kitSource = 'material #oak { color = "#c19a6b" }';
	final importedSource =
		'building #b1 {
  width = 10m
  import "kit.hxon"
  room "Living" #living { width = 5m floorMaterial = #oak role = "interior" }
}';
	final boundImported = Hxon.bindStructWithImports<DerivedBuilding>(importedSource,
		target -> target == "kit.hxon" ? Ok(kitSource) : Err('Missing $target'), ctx).unwrap();
	Expect.equal(boundImported.value.material.length, 1);
	Expect.equal(boundImported.value.material[0].color, "#c19a6b");
	Expect.equal(boundImported.value.room[0].floorMaterial ?? "", "oak");

	// Hxon.decode<T> works directly with derived schema, @:Quantity, @:Range, defaults, and enum:String!
	final decoded = Hxon.decode<DecodeSpec>('DecodeSpec { thickness = 300mm allowedRoles = ["partition"] }',
		null, ctx).unwrap();
	Expect.equal(decoded.thickness, 300.0);
	Expect.equal(decoded.layers, 3);
	Expect.that(decoded.role == WallRole.Exterior);
	Expect.that(decoded.allowedRoles[0] == WallRole.Partition);
	Expect.that(Hxon.decode<DecodeSpec>('DecodeSpec { thickness = 10mm allowedRoles = [] }', null, ctx).isErr());
	Expect.that(Hxon.decode<DecodeSpec>('DecodeSpec { role = "invalid" allowedRoles = [] }', null, ctx).isErr());
}

@:test function structSchemaDiagnostics():Void {
	Expect.that(Schema.fromType<BadQuantityOnInt>().isErr());
	Expect.that(Schema.fromType<BadRangeOrder>().isErr());
	Expect.that(Schema.fromType<BadUnknownRef>().isErr());
	Expect.that(Schema.fromType<MissingQuantityDim>().isErr());
	Expect.that(Schema.fromType<UnannotatedQuantityDefault>().isErr());
	// Invalid schema range clauses in `.schema.hxon` are also rejected cleanly.
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "String" min = 1 } } }').isErr());
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "Int" min = 10 max = 5 } } }').isErr());
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "Int" min = 5 default = 2 } } }').isErr());
	// Invalid @:rename annotations are rejected cleanly (duplicate checks tested via fromStruct since JsonSchema catches them at compile time).
	Expect.that(Schema.fromStruct(typeInfo<BadEmptyRename>()).isErr());
	Expect.that(Schema.fromStruct(typeInfo<BadIdentifierRename>()).isErr());
	Expect.that(Schema.fromStruct(typeInfo<BadDuplicateRename>()).isErr());
	Expect.that(Schema.fromStruct(typeInfo<BadChildDuplicateRename>()).isErr());
	Expect.that(Schema.fromType<BadEmptyRename>().isErr());
	Expect.that(Schema.fromType<BadIdentifierRename>().isErr());
}

@:test function renameAnnotationSchemaExportAndBinding():Void {
	// 1. Both Schema.fromType<T>() and Schema.fromStruct(typeInfo<T>()) natively honor @:rename on scalars and child block arrays.
	final fromType = Schema.fromType<RenamedService>().unwrap();
	final fromInfo = Schema.fromStruct(typeInfo<RenamedService>()).unwrap();
	Expect.equal(fromType.root, "service");
	Expect.equal(fromType.kinds().join(","), "service,package");
	Expect.equal(fromInfo.kinds().join(","), "service,package");
	Expect.equal(fromType.rule("service")?.children?.join(",") ?? "", "package");
	Expect.equal(fromType.rule("package")?.labels ?? -1, 1);

	// Scalar renamed fields appear under their external @:rename names, never their Haxe field names.
	Expect.that(fromType.fieldRule("service", "method") == null);
	Expect.that(fromType.fieldRule("service", "packages") == null);
	Expect.equal(fromType.fieldRule("service", "function")?.type ?? "", "String");
	Expect.equal(fromType.fieldRule("service", "function")?.description ?? "", "Entry handler name.");
	Expect.equal(fromType.fieldRule("service", "default")?.type ?? "", "Bool");
	Expect.equal(fromType.fieldRule("service", "span")?.type ?? "", "quantity:length");
	Expect.equal(fromType.fieldRule("service", "span")?.range?.canonicalUnit ?? "", "m");
	Expect.equal(fromType.fieldRule("service", "gap")?.type ?? "", "quantity:length");
	Expect.equal(fromType.fieldRule("service", "role_kind")?.values?.join(",") ?? "", "interior,exterior,partition");
	Expect.equal(fromType.fieldRule("service", "primary")?.type ?? "", "Null<reference:package>");

	// Child block renamed fields appear under their external @:rename names.
	Expect.that(fromType.fieldRule("package", "kind") == null);
	Expect.that(fromType.fieldRule("package", "exitCode") == null);
	Expect.that(fromType.fieldRule("package", "widthMm") == null);
	Expect.equal(fromType.fieldRule("package", "class")?.values?.join(",") ?? "", "core,plugin,tool");
	Expect.equal(fromType.fieldRule("package", "return")?.type ?? "", "Int");
	Expect.equal(fromType.fieldRule("package", "width")?.type ?? "", "quantity:length");

	// 2. Schema.exportHxon produces identical canonical output for fromType and fromStruct and round-trips cleanly.
	final exported = Schema.exportHxon(fromType);
	Expect.equal(Schema.exportHxon(fromInfo), exported);
	Expect.that(exported.contains('children = ["package"]'));
	Expect.that(exported.contains('field "function"'));
	Expect.that(exported.contains('block "package"'));
	Expect.that(exported.contains('field "class"'));
	Expect.that(exported.contains('field "return"'));
	final reparsed = Schema.parse(exported).unwrap();
	Expect.equal(Schema.exportHxon(reparsed), exported);

	// 3. Hxon.bindStruct<T> binds renamed scalar fields, quantity fields, #id references, and renamed child block arrays.
	final ctx = Units.metricMm();
	final source =
		'service #svc {
  function = "serve"
  default = true
  span = 3m
  gap = 45mm
  role_kind = "exterior"
  primary = #core
  package "Core" #core { class = "plugin" return = 7 width = 1.2m }
  package "Tool" #tool { width = #core.width * 2 }
}';
	final bound = Hxon.bindStruct<RenamedService>(source, ctx).unwrap();
	Expect.equal(bound.value.method, "serve");
	Expect.that(bound.value.isDefault);
	Expect.equal(bound.value.rawSpan.toM(), 3.0);
	Expect.equal(bound.value.gapMm, 45.0);
	Expect.that(bound.value.role == WallRole.Exterior);
	Expect.equal(bound.value.primaryPkg ?? "", "core");
	Expect.equal(bound.value.packages.length, 2);
	Expect.equal(bound.value.packages[0].kind, "plugin");
	Expect.equal(bound.value.packages[0].exitCode, 7);
	Expect.equal(bound.value.packages[0].widthMm, 1200.0);
	Expect.equal(bound.value.packages[1].kind, "core");
	Expect.equal(bound.value.packages[1].exitCode, 0);
	Expect.equal(bound.value.packages[1].widthMm, 2400.0);

	// Provenance and lossless editing work on renamed fields.
	final svcBlock = bound.document.roots[0];
	Expect.that(bound.fieldProvenance(svcBlock, "function")?.match(Explicit(_)) == true);
	final pkgTool = bound.document.byId("tool");
	if (pkgTool == null) throw Exception("Missing #tool");
	Expect.that(bound.fieldProvenance(pkgTool, "class")?.match(SchemaDefault(_)) == true);
	final gapField = svcBlock.field("gap");
	if (gapField == null) throw Exception("Missing gap");
	final edited = bound.edit([{field: gapField, value: Number(80.0, "length")}]).unwrap();
	Expect.equal(edited.value.gapMm, 80.0);
	Expect.that(edited.document.source.contains("gap = 80mm"));

	// Validation catches errors on renamed fields and references to renamed child block kinds.
	Expect.that(Hxon.bindStruct<RenamedService>('service { gap = 2mm }', ctx).isErr());
	Expect.that(Hxon.bindStruct<RenamedService>('service #s { primary = #s }', ctx).isErr());
	Expect.that(Hxon.bindStruct<RenamedService>('service { package "P" { class = "bogus" } }', ctx).isErr());

	// 4. Hxon.bindStructWithImports<T> imports renamed child blocks from another file.
	final pkgKit = 'package "Shared" #shared { class = "tool" return = 2 width = 800mm }';
	final importSource =
		'service #svc {
  import "kit.hxon"
  primary = #shared
}';
	final boundImport = Hxon.bindStructWithImports<RenamedService>(importSource,
		target -> target == "kit.hxon" ? Ok(pkgKit) : Err('Missing $target'), ctx).unwrap();
	Expect.equal(boundImport.value.primaryPkg ?? "", "shared");
	Expect.equal(boundImport.value.packages.length, 1);
	Expect.equal(boundImport.value.packages[0].kind, "tool");
	Expect.equal(boundImport.value.packages[0].exitCode, 2);
	Expect.equal(boundImport.value.packages[0].widthMm, 800.0);

	// 5. Hxon.bindDocument<T> works with the reparsed schema on renamed structs.
	final parsedDoc = Document.parse(source).unwrap();
	final boundDoc = Hxon.bindDocument<RenamedService>(parsedDoc, reparsed, ctx, HxonPath.blockPath).unwrap();
	Expect.equal(boundDoc.value.method, "serve");
	Expect.equal(boundDoc.value.packages[0].kind, "plugin");

	// 6. Hxon.decode<T> and Hxon.encode<T> round-trip flat structs with @:rename and physical quantities.
	final flatSource = 'flat_spec { function = "dispatch" span = 2.5m class = "partition" }';
	final decoded = Hxon.decode<RenamedFlatSpec>(flatSource, null, Units.si()).unwrap();
	Expect.equal(decoded.method, "dispatch");
	Expect.equal(decoded.rawSpan.toM(), 2.5);
	Expect.that(decoded.role == WallRole.Partition);
	final encoded = Hxon.encode<RenamedFlatSpec>(decoded, null, Units.si()).unwrap();
	Expect.that(encoded.contains('function = "dispatch"'));
	Expect.that(encoded.contains('class = "partition"'));
	final redecoded = Hxon.decode<RenamedFlatSpec>(encoded, null, Units.si()).unwrap();
	Expect.equal(redecoded.method, "dispatch");
	Expect.equal(redecoded.rawSpan.toM(), 2.5);
	Expect.that(redecoded.role == WallRole.Partition);
}

typedef RecordMark = {u:Int, v:Null<Float>}
struct RecordPoint {
	public final x:Float;
	public final y:Float;
	public final z:Null<Float>;
}
struct RecordHost {
	public final at:RecordPoint;
	public final mark:RecordMark;
	public final marks:Array<RecordMark>;
	public final spare:Null<RecordMark>;
	public final nested:{inner:{a:Int, b:Null<Int>}, note:String};
}

@:test function bindStructTypedefAndAnonymousRecordFields():Void {
	final schema = Schema.fromType<RecordHost>().unwrap();
	Expect.that(schema.fieldRule("RecordHost", "mark")?.type == "Record");
	Expect.that(schema.fieldRule("RecordHost", "marks")?.type == "List<Record>");
	Expect.that(schema.fieldRule("RecordHost", "spare")?.type == "Null<Record>");
	Expect.that(schema.fieldRule("RecordHost", "nested")?.type == "Record");

	final bound =
		Hxon.bindStruct<RecordHost>('RecordHost {
		at = { x = 1, y = 2 }
		mark = { u = 3 }
		marks = [{ u = 4, v = 0.5 }, { u = 5 }]
		nested = { inner = { a = 6 }, note = "n" }
	}')
		.unwrap().value;
	Expect.that(bound.at.x == 1 && bound.at.z == null);
	Expect.that(bound.mark.u == 3 && bound.mark.v == null);
	Expect.that(bound.marks.length == 2 && bound.marks[0].v == 0.5 && bound.marks[1].v == null);
	Expect.that(bound.spare == null);
	Expect.that(bound.nested.inner.a == 6 && bound.nested.inner.b == null && bound.nested.note == "n");
}

/** Why `bindStruct` refuses these two inline records, or the empty string when it binds them. */
function inlineRefusal(mark:String, at:String):String {
	final source = 'RecordHost { at = $at mark = $mark marks = [] nested = { inner = { a = 1 }, note = "" } }';
	return switch Hxon.bindStruct<RecordHost>(source) {
		case Ok(_): "";
		case Err(message): message;
	}
}

@:test function bindStructRefusesIncompleteInlineRecords():Void {
	final point = "{ x = 1, y = 2 }";
	Expect.equal(inlineRefusal("{ u = 1 }", point), "");
	Expect.that(inlineRefusal("{ v = 1 }", point).contains("Missing field RecordHost.mark.u"));
	Expect.that(inlineRefusal("{ u = 1 }", "{ x = 1 }").contains("Missing field RecordHost.at.y"));
	Expect.that(inlineRefusal("{ u = 1, w = null }", point).contains("Unmapped field RecordHost.mark.w"));
}

typedef Reach = {
	final d:Length;
	final spin:Null<Angle>;
}
struct Offset {
	public final x:Int;
	public final y:Int = 7;
	public final z:Null<Int> = 3;
	public final by:Length = 5mm;
	public final label:String = "origin";
}
typedef Link = {
	final span:Length;
	final next:Array<Link>;
}
struct ReachHost {
	public final at:Offset;
	public final spots:Array<Offset>;
	public final reach:Reach;
	public final reaches:Array<Reach>;
	public final spare:Null<Reach>;
	public final nested:{inner:{d:Length}, all:Array<Length>};
}
struct LinkHost {
	public final link:Link;
}
typedef Headed = {
	final header:BlockHeader;
	final d:Length;
}
struct HeadedHost {
	public final items:Array<Headed>;
}

function reachSource(at:String, reach:String):String
	return 'ReachHost { at = $at spots = [{ x = 2 }, { x = 3, y = 0, z = null, by = 1m, label = "" }] reach = $reach '
		+ 'reaches = [{ d = 2cm, spin = 90deg }] nested = { inner = { d = 3m }, all = [1mm, 1in] } }';

@:test function bindStructFillsOmittedInlineDefaults():Void {
	final bound = Hxon.bindStruct<ReachHost>(reachSource("{ x = 1 }", "{ d = 1m }")).unwrap().value;
	Expect.that(bound.at.y == 7 && bound.at.z == 3 && bound.at.label == "origin");
	Expect.equal(bound.at.by.toM(), 0.005);
	Expect.that(bound.spots[0].y == 7 && bound.spots[0].z == 3);
	Expect.that(bound.spots[1].y == 0 && bound.spots[1].z == null && bound.spots[1].label == "");
	Expect.equal(bound.spots[1].by.toM(), 1.0);
	switch Hxon.bindStruct<ReachHost>(reachSource("{ y = 1 }", "{ d = 1m }")) {
		case Ok(_): Expect.that(false);
		case Err(message): Expect.that(message.contains("Missing field ReachHost.at.x"));
	}
}

@:test function bindStructQuantitiesInAnonymousRecords():Void {
	final bound = Hxon.bindStruct<ReachHost>(reachSource("{ x = 1 }", "{ d = 1m }")).unwrap().value;
	Expect.equal(bound.reach.d.toM(), 1.0);
	Expect.that(bound.reach.spin == null && bound.spare == null);
	Expect.equal(bound.reaches[0].d.toM(), 0.02);
	Expect.equal(bound.nested.inner.d.toM(), 3.0);
	Expect.equal(bound.nested.all[1].toM(), 0.0254);
	for (refused in ["{ d = 1s }", "{ d = 1 }", "{ spin = 1rad }", "{ d = 1m, e = 1 }"])
		Expect.that(Hxon.bindStruct<ReachHost>(reachSource("{ x = 1 }", refused)).isErr());
}

@:test function recursiveTypedefRecordsAreDescribedOnce():Void {
	final link = typeInfo<LinkHost>().fields[0];
	// A structure's fields are listed by name.
	Expect.equal(link.fields[1].quantity?.dimension ?? "", "length");
	final next = link.fields[0].arguments[0];
	Expect.that(next.recursive && next.fields.length == 0 && next.type == link.type);
	Expect.equal(Schema.fromStruct(typeInfo<LinkHost>()).unwrap().fieldRule("LinkHost", "link")?.type ?? "", "Record");
}

@:test function typedefRecordsWithHeadersAreFieldsNotChildBlocks():Void {
	final schema = Schema.fromStruct(typeInfo<HeadedHost>()).unwrap();
	Expect.equal(schema.kinds().join(","), "HeadedHost");
	Expect.equal(schema.fieldRule("HeadedHost", "items")?.type ?? "", "List<Record>");
}
