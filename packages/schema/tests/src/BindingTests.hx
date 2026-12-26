import std.document.Block;
import std.expression.Context;
import std.expression.Units;
import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.Quantity;
import std.schema.Schema;
import std.test.Expect;
import std.units.Angle;
import std.units.Area;
import std.units.Length;
import std.units.Power;
import std.units.Torque;

struct BoundRoom {
	public final header:BlockHeader;
	public final width:Quantity;
	public final depth:Quantity;
	public final origin:Null<Array<Quantity>>;
}
struct BoundHouse {
	public final header:BlockHeader;
	public final width:Quantity;
	public final room:Array<BoundRoom>;
}

function housePath(b:Block):String return b.kind == "Building" ? "building" : "room." + b.labels[0].toLowerCase();

@:test function bindHouse():Void {
	final schema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final source = Embed.text("../../../document/examples/house.hxon").replace("8000mm", "8m // exterior");
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	ctx.units.set("m", {factor: 1000.0, dimension: "length"});
	final bound = Hxon.bind<BoundHouse>(source, schema, ctx, housePath).unwrap();
	final root = bound.value;
	Expect.equal(root.header.labels[0], "Riverside");
	Expect.that(root.header.id == "a1" && root.room[1].header.id == "b2");
	Expect.that(root.room[1].width.amount == 3000 && root.room[1].width.dimension == "length");
	Expect.that(root.room[0].depth.amount == 4000 && root.room[1].origin == null);
	final origin = root.room[0].origin;
	Expect.that(origin != null && origin[1].dimension == "length");
	Expect.that(bound.owner("room.living.depth") == bound.document.byId("b1"));
	Expect.that(bound.owner("room.living.missing") == null);
	final refs = bound.model.dependencies("room.kitchen.width");
	Expect.that(bound.owner(refs[1]) == bound.document.byId("b1"));
	final width = bound.document.roots[0].fields[0];
	final edit = bound.edit([{field: width, value: Number(10000, "length")}]).unwrap();
	var projected = false;
	final changes = [{field: width, value: std.expression.Value.Number(10000, "length")}];
	final fast = bound.editProjected(changes, model -> {
		projected = model.evaluatedKeys().contains("room.kitchen.width") && model.reusedKeys().length > 0;
		return edit.value;
	}).unwrap();
	Expect.that(projected && fast.document.source == edit.document.source);
	Expect.that(fast.owner("room.living.depth") == fast.document.byId("b1"));
	final fallback = bound.editProjected(changes, _ -> null).unwrap();
	Expect.that(fallback.value.room[1].width.amount == 5000);
	Expect.equal(edit.document.source, source.replace("8m //", "10m //"));
	Expect.that(edit.value.room[1].width.amount == 5000 && edit.value.room[1].header.id == "b2");
	Expect.that(edit.edit([{field: width, value: Number(12000, "length")}]).isErr());
	Expect.that(bound.edit([{field: width, value: Number(3, "time")}]).isErr());
	final formula = bound.document.roots[0].children[1].fields[0];
	Expect.that(bound.edit([{field: formula, value: Number(10, "length")}]).isErr());
	Expect.equal(bound.document.source, source);
}

struct Leaf {
	public final header:BlockHeader;
	public final active:Bool;
}
struct Branch {
	public final header:BlockHeader;
	public final leaf:Array<Leaf>;
}
struct Scene {
	public final header:BlockHeader;
	public final title:String;
	public final divisor:Int;
	public final ratio:Float;
	public final branch:Array<Branch>;
	public final leaf:Array<Leaf>;
}

function nodePath(block:Block):String return block.id ?? "scene";

