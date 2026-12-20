import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

class TypedSerdeMain {
	static function runProgram(source:String, label:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var status = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (status != 42)
			throw '$label failed with exit code $status (expected 42)';
	}

	static function expectCompileError(source:String, label:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var rejected = false;
		try
			compiler.compile("Main")
		catch (_:CompileError)
			rejected = true;
		if (!rejected)
			throw '$label was expected to fail compilation';
	}

	static function main():Void {
		// 1. Plain JSON encode/decode: no envelope, Int64 as plain number, Map<String, V> and Map<Int, V> as {},
		// @:rename, @:omitNull (field + type), raw-value enums, JsonValue passthrough, and MessagePack @:omitNull round-trip.
		runProgram('
import std.json.Json;
import std.json.JsonValue;
import std.json.JsonObject;
import std.json.JsonField;
import std.wire.MessagePack;
import std.wire.JsonWire;

enum Role:String {
	User = "user";
	Assistant = "assistant";
}

enum StatusCode:Int {
	Ok = 200;
	NotFound = 404;
}

@:omitNull
typedef Patch = {
	@:rename("full_name") var fullName:String;
	var bio:Null<String>;
	var age:Null<Int>;
}

class Message {
	public final id:Int64;
	public final role:Role;
	public final status:StatusCode;
	@:rename("text_body") public final textBody:String;
	@:omitNull public final note:Null<String>;
	public final meta:Map<String, Int>;
	public final indexed:Map<Int, String>;
	public final raw:JsonValue;
	public final patch:Patch;

	public function new(id:Int64, role:Role, status:StatusCode, textBody:String, note:Null<String>,
			meta:Map<String, Int>, indexed:Map<Int, String>, raw:JsonValue, patch:Patch) {
		this.id = id;
		this.role = role;
		this.status = status;
		this.textBody = textBody;
		this.note = note;
		this.meta = meta;
		this.indexed = indexed;
		this.raw = raw;
		this.patch = patch;
	}
}

class WireOptional {
	public final name:String;
	@:omitNull public final extra:Null<String>;
	@:omitNull public final count:Null<Int>;

	public function new(name:String, extra:Null<String>, count:Null<Int>) {
		this.name = name;
		this.extra = extra;
		this.count = count;
	}
}

function main():Int {
	var rawObj = JsonValue.Object(JsonObject.of([
		JsonField("k", JsonValue.Text("v")),
		JsonField("n", JsonValue.Integer(99))
	]));
	var msg = new Message(
		5000000000,
		Role.Assistant,
		StatusCode.NotFound,
		"hello",
		null,
		["b" => 2, "a" => 1],
		[2 => "two", 1 => "one"],
		rawObj,
		{fullName: "Ada", bio: null, age: 36}
	);
	var encoded = Json.encode(msg);
	if (encoded.find("\\"version\\"") != null) return 1;
	if (encoded.find("5000000000") == null) return 2;
	if (encoded.find("\\"i64:") != null) return 3;
	if (encoded.find("\\"role\\":\\"assistant\\"") == null) return 4;
	if (encoded.find("\\"status\\":404") == null) return 5;
	if (encoded.find("\\"text_body\\":\\"hello\\"") == null) return 6;
	if (encoded.find("\\"note\\"") != null) return 7;
	if (encoded.find("\\"meta\\":{\\"a\\":1,\\"b\\":2}") == null) return 8;
	if (encoded.find("\\"indexed\\":{\\"1\\":\\"one\\",\\"2\\":\\"two\\"}") == null) return 9;
	if (encoded.find("\\"raw\\":{\\"k\\":\\"v\\",\\"n\\":99}") == null) return 10;
	if (encoded.find("\\"full_name\\":\\"Ada\\"") == null) return 11;
	if (encoded.find("\\"bio\\"") != null) return 12;
	if (encoded.find("\\"age\\":36") == null) return 13;

	var decoded = switch Json.decode<Message>(encoded) {
		case Ok(v): v;
		case Err(_): return 14;
	};
	if (decoded.id != 5000000000) return 15;
	if (decoded.role != Role.Assistant) return 16;
	if (decoded.status != StatusCode.NotFound) return 17;
	if (decoded.textBody != "hello") return 18;
	if (decoded.note != null) return 19;
	if (decoded.meta.get("a") != 1 || decoded.meta.get("b") != 2) return 20;
	if (decoded.indexed.get(1) != "one" || decoded.indexed.get(2) != "two") return 21;
	if (decoded.raw.field("k")?.asText() != "v") return 22;
	if (decoded.raw.field("n")?.asInteger() != 99) return 23;
	if (decoded.patch.fullName != "Ada" || decoded.patch.bio != null || decoded.patch.age != 36) return 24;

	// Invalid raw enum value must fail decode.
	if (Json.decode<Role>("\\"invalid\\"").match(Ok(_))) return 25;
	if (Json.decode<StatusCode>("999").match(Ok(_))) return 26;

	// @:omitNull round-trip in MessagePack and JsonWire (exact field count header).
	var w1 = new WireOptional("only", null, 7);
	var mp = MessagePack.decode<WireOptional>(MessagePack.encode(w1));
	switch mp {
		case Ok(v) if (v.name == "only" && v.extra == null && v.count == 7):
		case _: return 27;
	}
	var jw = JsonWire.decode<WireOptional>(JsonWire.encode(w1));
	switch jw {
		case Ok(v) if (v.name == "only" && v.extra == null && v.count == 7):
		case _: return 28;
	}
	return 42;
}
', "plain JSON + schema attributes");

		// 2. Internally-tagged enums via @:wire(tag = "type") in JSON (including out-of-order tag, @:rename, @:omitNull).
		runProgram('
import std.json.Json;

@:wire(tag = "type")
@:omitNull
enum Event {
	@:rename("go_to") Move(x:Int, y:Int, label:Null<String>);
	Stop;
}

function main():Int {
	var e1 = Event.Move(10, 20, null);
	var s1 = Json.encode(e1);
	if (s1 != "{\\"type\\":\\"go_to\\",\\"x\\":10,\\"y\\":20}") return 1;
	switch Json.decode<Event>(s1) {
		case Ok(Move(10, 20, null)):
		case _: return 2;
	}

	// Out-of-order tag field in JSON object.
	switch Json.decode<Event>("{\\"y\\":30,\\"label\\":\\"hi\\",\\"x\\":5,\\"type\\":\\"go_to\\"}") {
		case Ok(Move(5, 30, "hi")):
		case _: return 3;
	}

	// Nullary case.
	var s2 = Json.encode(Event.Stop);
	if (s2 != "{\\"type\\":\\"Stop\\"}") return 4;
	switch Json.decode<Event>(s2) {
		case Ok(Stop):
		case _: return 5;
	}

	// Unknown or missing tag fails.
	if (Json.decode<Event>("{\\"type\\":\\"Unknown\\"}").match(Ok(_))) return 6;
	if (Json.decode<Event>("{\\"x\\":1}").match(Ok(_))) return 7;
	return 42;
}
',
			"internally-tagged enums in JSON");

		// 3. TOML typed decode (sections, arrays of tables, maps, defaults, absent Null<T>, @:rename, raw enums, tagged enums).
		runProgram('
import std.toml.Toml;

enum Mode:String {
	Dev = "dev";
	Prod = "prod";
}

@:wire(tag = "kind")
enum Source {
	@:rename("git_repo") Git(url:String, rev:Null<String>);
	Local(path:String);
}

class ServerConfig {
	public final host:String = "127.0.0.1";
	public final port:Int;
	@:rename("tls_cert") public final tlsCert:Null<String>;
	public function new(port:Int, tlsCert:Null<String>) {
		this.port = port;
		this.tlsCert = tlsCert;
	}
}

class AppConfig {
	public final name:String;
	public final mode:Mode;
	public final big:Int64;
	public final server:ServerConfig;
	public final tags:Array<String>;
	public final env:Map<String, String>;
	public final sources:Array<Source>;

	public function new(name:String, mode:Mode, big:Int64, server:ServerConfig, tags:Array<String>,
			env:Map<String, String>, sources:Array<Source>) {
		this.name = name;
		this.mode = mode;
		this.big = big;
		this.server = server;
		this.tags = tags;
		this.env = env;
		this.sources = sources;
	}
}

function main():Int {
	var text = "
name = \\"demo\\"
mode = \\"prod\\"
big = 9000000000
tags = [\\"web\\", \\"api\\"]
ignored_extra = 123

[server]
port = 8443

[env]
LOG = \\"info\\"
REGION = \\"eu\\"

[[sources]]
kind = \\"git_repo\\"
url = \\"https://example.com/repo.git\\"

[[sources]]
path = \\"../lib\\"
kind = \\"Local\\"
";
	var cfg = switch Toml.decode<AppConfig>(text) {
		case Ok(v): v;
		case Err(_): return 1;
	};
	if (cfg.name != "demo") return 2;
	if (cfg.mode != Mode.Prod) return 3;
	if (cfg.big != 9000000000) return 4;
	if (cfg.server.host != "127.0.0.1") return 5;
	if (cfg.server.port != 8443) return 6;
	if (cfg.server.tlsCert != null) return 7;
	if (cfg.tags.length != 2 || cfg.tags[0] != "web" || cfg.tags[1] != "api") return 8;
	if (cfg.env.get("LOG") != "info" || cfg.env.get("REGION") != "eu") return 9;
	if (cfg.sources.length != 2) return 10;
	switch cfg.sources[0] {
		case Git("https://example.com/repo.git", null):
		case _: return 11;
	}
	switch cfg.sources[1] {
		case Local("../lib"):
		case _: return 12;
	}
	// Invalid TOML or missing required nested field must fail.
	if (Toml.decode<AppConfig>("name = \\"only\\"").match(Ok(_))) return 13;
	if (Toml.decode<AppConfig>("not = valid = toml").match(Ok(_))) return 14;
	return 42;
}
', "TOML typed decode");

		// 4. Schema validation errors.
		expectCompileError('
import std.json.Json;
class Bad { @:omitNull public final x:Int = 1; public function new() {} }
function main():Int { Json.encode(new Bad()); return 0; }
',
			"@:omitNull on non-nullable field");

		expectCompileError('
import std.json.Json;
@:wire(tag = "type")
enum BadTag { Case(type:String); }
function main():Int { Json.encode(BadTag.Case("a")); return 0; }
',
			"tag field collision with enum parameter");

		Sys.println("PASS: unified typed JSON/TOML serialization and schema attributes");
	}
}
