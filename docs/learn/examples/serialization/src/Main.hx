import std.json.Json;
import std.toml.Toml;
import std.wire.WireError;

enum Role:String {
	Admin = "admin";
	Member = "member";
}

class Account {
	public function new(public final id:Int64,
			@:rename("display_name") public final displayName:String,
			public final role:Role) {}
}

class AppConfig {
	public final host:String = "127.0.0.1";

	public function new(public final port:Int, public final role:Role) {}
}

function roundTripJson():Result<String, WireError> {
	final text = Json.encode(Account(5_000_000_000, "Ada", Role.Admin));
	final restored = Json.decode<Account>(text)?;
	return Ok('$text\n${restored.displayName} (${restored.role.rawValue})');
}

function loadToml():Result<String, WireError> {
	final source = 'port = 8443\nrole = "member"\n';
	final config = Toml.decode<AppConfig>(source)?;
	return Ok('${config.host}:${config.port} (${config.role.rawValue})');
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