@:test function hierarchy():Void {
	final schema =
		Schema.parse('schema "Scene" {
  block "Scene" {
    children=["branch","leaf"]
    field "title" { type="String" }
    field "divisor" { type="Int" }
    field "ratio" { type="Float" }
  }
  block "branch" { children=["leaf"] }
  block "leaf" { field "active" { type="Bool" } }
 }')
		.unwrap();
	final source =
		'Scene {
   title="night" divisor=2 ratio=10/scene.divisor
   branch "same" #a { leaf "nested" #d { active=true } }
   leaf "top" #c { active=d.active }
   branch "same" #b {}
 }';
	final bound = Hxon.bind<Scene>(source, schema, new Context(), nodePath).unwrap();
	Expect.that(bound.value.header.id == null && bound.value.header.labels.length == 0);
	Expect.that(bound.value.branch[0].header.id == "a" && bound.value.branch[1].header.id == "b");
	Expect.equal(bound.value.branch[1].leaf.length, 0);
	Expect.equal(bound.value.leaf[0].header.kind, "leaf");
	Expect.that(bound.value.leaf[0].active);
	final title = bound.document.roots[0].fields[0];
	final divisor = bound.document.roots[0].fields[1];
	final active = bound.document.roots[0].children[0].children[0].fields[0];
	final changed = bound.edit([{field: active, value: Boolean(false)},
		{field: title, value: Text('a "quote" 🌙')}]).unwrap();
	Expect.that(!changed.value.leaf[0].active && !changed.value.branch[0].leaf[0].active);
	Expect.equal(changed.value.title, 'a "quote" 🌙');
	Expect.that(changed.document.source.find("active=d.active") != null);
	Expect.that(bound.edit([{field: title, value: Text("new")}, {field: divisor, value: Number(0, "")}]).isErr());
	Expect.equal(bound.document.source, source);
	Expect.that(bound.value.ratio == 5 && bound.value.title == "night");
	Expect.that(Hxon.bind<Scene>(source, schema, new Context(), b -> b.kind).isErr());
}

struct OnlyHeader {
	public final header:BlockHeader;
}

@:test function ambiguousBindings():Void {
	for (fields in [
		'field "header" { type="String" required=false }',
		'children=["A","A"]',
		'children=["A"] field "A" { type="Bool" required=false }'
	]) {
		final schema = Schema.parse('schema "A" { block "A" { $fields } }').unwrap();
		Expect.that(Hxon.bind<OnlyHeader>("A {}", schema, new Context(), nodePath).isErr());
	}
	final schema = Schema.parse('schema "A" { block "A" { field "x" { type="Int" } } }').unwrap();
	Expect.that(Hxon.bind<OnlyHeader>("A { x=1 }", schema, new Context(), nodePath).isErr());
}

@:test function structuralHouse():Void {
	final schema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final source = Embed.text("../../../document/examples/house.hxon").replace("room.living.width",
		"room /* living */ . living.width // room.living.width");
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	final bound = Hxon.bind<BoundHouse>(source, schema, ctx, housePath).unwrap();
	final root = bound.document.roots[0];
	final living = root.children[0];
	final renamed = bound.restructure([Rename(living, 0, "Study")]).unwrap();
	Expect.equal(renamed.document.source,
		source.replace('"Living"', '"Study"').replace(". living.width", ". study.width"));
	Expect.that(renamed.value.room[0].header.id == "b1" && renamed.value.room[1].width.amount == 3000);
	Expect.equal(renamed.model.dependencies("room.kitchen.width")[1], "room.study.width");
	Expect.that(bound.restructure([Delete(living)]).isErr());
	Expect.that(bound.restructure([Rename(living, 0, "Kitchen")]).isErr());
	final added = bound.restructure([Insert(root, 'room "Study" #b3 { width = room.living.width }')]).unwrap();
	Expect.that(added.value.room[2].header.id == "b3" && added.value.room[2].depth.amount == 4000);
	Expect.equal(added.restructure([Delete(added.document.roots[0].children[2])]).unwrap().document.source, source);
	Expect.that(added.restructure([Delete(living)]).isErr());
	Expect.that(bound.restructure([Insert(root, 'room "X" #b1 { width=4mm }')]).isErr());
	Expect.that(bound.restructure([Insert(root, 'room "X" #b4 { width=true }')]).isErr());
	Expect.equal(bound.restructure([Delete(living), Delete(root.children[1])]).unwrap().value.room.length, 0);
	Expect.equal(bound.document.source, source);
}

struct Garden {
	public final header:BlockHeader;
	public final leaf:Array<Leaf>;
	public final visible:Bool;
}

