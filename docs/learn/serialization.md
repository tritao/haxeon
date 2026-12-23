# Typed JSON and TOML serialization

Haxeon generates typed codecs directly from your declarations for plain JSON (`std.json.Json`) and TOML
(`std.toml.Toml`), using the same schema model as [wire formats](wire-and-rpc.md) without a version envelope.

- `Json.encode(value)` writes plain JSON: `Int64` is emitted as a JSON number, `Map<String, V>` and `Map<Int, V>` as
  JSON objects, and classes, structs, or typedefs as objects keyed by their field names.
- `Json.decode<T>(text)` returns `Result<T, WireError>`. Unknown fields are ignored, missing `Null<T>` fields decode
  as `null`, and fields with default initializers keep their defaults when omitted.
- `Toml.decode<T>(text)` decodes TOML tables, nested `[sections]`, and `[[arrays]]` of tables into the same typed
  models, returning `Result<T, WireError>`.
- **Raw-value enums** (`enum Role:String`, `enum StatusCode:Int`) serialize directly as their underlying string or
  integer values and reject unknown raw values on decode.
- **`@:rename("name")`**, or `@:name("name")`, overrides the serialized key of a field or the wire name of an enum case.
- **`@:omitNull`** on a nullable field — or on a whole class, typedef, or enum — omits `null` fields when encoding.
- **`@:wire(tag = "type")`** on an enum encodes cases as internally-tagged objects (`{"type":"user_joined","user":"Ada"}`),
  with the tag field accepted in any position on decode.
- **`@:wire(string)`** on an enum whose cases have no payload encodes each as its wire name (`"North"`) instead of
  `{"North":[]}`, in `JsonWire` and `MessagePack` too.
- **`JsonValue` passthrough**: a field typed as `JsonValue` embeds or captures arbitrary untyped JSON without losing
  type safety on the surrounding model.
- **JSON Schema**: `JsonSchema.of<T>()` (`std.wire.JsonSchema`) gives the schema of exactly what `Json.encode` writes for
  a `T`, and `JsonSchema.toJson<T>()` its text, a constant of the program. `/** */` comments become descriptions, and `@:min`, `@:max`, `@:minLength`,
  `@:maxLength`, `@:pattern`, `@:minItems` and `@:maxItems` on a field its limits.

```haxe
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.toml.Toml;
import std.wire.WireError;

enum Role:String {
	Admin = "admin";
	Member = "member";
}

enum StatusCode:Int {
	Ok = 200;
	NotFound = 404;
}

@:wire(tag = "type")
@:omitNull
enum Event {
	@:rename("user_joined") Joined(user:String, note:Null<String>);
	Ping;
}

@:omitNull
class Account {
	public function new(public final id:Int64,
			@:rename("display_name") public final displayName:String,
			public final role:Role,
			public final status:StatusCode,
			public final bio:Null<String>,
			public final metadata:JsonValue) {}
}

class ServerConfig {
	public final host:String = "127.0.0.1";

	public function new(public final port:Int,
			@:rename("tls_cert") public final tlsCert:Null<String>) {}
}

class AppConfig {
	public function new(public final name:String,
			public final role:Role,
			public final server:ServerConfig,
			public final events:Array<Event>) {}
}

function roundTripJson():Result<String, WireError> {
	final meta = JsonValue.Object(JsonObject.of([
		JsonField("plan", JsonValue.Text("pro")),
		JsonField("seats", JsonValue.Integer(5))
	]));
	final account = Account(5_000_000_000, "Ada", Role.Admin, StatusCode.Ok, null, meta);
	final text = Json.encode(account);
	final restored = Json.decode<Account>(text)?;
	final eventText = Json.encode(Event.Joined("Ada", null));
	final event = Json.decode<Event>(eventText)?;
	final eventLabel = switch event {
		case Joined(user, note): '$user (${note ?? "no note"})';
		case Ping: "ping";
	};
	return Ok('json=$text\n'
		+ 'account=${restored.displayName} id=${restored.id} role=${restored.role.rawValue}'
		+ ' status=${restored.status.rawValue} plan=${restored.metadata.field("plan")?.asText() ?? "?"}\n'
		+ 'event=$eventText -> $eventLabel');
}

function loadToml():Result<String, WireError> {
	final source =
		'
name = "studio"
role = "member"

[server]
port = 8443

[[events]]
type = "user_joined"
user = "Grace"

[[events]]
type = "Ping"
';
	final config = Toml.decode<AppConfig>(source)?;
	return Ok('toml=${config.name} role=${config.role.rawValue}'
		+ ' ${config.server.host}:${config.server.port}'
		+ ' tls=${config.server.tlsCert ?? "off"} events=${config.events.length}');
}

function main():Void {
	switch roundTripJson() {
		case Ok(summary): println(summary);
		case Err(error): println('JSON error: $error');
	}
	switch loadToml() {
		case Ok(summary): println(summary);
		case Err(error): println('TOML error: $error');
	}
}
```

```text title="Output"
json={"id":5000000000,"display_name":"Ada","role":"admin","status":200,"metadata":{"plan":"pro","seats":5}}
account=Ada id=5000000000 role=admin status=200 plan=pro
event={"type":"user_joined","user":"Ada"} -> Ada (no note)
toml=studio role=member 127.0.0.1:8443 tls=off events=2
```

[Example project](examples/serialization/)

[JSON](../reference/JSON.md), [JsonWire](../reference/JSON_WIRE.md), and [MessagePack](../reference/MESSAGEPACK.md)
