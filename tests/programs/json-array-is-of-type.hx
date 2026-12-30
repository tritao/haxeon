import compiler.core.DynamicJson;
import runtime.DynamicAccess;
import std.wire.JsonWire;

@:wire
class Record {
	@:id(1) public var items:Array<Int>;

	public function new(items:Array<Int>)
		this.items = items;
}

function main():Int {
	var raw:Dynamic = DynamicJson.parse('[{"value":42}]');
	if (!(raw is Array))
		return 1;
	var parsed:Dynamic = DynamicAccess.field(DynamicJson.parse('{"items":[{"value":42}]}'), "items");
	if (!(parsed is Array))
		return 2;
	var record:Record =
		JsonWire.decode<Record>(JsonWire.encode(new Record([42]))).unwrap();
	var items = record.items;
	var decoded:Dynamic = items;
	if (!(decoded is Array))
		return 3;
	var roundtrip:Record = JsonWire.decode<Record>(JsonWire.encode(record)).unwrap();
	var boxed:Dynamic = roundtrip.items;
	if (!(boxed is Array))
		return 4;
	return roundtrip.items[0];
}