@:test function schemaReferenceProtection():Void {
	final schema =
		Schema.parse('schema "Garden" {
   block "Garden" {
     children=["leaf"]
     field "visible" { type="Bool" default=first.active }
   }
   block "leaf" { labels=1 field "active" { type="Bool" } }
 }')
		.unwrap();
	final source = 'Garden { leaf "first" #ab { active=true } leaf "second" #bc { active=false } }';
	final bound = Hxon.bind<Garden>(source, schema, new Context(),
		b -> b.kind == "Garden" ? "garden" : b.labels[0]).unwrap();
	final root = bound.document.roots[0];
	final first = root.children[0];
	final second = root.children[1];
	Expect.that(bound.value.visible);
	Expect.that(bound.restructure([Rename(first, 0, "second"), Rename(second, 0, "first")]).isErr());
	Expect.that(bound.restructure([Delete(first), Insert(root, 'leaf "first" #ca { active=false }')]).isErr());
	Expect.that(bound.restructure([Insert(root, 'leaf "first" #ca { active=false }')]).isErr());
	Expect.that(bound.restructure([Insert(root, 'leaf #ca { active=false }')]).isErr());
	final replaced = bound.restructure([Delete(second),
		Insert(root, 'leaf "third" #ca { active=first.active }')]).unwrap();
	Expect.that(replaced.value.visible && replaced.value.leaf[1].active && replaced.value.leaf[1].header.id == "ca");
	Expect.equal(bound.document.source, source);
}

@:test function incrementalHouse():Void {
	final schema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final source = Embed.text("../../../document/examples/house.hxon").replace("5000mm", "tap(5000mm)");
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	var calls = 0;
	ctx.functions.set("tap", args -> {
		calls++;
		return Ok(args[0]);
	});
	final original = Hxon.bind<BoundHouse>(source, schema, ctx, housePath).unwrap();
	Expect.equal(original.model.evaluatedKeys().length, 6);
	final width = original.document.roots[0].fields[0];
	final widened = original.edit([{field: width, value: Number(10000, "length")}]).unwrap();
	Expect.equal(widened.model.evaluatedKeys().join(","), "building.width,room.kitchen.width");
	Expect.equal(widened.model.reusedKeys().length, 4);
	Expect.equal(calls, 1);
	Expect.that(widened.value.room[1].width.amount == 5000);
	final more = widened.restructure([Insert(widened.document.roots[0],
		'room "Guest" #c { width=room.kitchen.width / 2 }')]).unwrap();
	Expect.equal(more.model.evaluatedKeys().join(","), "room.guest.width,room.guest.depth");
	Expect.equal(more.model.reusedKeys().length, 6);
	Expect.that(more.value.room[2].width.amount == 2500);
	final changed = more.edit([{field: more.document.roots[0].fields[0], value: Number(11000, "length")}]).unwrap();
	Expect.equal(changed.model.evaluatedKeys().join(","), "building.width,room.kitchen.width,room.guest.width");
	Expect.that(changed.value.room[2].width.amount == 3000);
	final fewer = changed.restructure([Delete(changed.document.roots[0].children[2])]).unwrap();
	Expect.equal(fewer.model.evaluatedKeys().length, 0);
	Expect.equal(fewer.model.reusedKeys().length, 6);
	Expect.that(fewer.model.resolve("room.guest.width").isErr());
	Expect.equal(calls, 1);
	final renamed = fewer.restructure([Rename(fewer.document.roots[0].children[0], 0, "Study")]).unwrap();
	Expect.equal(renamed.model.reusedKeys().length, 2);
	Expect.equal(renamed.model.dependencies("room.kitchen.width").join(","), "building.width,room.study.width");
	Expect.equal(calls, 2);
	final cold = Hxon.bind<BoundHouse>(renamed.document.source, schema, ctx, housePath).unwrap();
	Expect.that(cold.value.room[1].width.amount == renamed.value.room[1].width.amount);
	Expect.equal(cold.model.dependencies("room.kitchen.width").join(","),
		renamed.model.dependencies("room.kitchen.width").join(","));
	Expect.equal(calls, 3);
	Expect.that(original.value.room[1].width.amount == 3000);
}

struct Inputs {
	public final header:BlockHeader;
	public final factor:Int;
	public final cost:Float;
	public final total:Float;
}

