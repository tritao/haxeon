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
