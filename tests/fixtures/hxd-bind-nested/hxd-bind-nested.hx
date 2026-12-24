import std.expression.Context;
import std.schema.BlockHeader;
import std.schema.Hxd;
import std.schema.Quantity;
import std.schema.Schema;

// A building as an editor's document binds it: twenty-two kinds of block sharing the records inside them. What binding it needs of the
// types is made by a function for each record (`HxdBindFunctionSizeMain` holds their sizes), and binds the same on every target. The
// exit code is the first check that failed, so that it runs where a program cannot print.

abstract Metres(Float) {
	inline function new(value:Float)
		this = value;

	public var value(get, never):Float;

	inline function get_value():Float
		return this;
}

@:wire(string) enum Finish {
	Raw;
	Painted;
	Clad;
}

struct Point {
	public final x:Float;
	public final y:Float;
	public final z:Float;
}

struct Frame {
	public final origin:Point;
	public final axis:Point;
	public final up:Null<Point>;
}

struct Material {
	public final name:String;
	public final tint:Array<Float>;
	public final density:Null<Float>;
	public final frame:Null<Frame>;
}

struct Profile {
	public final name:String;
	public final outline:Array<Point>;
	public final material:Null<Material>;
}

struct Ply {
	public final material:Material;
	public final thickness:Float;
	public final structural:Bool;
}

struct Assembly {
	public final name:String;
	public final plies:Array<Ply>;
	public final frame:Null<Frame>;
}

struct Limits {
	public final lower:Float;
	public final upper:Float;
	public final rest:Null<Point>;
}

struct Site {
	public final address:String;
	public final origin:Point;
	public final boundary:Array<Point>;
	public final terrain:Null<Material>;
}

struct BuildingInput {
	public final header:BlockHeader;
	public final site:Null<Site>;
	public final north:Float;
	public final units:String;
	public final level:Array<LevelInput>;
	public final grid:Array<GridInput>;
	public final roof:Array<RoofInput>;
	public final stair:Array<StairInput>;
	public final part:Array<PartInput>;
	public final zone:Array<ZoneInput>;
}

struct LevelInput {
	public final header:BlockHeader;
	public final elevation:Metres;
	public final height:Metres;
	public final wall:Array<WallInput>;
	public final slab:Array<SlabInput>;
	public final column:Array<ColumnInput>;
	public final beam:Array<BeamInput>;
	public final space:Array<SpaceInput>;
}

struct GridInput {
	public final header:BlockHeader;
	public final spacing:Array<Float>;
	public final angle:Float;
	public final axis:Array<AxisInput>;
}

struct AxisInput {
	public final header:BlockHeader;
	public final offset:Quantity;
	public final bubble:Bool;
}

struct WallInput {
	public final header:BlockHeader;
	public final thickness:Metres;
	public final start:Point;
	public final end:Point;
	public final assembly:Null<Assembly>;
	public final finish:Finish;
	public final opening:Array<OpeningInput>;
	public final layer:Array<LayerInput>;
}

struct OpeningInput {
	public final header:BlockHeader;
	public final width:Metres;
	public final height:Metres;
	public final sill:Null<Metres>;
	public final frame:Null<Frame>;
	public final panel:Array<PanelInput>;
	public final hardware:Array<HardwareInput>;
}

struct PanelInput {
	public final header:BlockHeader;
	public final material:Null<Material>;
	public final operable:Bool;
}

struct HardwareInput {
	public final header:BlockHeader;
	public final model:String;
	public final count:Int;
}

struct LayerInput {
	public final header:BlockHeader;
	public final thickness:Metres;
	public final material:Null<Material>;
}

struct SlabInput {
	public final header:BlockHeader;
	public final thickness:Metres;
	public final outline:Array<Point>;
	public final assembly:Null<Assembly>;
	public final layer:Array<LayerInput>;
}

struct ColumnInput {
	public final header:BlockHeader;
	public final at:Point;
	public final profile:Null<Profile>;
}

struct BeamInput {
	public final header:BlockHeader;
	public final start:Point;
	public final end:Point;
	public final profile:Null<Profile>;
}

struct SpaceInput {
	public final header:BlockHeader;
	public final use:String;
	public final occupancy:Null<Int>;
	public final closet:Array<ClosetInput>;
}