@:test function failedCandidateAndRefresh():Void {
	final schema =
		Schema.parse('schema "Inputs" { block "Inputs" {
   field "factor" {type="Int"}
   field "cost" {type="Float" default=price()}
   field "total" {type="Float" default=inputs.cost/inputs.factor}
 } }')
		.unwrap();
	final ctx = new Context();
	var price = 24.0;
	var calls = 0;
	ctx.functions.set("price", _ -> {
		calls++;
		return Ok(Number(price, ""));
	});
	final bound = Hxon.bind<Inputs>("Inputs { factor=2 }", schema, ctx, _ -> "inputs").unwrap();
	final factor = bound.document.roots[0].fields[0];
	Expect.that(bound.edit([{field: factor, value: Number(0, "")}]).isErr());
	Expect.that(bound.value.total == 12);
	Expect.equal(bound.model.evaluatedKeys().length, 3);
	Expect.equal(bound.model.dependencies("inputs.total").join(","), "inputs.cost,inputs.factor");
	Expect.equal(calls, 1);
	final valid = bound.edit([{field: factor, value: Number(3, "")}]).unwrap();
	Expect.that(valid.value.total == 8);
	Expect.equal(calls, 1);
	price = 36.0;
	final refreshed = valid.refresh(["inputs.cost"]).unwrap();
	Expect.that(refreshed.value.total == 12);
	Expect.equal(refreshed.model.evaluatedKeys().join(","), "inputs.cost,inputs.total");
	Expect.equal(calls, 2);
	Expect.that(valid.value.total == 8);
	Expect.equal(valid.model.reusedKeys().join(","), "inputs.cost");
}

@:test function contextualDefaults():Void {
	final schema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final source = 'Building "Test" #a { width = 8m room "A" #b {} room "B" #c { width = 3m } }';
	final ctx = new Context();
	ctx.units.set("mm", {factor: 1.0, dimension: "length"});
	ctx.units.set("m", {factor: 1000.0, dimension: "length"});
	final derived = schema.withDefaults((block, name) -> block.kind == "room" && name == "width" ? Path([
		"building",
		"width"
	]) : null);
	Expect.that(Hxon.bind<BoundHouse>(source, schema, ctx, housePath).isErr());
	final bound = Hxon.bind<BoundHouse>(source, derived, ctx, housePath).unwrap();
	Expect.equal(bound.value.room[0].width.amount, 8000.0);
	Expect.equal(bound.value.room[0].depth.amount, 4000.0);
	final width = bound.document.roots[0].fields[0];
	final edit = bound.edit([{field: width, value: Number(9000, "length")}]).unwrap();
	Expect.equal(edit.value.room[0].width.amount, 9000.0);
	Expect.equal(edit.value.room[1].width.amount, 3000.0);
	Expect.that(edit.document.source.contains('room "A" #b {}'));
}

abstract BoundMetres(Float) {
	inline function new(value:Float) this = value;
	public var value(get, never):Float;
	inline function get_value():Float return this;
	public static inline function of(value:Float):BoundMetres return new BoundMetres(value);
}

abstract BoundCount(Int) {
	inline function new(value:Int) this = value;
	public var value(get, never):Int;
	inline function get_value():Int return this;
	public static inline function of(value:Int):BoundCount return new BoundCount(value);
}

abstract BoundLabel(String) {
	inline function new(value:String) this = value;
	public var value(get, never):String;
	inline function get_value():String return this;
	public static inline function of(value:String):BoundLabel return new BoundLabel(value);
}

abstract BoundFlag(Bool) {
	inline function new(value:Bool) this = value;
	public var value(get, never):Bool;
	inline function get_value():Bool return this;
	public static inline function of(value:Bool):BoundFlag return new BoundFlag(value);
}

struct TypedRoom {
	public final header:BlockHeader;
	public final width:BoundMetres;
	public final depth:BoundMetres;
	public final origin:Null<Array<BoundMetres>>;
}

struct TypedHouse {
	public final header:BlockHeader;
	public final width:BoundMetres;
	public final room:Array<TypedRoom>;
}

struct ScalarAbstractPanel {
	public final header:BlockHeader;
	public final span:BoundMetres;
	public final clearance:Null<BoundMetres>;
	public final offsets:Array<BoundMetres>;
	public final slots:BoundCount;
	public final optSlots:Null<BoundCount>;
	public final tag:BoundLabel;
	public final enabled:BoundFlag;
	public final raw:Quantity;
}

