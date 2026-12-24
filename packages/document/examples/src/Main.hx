import std.document.Block;
import std.expression.Context;
import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.Quantity;
import std.schema.Schema;

struct Room {
	public final header:BlockHeader;
	public final width:Quantity;
	public final depth:Quantity;
	public final origin:Null<Array<Quantity>>;
}

struct Building {
	public final header:BlockHeader;
	public final width:Quantity;
	public final room:Array<Room>;
}

// A plain export record with explicit base units. The editable source retains IDs and formulas.
struct KitchenReport {
	public final beforeMm:Float;
	public final afterMm:Float;
}

function path(block:Block):String {
	return block.kind == "Building" ? "building" : "room." + block.labels[0].toLowerCase();
}

function kitchen(building:Building):Room {
	final room = building.room.find(r -> r.header.id == "b2");
	if (room == null) throw Exception("Missing kitchen");
	return room;
}

function main():Void {
	final schema = Schema.parse(Embed.text("../house.schema.hxon")).unwrap();
	final context = new Context();
	context.units.set("mm", {factor: 1.0, dimension: "length"});
	context.units.set("m", {factor: 1000.0, dimension: "length"});
	final original = Hxon.bind<Building>(Embed.text("../house.hxon"), schema, context, path).unwrap();
	final width = original.document.byId("a1")?.field("width");
	if (width == null) throw Exception("Missing width");
	final revised = original.edit([{field: width, value: Number(10000, "length")}]).unwrap();
	final report = new KitchenReport(kitchen(original.value).width.amount, kitchen(revised.value).width.amount);
	final text = Hxon.encode(report).unwrap();
	final restored = Hxon.decode<KitchenReport>(text).unwrap();
	println('Kitchen width: ${restored.beforeMm} mm -> ${restored.afterMm} mm');
	println('Recomputed ${revised.model.evaluatedKeys().join(", ")}');
	println('Reused ${revised.model.reusedKeys().length} of ${original.model.evaluatedKeys().length} field values');
	println(text);

	final living = revised.document.byId("b1");
	if (living == null) throw Exception("Missing living room");
	final expanded = revised.restructure([
		Rename(living, 0, "Study"),
		Insert(revised.document.roots[0], 'room "Guest" #b3 { width = room.study.width / 2 }')
	]).unwrap();
	println(expanded.document.source);
	final guest = expanded.document.byId("b3");
	if (guest == null) throw Exception("Missing guest room");
	final reduced = expanded.restructure([Delete(guest)]).unwrap();
	println('Recomputed after deletion: ${reduced.model.evaluatedKeys().length} fields');
	println('After removing Guest: ${reduced.value.room.length} rooms');
	println('Kitchen width depends on ${reduced.model.dependencies("room.kitchen.width").join(" and ")}');
}
