import std.document.Document;
import std.expression.Units;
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

enum WallRole:String {
	Interior = "interior";
	Exterior = "exterior";
	Partition = "partition";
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

	@:Reference("material")
	public final floorMaterial:Null<String>;

	public final role:WallRole;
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

	// 2. Schema.fromStruct(typeInfo<WallSpec>()) and StructSchema.fromTypeInfo work from TypeInfo directly too.
	final fromInfo = Schema.fromStruct(typeInfo<WallSpec>()).unwrap();
	Expect.equal(fromInfo.root, "wall");
	Expect.equal(fromInfo.fieldRule("wall", "thickness")?.type ?? "", "quantity:length");
	Expect.equal(fromInfo.fieldRule("wall", "layers")?.type ?? "", "Int");
	Expect.equal(fromInfo.fieldRule("wall", "finish")?.values?.join(",") ?? "", "paint,plaster,brick");
	Expect.equal(fromInfo.fieldRule("wall", "thickness")?.min ?? -1.0, 50.0);
	Expect.equal(StructSchema.exportHxon(StructSchema.fromTypeInfo(typeInfo<WallSpec>()).unwrap()),
		Schema.exportHxon(fromInfo));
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
}