struct RawFloatQuantityPanel {
	public final header:BlockHeader;
	public final span:Float;
}

@:test function bindScalarAbstractsAndQuantities():Void {
	// 1. Bind house.hxon (quantity:length fields) directly to Float-backed BoundMetres with SI scaling.
	final houseSchema = Schema.parse(Embed.text("../../../document/examples/house.schema.hxon")).unwrap();
	final houseSource = Embed.text("../../../document/examples/house.hxon").replace("8000mm", "8m // exterior");
	final si = std.expression.Units.si();
	final boundSi = Hxon.bind<TypedHouse>(houseSource, houseSchema, si, housePath).unwrap();
	Expect.that(Math.abs(boundSi.value.width.value - 8.0) < 1e-9);
	Expect.that(Math.abs(boundSi.value.room[0].width.value - 5.0) < 1e-9);
	Expect.that(Math.abs(boundSi.value.room[1].width.value - 3.0) < 1e-9);
	Expect.that(Math.abs(boundSi.value.room[0].depth.value - 4.0) < 1e-9);
	final origin = boundSi.value.room[0].origin;
	Expect.that(origin != null && origin.length == 2 && Math.abs(origin[0].value - 0.0) < 1e-9);
	Expect.that(boundSi.value.room[1].origin == null);

	// 2. Binding.edit round-trip updates formula-driven BoundMetres fields and preserves comments.
	final widthField = boundSi.document.roots[0].fields[0];
	final edited = boundSi.edit([{field: widthField, value: Number(10.0, "length")}]).unwrap();
	Expect.equal(edited.document.source, houseSource.replace("8m //", "10m //"));
	Expect.that(Math.abs(edited.value.width.value - 10.0) < 1e-9);
	Expect.that(Math.abs(edited.value.room[1].width.value - 5.0) < 1e-9);

	// 3. Int/String/Bool/Float scalar abstracts + Null<Abs> + Array<Abs> + Quantity side-by-side.
	final panelSchema =
		Schema.parse('schema "Panel" {
  block "Panel" {
    field "span" { type = "quantity:length" }
    field "clearance" { type = "quantity:length" required = false }
    field "offsets" { type = "List<quantity:length>" }
    field "slots" { type = "Int" }
    field "optSlots" { type = "Int" required = false }
    field "tag" { type = "String" }
    field "enabled" { type = "Bool" }
    field "raw" { type = "quantity:length" }
  }
}')
		.unwrap();
	final mmCtx = std.expression.Units.metricMm();
	final panelA =
		Hxon.bind<ScalarAbstractPanel>('Panel { span = 1.5m clearance = 25mm offsets = [10mm, 0.2m] slots = 4 optSlots = 2 tag = "top" enabled = true raw = 0.5m }',
		panelSchema, mmCtx, _ -> "panel").unwrap();
	Expect.equal(panelA.value.span.value, 1500.0);
	Expect.that(panelA.value.clearance != null && panelA.value.clearance.value == 25.0);
	Expect.equal(panelA.value.offsets.length, 2);
	Expect.equal(panelA.value.offsets[0].value, 10.0);
	Expect.equal(panelA.value.offsets[1].value, 200.0);
	Expect.equal(panelA.value.slots.value, 4);
	Expect.that(panelA.value.optSlots != null && panelA.value.optSlots.value == 2);
	Expect.equal(panelA.value.tag.value, "top");
	Expect.that(panelA.value.enabled.value);
	Expect.equal(panelA.value.raw.amount, 500.0);
	Expect.equal(panelA.value.raw.dimension, "length");

	// Optional scalar-abstract fields decode as null when omitted.
	final panelB =
		Hxon.bind<ScalarAbstractPanel>('Panel { span = 2m offsets = [] slots = 1 tag = "bare" enabled = false raw = 100mm }',
		panelSchema, mmCtx, _ -> "panel").unwrap();
	Expect.equal(panelB.value.span.value, 2000.0);
	Expect.that(panelB.value.clearance == null && panelB.value.optSlots == null);

	// Untyped raw Float still refuses silently discarding a quantity dimension.
	final rawSchema = Schema.parse('schema "Panel" { block "Panel" { field "span" { type = "quantity:length" } } }')
		.unwrap();
	Expect.that(Hxon.bind<RawFloatQuantityPanel>('Panel { span = 1m }', rawSchema, si, _ -> "panel").isErr());
}

