import std.document.Block;
import std.expression.Expression;
import std.expression.Units;
import std.schema.BlockHeader;
import std.schema.Binding;
import std.schema.Hxon;
import std.schema.Quantity;
import std.schema.Schema;

struct SampleLayer {
	public final header:BlockHeader;
	public final thickness:Quantity;
}
struct SampleAssembly {
	public final header:BlockHeader;
	public final finish:String;
	public final layer:Array<SampleLayer>;
}
struct SampleDoorType {
	public final header:BlockHeader;
	public final width:Quantity;
}
struct SampleSpace {
	public final header:BlockHeader;
	public final use:String;
	public final width:Quantity;
	public final depth:Quantity;
	public final ceilingHeight:Quantity;
	public final storeys:Int;
	public final floorFinish:Null<String>;
}
struct SampleLevel {
	public final header:BlockHeader;
	public final height:Quantity;
	public final space:Array<SampleSpace>;
}
struct SampleDoor {
	public final header:BlockHeader;
	public final type:Null<String>;
	public final width:Quantity;
}
struct SampleWall {
	public final header:BlockHeader;
	public final owner:String;
	public final face:String;
	public final assembly:Null<String>;
	public final supports:Null<Array<String>>;
	public final door:Array<SampleDoor>;
}
struct SampleBuilding {
	public final header:BlockHeader;
	public final exterior:Null<String>;
	public final partition:Null<String>;
	public final assembly:Array<SampleAssembly>;
	public final doorType:Array<SampleDoorType>;
	public final level:Array<SampleLevel>;
	public final wall:Array<SampleWall>;
}

/** A small building document and its schema, for the tests of the HXON source tools. */
class HxonSampleHouse {
	/** The accent makes byte and codepoint offsets differ. */
	public static final SOURCE =
		'// Café
Building "House" #1 {
  exterior = #e0 partition = "e0"
  defaults space { ceilingHeight = 2.4m }
  assembly "Wall" #e0 { layer "Block" #e01 { thickness = 200mm } }
  assembly "Tiles" #e2 { finish = "matte" layer "Tile" #e21 { thickness = 10mm } }
  doorType "Entry" #e4 { width = 1m }
  level "Ground" #10 {
    height = 3m
    space "Hall" #a1 { use = "hall" width = 4m depth = space.id_a2.depth floorFinish = #e2 }
    space "Study" #a2 { use = "study" width = 4m depth = 3m ceilingHeight = 2.6m }
  }
  wall "South" #b1 { owner = #a1 face = "south" assembly = #e0 door "Front" #d1 { type = #e4 } }
}';

	static final SCHEMA = 'schema "Building" {
  block "Building" {
    labels = 1
    children = ["assembly", "doorType", "level", "wall"]
    field "exterior" { type = "reference:assembly" required = false }
    field "partition" { type = "reference:assembly" required = false }
  }
  block "assembly" {
    labels = 1
    children = ["layer"]
    field "finish" { type = "String" values = ["matte", "gloss"] default = "matte" }
  }
  block "layer" {
    labels = 1
    field "thickness" { type = "quantity:length" min = 1mm max = 500mm description = "Layer thickness." }
  }
  block "doorType" {
    labels = 1
    field "width" { type = "quantity:length" }
  }
  block "level" {
    labels = 1
    children = ["space"]
    field "height" { type = "quantity:length" default = 2.7m }
  }
  block "space" {
    labels = 1
    field "use" { type = "String" }
    field "width" { type = "quantity:length" }
    field "depth" { type = "quantity:length" }
    field "ceilingHeight" { type = "quantity:length" default = 2.7m description = "Clear height." }
    field "storeys" { type = "Int" default = 1 }
    field "floorFinish" { type = "reference:assembly" required = false }
  }
  block "wall" {
    labels = 1
    children = ["door"]
    field "owner" { type = "reference:space" }
    field "face" { type = "String" values = ["east", "west", "north", "south"] description = "Side of the space." }
    field "assembly" { type = "reference:assembly" required = false }
    field "supports" { type = "List<reference:wall>" required = false }
  }
  block "door" {
    labels = 1
    field "type" { type = "reference:doorType" required = false }
    field "width" { type = "quantity:length" default = 900mm }
  }
}';

	public static function schema():Schema return Schema.parse(SCHEMA).unwrap();

	/** `source` with its values computed, in metres. The host gives a door that has a `type` its width. */
	public static function bind(source:String):Binding<SampleBuilding> {
		final key = (block:Block) -> '${block.kind}.id_${block.id ?? ""}';
		final typed = schema().withDefaults((block, name) -> block.kind == "door" && name == "width"
			&& block.field("type") != null ? Decimal("1", "m") : null);
		return Hxon.bind<SampleBuilding>(source, typed, Units.si(), key).unwrap();
	}

	/** The codepoint offset of the first `text` in `source`, after the first `from` when given. */
	public static function offset(source:String, text:String, from:String = ""):Int {
		final anchor = source.find(from) ?? throw new Exception('Missing "$from"');
		final start = source.find(text, anchor) ?? throw new Exception('Missing "$text"');
		return source.slice(source.startIndex(), start).codePointCount();
	}
}
