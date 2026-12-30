using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

/**
 * Builds a native JSON wire round-trip fixture using the compiler under test. Its `Frozen` record keeps the codecs' coverage
 * of `haxe.ds.ReadOnlyArray`, a Haxe compatibility module, so the fixture compiles with that option.
 */
class JsonWireMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.update("Main.hx",
			'import std.bytes.Bytes; import std.wire.JsonWire; import std.wire.MessagePack;
@:wire enum State { @:id(1) Idle; @:id(2) Moving(steps:Array<Int>); }
@:wire class Item { @:id(1) public var name:String; @:id(2) public var state:State; @:id(3) public var note:Null<String>; @:id(4) public var scores:Map<String, Int>; public function new() { name = ""; state = Idle; note = null; scores = []; } }
@:wire typedef Point = { @:id(1) var x:Float; @:id(2) var y:Float; }
abstract Distance(Float) from Float to Float {}
@:wire typedef Frozen = { @:id(1) var values:haxe.ds.ReadOnlyArray<Int>; @:id(2) @:optional var extra:haxe.ds.ReadOnlyArray<Int>; }
function main():Int {
  var frozen:Frozen = {values: [4, 5], extra: null};
  var frozenJson:Frozen = JsonWire.decode<Frozen>(JsonWire.encode(frozen)).unwrap();
  var frozenPacked:Frozen = MessagePack.decode<Frozen>(MessagePack.encode(frozen)).unwrap();
  if (frozenJson.values[0] != 4 || frozenPacked.values[1] != 5 || frozenJson.extra != null || frozenPacked.extra != null) return 20;
  frozen.extra = [8];
  var filled:Frozen = JsonWire.decode<Frozen>(JsonWire.encode(frozen)).unwrap();
  if (filled.extra == null || filled.extra[0] != 8) return 21;
  var point:Point = {x: 2.0, y: 3.0};
  var pointAgain:Point = JsonWire.decode<Point>(JsonWire.encode(point)).unwrap();
  if (pointAgain.x != 2.0 || pointAgain.y != 3.0) return 17;
  var pointPacked:Point = MessagePack.decode<Point>(MessagePack.encode(point)).unwrap();
  if (pointPacked.x != pointAgain.x || pointPacked.y != pointAgain.y) return 18;
  var distance:Distance = 3.5;
  var distanceAgain:Distance = JsonWire.decode<Distance>(JsonWire.encode(distance)).unwrap();
  if (distanceAgain != distance) return 19;
  var item = new Item(); item.name = "motor"; item.state = Moving([2, 3]); item.note = null; item.scores = ["b" => 2, "a" => 1];
  var json = JsonWire.encode(item);
  if (json.utf8Bytes().indexOf("1:name") < 0 || json.utf8Bytes().indexOf("2:Moving") < 0) return 1;
  var decoded:Item = JsonWire.decode<Item>(json).unwrap();
  var packed = MessagePack.encode(item);
  var unpacked:Item = MessagePack.decode<Item>(packed).unwrap();
  if (decoded.name != unpacked.name || decoded.note != unpacked.note || decoded.scores.get("a") != 1) return 2;
	  switch (decoded.state) { case Moving(steps): if (steps.length != 2 || steps[0] != 2 || steps[1] != 3) return 13; default: return 14; }
  var idle = new Item(); idle.name = "idle"; idle.state = Idle; idle.note = "ready"; idle.scores = [];
  var idleAgain:Item = JsonWire.decode<Item>(JsonWire.encode(idle)).unwrap();
  if (idleAgain.note != "ready" || idleAgain.scores.exists("a")) return 3;
  var older = json.replace("[\\"1:name\\",\\"motor\\"]", "[\\"1:name\\",\\"motor\\"],[99,42]");
	  if (older == json) return 6;
  var unknown:Item = JsonWire.decode<Item>(older).unwrap();
  if (unknown.name != "motor") return 4;
	  var absent = json.replace(",[\\"3:note\\",null]", "");
	  if (absent == json) return 7;
	  var withoutOptional:Item = JsonWire.decode<Item>(absent).unwrap();
	  if (withoutOptional.note != null) return 8;
	  var withoutRequired = json.replace("[\\"2:state\\",[[\\"2:Moving\\",[[2,3]]]]],", "");
	  if (withoutRequired == json) return 16;
	  var missingRejected = false;
	  try { var missing:Item = JsonWire.decode<Item>(withoutRequired).unwrap(); }
	  catch (_:Dynamic) missingRejected = true;
	  if (!missingRejected) return 15;
  var rejected = false;
  try { var wrong:Item = JsonWire.decode<Item>(json.replace("\\"version\\":1", "\\"version\\":2")).unwrap(); }
  catch (_:Dynamic) rejected = true;
  if (!rejected) return 5;
  var wide = Int64.fromHalves(0x10203040, 0x50607080);
  var wideAgain:Int64 = JsonWire.decode<Int64>(JsonWire.encode(wide)).unwrap();
  if (wide != wideAgain) return 9;
  var binary = Bytes.alloc(3); binary.set(0, 65); binary.set(1, 0); binary.set(2, 66);
  var binaryAgain:Bytes = JsonWire.decode<Bytes>(JsonWire.encode(binary)).unwrap();
  if (binaryAgain.length != binary.length || binaryAgain.get(1) != 0) return 10;
  var nan:Float = JsonWire.decode<Float>(JsonWire.encode(Math.NaN)).unwrap();
  if (!Math.isNaN(nan)) return 11;
	  var onlyJson:Map<Int, String> = [2 => "two", 1 => "one"];
	  var onlyJsonAgain:Map<Int, String> = JsonWire.decode<Map<Int, String>>(JsonWire.encode(onlyJson)).unwrap();
	  if (onlyJsonAgain.get(1) != "one") return 12;
  return 42;
}');
		HostFiles.writeBytes(Environment.arguments()[0],
			compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