@:annotation struct Range<T> {
	public final min:T;
	public final max:T;
}

struct ServoMotorRecord {
	@:Range(min: 6mm, max: 60mm)
	public final bore:Length = 14mm;
	@:Range(min: 50W, max: 2kW)
	public final power:Power = 400W;
	@:Range(min: -180deg, max: 180deg)
	public final travel:Angle = 90deg;
	public final torque:Torque;
	public final footprint:Area;
	public final clearance:Null<Length>;
	public final steps:Array<Length>;
}

struct ServoMotorBound {
	public final header:BlockHeader;
	public final bore:Length;
	public final travel:Angle;
	public final clearance:Null<Length>;
	public final steps:Array<Length>;
}

@:test function deriveBindAndEncodePhysicalQuantities():Void {
	// 1. Schema.derive<T>() emits "quantity:<dimension>" preserving Null<...>, List<...>, defaults, and @:Range.
	final derived = Schema.derive<ServoMotorRecord>().unwrap();
	final boreRule = derived.fieldRule("ServoMotorRecord", "bore");
	final powerRule = derived.fieldRule("ServoMotorRecord", "power");
	final travelRule = derived.fieldRule("ServoMotorRecord", "travel");
	final torqueRule = derived.fieldRule("ServoMotorRecord", "torque");
	final areaRule = derived.fieldRule("ServoMotorRecord", "footprint");
	final clrRule = derived.fieldRule("ServoMotorRecord", "clearance");
	final stepsRule = derived.fieldRule("ServoMotorRecord", "steps");
	Expect.that(boreRule != null && boreRule.type == "quantity:length" && !boreRule.required
		&& boreRule.fallback != null && boreRule.range != null);
	Expect.that(powerRule != null && powerRule.type == "quantity:power" && !powerRule.required);
	Expect.that(travelRule != null && travelRule.type == "quantity:angle" && !travelRule.required);
	Expect.that(torqueRule != null && torqueRule.type == "quantity:torque" && torqueRule.required);
	Expect.that(areaRule != null && areaRule.type == "quantity:area" && areaRule.required);
	Expect.that(clrRule != null && clrRule.type == "Null<quantity:length>");
	Expect.that(stepsRule != null && stepsRule.type == "List<quantity:length>");

	// 2. Hxon.bind<T>() converts both Units.si() and Units.metricMm() to exact canonical SI Length.m(0.014)!
	final boundSchema =
		Schema.parse('schema "Servo" {
  block "Servo" {
    field "bore" { type = "quantity:length" }
    field "travel" { type = "quantity:angle" }
    field "clearance" { type = "quantity:length" required = false }
    field "steps" { type = "List<quantity:length>" }
  }
}')
		.unwrap();
	final hxonSrc = 'Servo { bore = 14mm travel = -30deg clearance = 500um steps = [10mm, 0.2m] }';
	final boundSi = Hxon.bind<ServoMotorBound>(hxonSrc, boundSchema, Units.si(), _ -> "servo").unwrap();
	final boundMm = Hxon.bind<ServoMotorBound>(hxonSrc, boundSchema, Units.metricMm(), _ -> "servo").unwrap();
	for (b in [boundSi, boundMm]) {
		Expect.that(b.value.bore.approxEqual(Length.m(0.014), Length.um(1e-6)));
		Expect.that(b.value.travel.approxEqual(Angle.deg(-30.0), Angle.rad(1e-9)));
		Expect.that(b.value.clearance != null && b.value.clearance.approxEqual(Length.mm(0.5), Length.um(1e-6)));
		Expect.equal(b.value.steps.length, 2);
		Expect.that(b.value.steps[0].approxEqual(Length.mm(10.0), Length.um(1e-6)));
		Expect.that(b.value.steps[1].approxEqual(Length.m(0.2), Length.um(1e-6)));
	}

	// 3. Dimension mismatch rejected by both schema validation and bind adapter.
	final wrongDimSchema =
		Schema.parse('schema "Servo" {
  block "Servo" {
    field "bore" { type = "quantity:angle" }
    field "travel" { type = "quantity:angle" }
    field "clearance" { type = "quantity:length" required = false }
    field "steps" { type = "List<quantity:length>" }
  }
}')
		.unwrap();
	Expect.that(Hxon.bind<ServoMotorBound>('Servo { bore = 30deg travel = 10deg steps = [] }', boundSchema, Units.si(),
		_ -> "servo").isErr());
	Expect.that(Hxon.bind<ServoMotorBound>('Servo { bore = 30deg travel = 10deg steps = [] }', wrongDimSchema,
		Units.si(), _ -> "servo").isErr());
	// Context missing canonical unit "m" fails explicitly instead of guessing a scale factor.
	final mmOnly = new Context();
	mmOnly.units.set("mm", {factor: 1.0, dimension: Units.LENGTH});
	mmOnly.units.set("deg", {factor: Math.PI / 180.0, dimension: Units.ANGLE});
	mmOnly.units.set("rad", {factor: 1.0, dimension: Units.ANGLE});
	Expect.that(Hxon.bind<ServoMotorBound>('Servo { bore = 14mm travel = 10deg steps = [] }', boundSchema, mmOnly,
		_ -> "servo").isErr());

	// 4. Hxon.encode<T>() / Hxon.decode<T>() round-trip under Units.si() and Units.metricMm() + @:Range validation.
	final motor = new ServoMotorRecord(14mm, 400W, -30deg, 1.27Nm, 280mm2, 2mm, [5mm, 10mm]);
	final encodedMm = Hxon.encode(motor, null, Units.metricMm()).unwrap();
	Expect.that(encodedMm.contains("bore = 14mm"), encodedMm);
	Expect.that(encodedMm.contains("footprint = 280mm2"), encodedMm);
	Expect.that(encodedMm.contains("power = 400W"), encodedMm);
	Expect.that(encodedMm.contains("torque = 1.27Nm"), encodedMm);
	final decodedFromMm = Hxon.decode<ServoMotorRecord>(encodedMm, null, Units.metricMm()).unwrap();
	Expect.that(decodedFromMm.bore.approxEqual(14mm, 1e-6mm));
	Expect.that(decodedFromMm.power.approxEqual(400W, 1e-6W));
	Expect.that(decodedFromMm.travel.approxEqual(-30deg, 1e-9rad));
	Expect.that(decodedFromMm.torque.approxEqual(1.27Nm, 1e-9Nm));
	Expect.that(decodedFromMm.footprint.approxEqual(280mm2, 1e-6mm2));
	Expect.that(decodedFromMm.clearance != null && decodedFromMm.clearance.approxEqual(2mm, 1e-6mm));
	Expect.equal(decodedFromMm.steps.length, 2);
	Expect.that(decodedFromMm.steps[1].approxEqual(10mm, 1e-6mm));

	final encodedSi = Hxon.encode(motor, null, Units.si()).unwrap();
	Expect.that(encodedSi.contains("bore = 0.014m"), encodedSi);
	final decodedFromSi = Hxon.decode<ServoMotorRecord>(encodedSi, null, Units.si()).unwrap();
	Expect.that(decodedFromSi.bore.approxEqual(14mm, 1e-6mm));

	// Defaults & @:Range bounds enforced under both Units.si() and Units.metricMm().
	final withDefaults =
		Hxon.decode<ServoMotorRecord>('ServoMotorRecord { torque = 1.27Nm footprint = 280mm2 clearance = null steps = [] }',
		null, Units.metricMm()).unwrap();
	Expect.that(withDefaults.bore.approxEqual(14mm, 1e-6mm));
	Expect.that(withDefaults.power.approxEqual(400W, 1e-6W));
	Expect.that(withDefaults.travel.approxEqual(90deg, 1e-9rad));
	// Out-of-range bore (2mm < 6mm) and out-of-range bore (100mm > 60mm) rejected!
	Expect.that(Hxon.decode<ServoMotorRecord>('ServoMotorRecord { bore = 2mm torque = 1.27Nm footprint = 280mm2 clearance = null steps = [] }',
		null, Units.metricMm()).isErr());
	Expect.that(Hxon.decode<ServoMotorRecord>('ServoMotorRecord { bore = 100mm torque = 1.27Nm footprint = 280mm2 clearance = null steps = [] }',
		null, Units.si()).isErr());
}