struct ClosetInput {
	public final header:BlockHeader;
	public final use:String;
	public final occupancy:Null<Int>;
	public final fixture:Array<FixtureInput>;
}

struct FixtureInput {
	public final header:BlockHeader;
	public final frame:Null<Frame>;
	public final tags:Array<String>;
}

struct RoofInput {
	public final header:BlockHeader;
	public final pitch:Float;
	public final assembly:Null<Assembly>;
	public final layer:Array<LayerInput>;
	public final opening:Array<OpeningInput>;
}

struct StairInput {
	public final header:BlockHeader;
	public final rise:Metres;
	public final going:Metres;
	public final treads:Int;
	public final material:Null<Material>;
	public final railing:Array<RailingInput>;
}

struct RailingInput {
	public final header:BlockHeader;
	public final height:Metres;
	public final profile:Null<Profile>;
}

struct ZoneInput {
	public final header:BlockHeader;
	public final setpoint:Float;
	public final levels:Array<String>;
}

struct PartInput {
	public final header:BlockHeader;
	public final frame:Null<Frame>;
	public final material:Null<Material>;
	public final quantity:Int;
	public final child:Array<ChildInput>;
}

struct ChildInput {
	public final header:BlockHeader;
	public final material:Null<Material>;
	public final quantity:Int;
	public final joint:Array<JointInput>;
}

struct JointInput {
	public final header:BlockHeader;
	public final frame:Null<Frame>;
	public final limits:Null<Limits>;
}

final SCHEMA = 'schema "building" {
	block "building" { labels=1 children=["level", "grid", "roof", "stair", "part", "zone"]
		field "site" { type="Null<Record>" default=null }
		field "north" { type="Float" default=0 }
		field "units" { type="String" default="metric" }
	}
	block "level" { labels=1 children=["wall", "slab", "column", "beam", "space"]
		field "elevation" { type="quantity:length" }
		field "height" { type="quantity:length" default=3m }
	}
	block "grid" { labels=1 children=["axis"]
		field "spacing" { type="List<Float>" default=[] }
		field "angle" { type="Float" default=0 }
	}
	block "axis" { labels=1
		field "offset" { type="quantity:length" default=0m }
		field "bubble" { type="Bool" default=true }
	}
	block "wall" { labels=1 children=["opening", "layer"]
		field "thickness" { type="quantity:length" default=200mm }
		field "start" { type="Record" default={x=0,y=0,z=0} }
		field "end" { type="Record" }
		field "assembly" { type="Null<Record>" default=null }
		field "finish" { type="String" default="Raw" }
	}
	block "opening" { labels=1 children=["panel", "hardware"]
		field "width" { type="quantity:length" }
		field "height" { type="quantity:length" default=2m }
		field "sill" { type="Null<quantity:length>" default=null }
		field "frame" { type="Null<Record>" default=null }
	}
	block "panel" { labels=1
		field "material" { type="Null<Record>" default=null }
		field "operable" { type="Bool" default=false }
	}
	block "hardware" { labels=0
		field "model" { type="String" }
		field "count" { type="Int" default=1 }
	}
	block "layer" { labels=1
		field "thickness" { type="quantity:length" }
		field "material" { type="Null<Record>" default=null }
	}
	block "slab" { labels=1 children=["layer"]
		field "thickness" { type="quantity:length" default=150mm }
		field "outline" { type="List<Record>" default=[] }
		field "assembly" { type="Null<Record>" default=null }
	}
	block "column" { labels=1
		field "at" { type="Record" default={x=0,y=0,z=0} }
		field "profile" { type="Null<Record>" default=null }
	}
	block "beam" { labels=1
		field "start" { type="Record" default={x=0,y=0,z=0} }
		field "end" { type="Record" default={x=1,y=0,z=0} }
		field "profile" { type="Null<Record>" default=null }
	}
	block "space" { labels=1 children=["closet"]
		field "use" { type="String" default="office" }
		field "occupancy" { type="Null<Int>" default=null }
	}
	block "closet" { labels=1 children=["fixture"]
		field "use" { type="String" }
		field "occupancy" { type="Null<Int>" default=null }
	}
	block "fixture" { labels=1
		field "frame" { type="Null<Record>" default=null }
		field "tags" { type="List<String>" default=[] }
	}
	block "roof" { labels=1 children=["layer", "opening"]
		field "pitch" { type="Float" default=0 }
		field "assembly" { type="Null<Record>" default=null }
	}
	block "stair" { labels=1 children=["railing"]
		field "rise" { type="quantity:length" default=170mm }
		field "going" { type="quantity:length" default=280mm }
		field "treads" { type="Int" default=16 }
		field "material" { type="Null<Record>" default=null }
	}
	block "railing" { labels=1
		field "height" { type="quantity:length" default=1m }
		field "profile" { type="Null<Record>" default=null }
	}
	block "zone" { labels=1
		field "setpoint" { type="Float" default=21 }
		field "levels" { type="List<String>" default=[] }
	}
	block "part" { labels=1 children=["child"]
		field "frame" { type="Null<Record>" default=null }
		field "material" { type="Null<Record>" default=null }
		field "quantity" { type="Int" default=1 }
	}
	block "child" { labels=1 children=["joint"]
		field "material" { type="Null<Record>" default=null }
		field "quantity" { type="Int" default=1 }
	}
	block "joint" { labels=1
		field "frame" { type="Null<Record>" default=null }
		field "limits" { type="Null<Record>" default=null }
	}
}';

