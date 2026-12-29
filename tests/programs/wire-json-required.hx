import std.wire.JsonWire;
import std.wire.WireError;

// JsonWire requires every record field that has no initializer and is neither `@:optional` nor nullable, and names a missing
// one with where its record is. The exit code is the first check that failed.

typedef Item = {
	var name:String;
	var count:Int;
	var ratio:Float;
	var flag:Bool;
	var tags:Array<Int>;
	var note:Null<String>;
	@:optional var extra:Int;
	var ?marked:String;
}

typedef Holder = {
	var items:Array<Item>;
	var byId:Map<Int, Item>;
}

@:wire class Pinned {
	@:id(1) public var name:String;
	@:id(2) public var count:Int = 7;
	@:id(3) @:optional public var extra:Null<Int>;
	@:id(4) public var size:Int;

	public function new() {
		name = "";
		size = 0;
	}
}

@:wire typedef Outer = {
	@:id(1) var inner:Pinned;
}

function item():String
	return '{"name":"a","count":1,"ratio":1.5,"flag":true,"tags":[1],"note":null,"extra":2,"marked":"m"}';

function envelope(value:String):String
	return '{"version":1,"value":' + value + '}';

/** The reason decoding `value` as a Holder fails, or "" when it does not. */
function holderFailure(value:String):String
	return switch JsonWire.decode<Holder>(envelope(value)) {
		case Err(Malformed(reason)): reason;
		case _: "";
	}

/** The reason decoding the item without `part` fails, or "" when it does not. */
function itemFailure(part:String):String
	return switch JsonWire.decode<Item>(envelope(item().replace(part, ""))) {
		case Err(Malformed(reason)): reason;
		case _: "";
	}

function main():Int {
	final names = ["name", "count", "ratio", "flag", "tags"],
		parts = ['"name":"a",', '"count":1,', '"ratio":1.5,', '"flag":true,', '"tags":[1],'];
	for (index in 0...names.length) {
		final reason = itemFailure(parts[index]);
		if (!reason.startsWith("Missing required JsonWire field \"")
			|| !reason.endsWith("." + names[index] + "\" at $"))
			return 1;
	}
	// Absent nullable and optional fields are null.
	for (part in ['"note":null,', '"extra":2,', ',"marked":"m"'])
		if (itemFailure(part) != "")
			return 2;
	final bare = JsonWire.decode<Item>(envelope('{"name":"a","count":1,"ratio":1,"flag":false,"tags":[]}')).unwrap();
	if (bare.note != null || bare.extra != null || bare.marked != null)
		return 3;
	// An unknown member is skipped.
	if (JsonWire.decode<Item>(envelope(item().replace('"note":null', '"other":{"name":[1]}'))).isErr())
		return 4;
	// A null is not a value of a field that cannot hold one.
	if (JsonWire.decode<Item>(envelope(item().replace('"count":1', '"count":null'))).isOk())
		return 5;

	final short = item().replace('"count":1,', "");
	if (!holderFailure('{"items":[' + item() + ',' + short + '],"byId":[]}').endsWith(".count\" at $.items[1]"))
		return 6;
	final inMap = '{"items":[],"byId":[[1,' + item() + '],[2,' + short + ']]}';
	if (!holderFailure(inMap).endsWith(".count\" at $.byId[\"2\"]"))
		return 7;
	if (!holderFailure('{"items":[]}').endsWith(".byId\" at $"))
		return 8;

	// Numbered records: a field with a default or `@:optional` may be absent, no other.
	final defaulted = JsonWire.decode<Pinned>(envelope('[["1:name","a"],["4:size",2]]')).unwrap();
	if (defaulted.count != 7 || defaulted.extra != null || defaulted.size != 2)
		return 9;
	switch JsonWire.decode<Outer>(envelope('[["1:inner",[["1:name","a"]]]]')) {
		case Err(Malformed(reason)):
			if (reason != "Missing required JsonWire field \"Pinned.size\" at $[\"1:inner\"]")
				return 10;
		case _:
			return 11;
	}

	final full = JsonWire.decode<Item>(envelope(item())).unwrap();
	final holder:Holder = {items: [full], byId: [1 => full]};
	final again = JsonWire.decode<Holder>(JsonWire.encode(holder)).unwrap();
	if (JsonWire.encode(again.items[0]) != JsonWire.encode(full) || again.byId.get(1)?.extra != 2)
		return 12;
	return 42;
}
