import std.wire.JsonWire;

// JsonWire sorts string and named enum map keys by their UTF-8 bytes, in a program that loads no other codec: this one
// must not import `std.wire.MessagePack`, `std.wire.MessagePackWriter` or `std.json.Json`. The exit code is the first
// check that failed.

enum Tone {
	Zulu;
	Alpha;
}

typedef Tally = {
	var counts:Map<String, Int>;
	var groups:Map<String, Map<String, Bool>>;
	var tones:Map<Tone, String>;
}

function main():Int {
	// U+FF61 sorts before U+1F600 by UTF-8 bytes, though not by UTF-16 units.
	final counts:Map<String, Int> = ["\u{1F600}" => 6, "b" => 3, "\u{E9}" => 4, "ab" => 2, "\u{FF61}" => 5, "a" => 1];
	final groups:Map<String, Map<String, Bool>> = ["y" => ["d" => true, "c" => false], "x" => []];
	final tones:Map<Tone, String> = [Zulu => "z", Alpha => "a"];
	final tally:Tally = {counts: counts, groups: groups, tones: tones};
	final text = JsonWire.encode(tally);
	final expected =
		'{"version":1,"value":{"counts":[["a",1],["ab",2],["b",3],["\u{E9}",4],["\u{FF61}",5],["\u{1F600}",6]],'
		+ '"groups":[["x",[]],["y",[["c",false],["d",true]]]],"tones":[["Alpha","a"],["Zulu","z"]]}}';
	if (text != expected)
		return 1;
	return switch JsonWire.decode<Tally>(text) {
		case Ok(decoded):
			if (JsonWire.encode(decoded) != text) 2;
			else if (decoded.counts["\u{1F600}"] != 6 || decoded.tones[Zulu] != "z") 3;
			else 42;
		case Err(_): 4;
	}
}