final SOURCE =
	'building "Annex" {
	north = 12.5
	site = {address = "1 Main St", origin = {x=1, y=2, z=3}, boundary = [{x=0,y=0,z=0}, {x=9,y=0,z=0}], terrain = null}
	level "Ground" {
		elevation = 0m
		wall "North" {
			end = {x=4, y=0, z=0}
			finish = "Clad"
			assembly = {name = "Cavity", plies = [{material = {name = "Brick", tint = [1, 0.5], density = 1800, frame = null}, thickness = 0.1, structural = true}], frame = null}
			opening "Door" { width = 900mm hardware { model = "Lever" count = 2 } panel "Leaf" { operable = true } }
			layer "Render" { thickness = 15mm }
		}
		space "Hall" { closet "Closet" { use = "storage" occupancy = 0 fixture "Rail" { tags = ["wood", "low"] } } }
	}
	level "First" { elevation = 3m }
	part "Frame" { child "Hinge" { quantity = 4 joint "Pin" { limits = {lower = -1.5, upper = 1.5, rest = {x=0, y=1, z=0}} } } }
}';

function near(left:Float, right:Float):Bool
	return (left - right).abs() < 1e-9;

function main():Int {
	final context = new Context();
	context.units.set("m", {dimension: "length", factor: 1.0});
	context.units.set("mm", {dimension: "length", factor: 0.001});
	final schema = switch Schema.parse(SCHEMA) {
		case Ok(parsed): parsed;
		case Err(_): return 1;
	}
	final bound = switch Hxd.bind<BuildingInput>(SOURCE, schema, context, block -> block.kind + "_" + block.start) {
		case Ok(binding): binding;
		case Err(_): return 2;
	}
	final building = bound.value, ground = building.level[0], wall = ground.wall[0];
	if (building.header.labels[0] != "Annex" || !near(building.north, 12.5) || building.units != "metric") return 3;
	if (building.site == null || building.site.boundary.length != 2 || !near(building.site.origin.z, 3)) return 4;
	if (building.level.length != 2 || !near(building.level[1].elevation.value, 3)
		|| !near(building.level[1].height.value, 3)) return 5;
	if (wall.finish != Clad || !near(wall.thickness.value, 0.2) || !near(wall.end.x, 4)) return 6;
	final assembly = wall.assembly;
	if (assembly == null || assembly.plies.length != 1) return 12;
	final ply = assembly.plies[0];
	if (ply.material.name != "Brick" || ply.material.tint.length != 2 || !ply.structural) return 7;
	final door = wall.opening[0];
	if (!near(door.width.value, 0.9) || door.sill != null || door.hardware[0].count != 2
		|| !door.panel[0].operable) return 8;
	final closet = ground.space[0].closet[0];
	if (closet.use != "storage" || closet.occupancy != 0 || closet.fixture[0].tags.join(",") != "wood,low") return 9;
	final hinge = building.part[0].child[0], limits = hinge.joint[0].limits;
	if (hinge.quantity != 4 || limits == null || !near(limits.lower, -1.5) || limits.rest == null) return 10;
	return building.grid.length == 0 && building.roof.length == 0 ? 42 : 11;
}
