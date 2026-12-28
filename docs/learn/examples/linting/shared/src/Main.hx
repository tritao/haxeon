import std.collections.ReadonlyArray;
import std.thread.Once;

class Config {
	public function new(public final name:String, public final words:ReadonlyArray<String>) {}
}

class Settings {
	static final CONFIG = Once<Config>();

	public static function config():Config
		return CONFIG.get(() -> loadConfig());

	static function loadConfig():Config {
		println("loading");
		return Config("demo", ["once", "only"]);
	}
}

function main():Void {
	println(Settings.config().name);
	println(Settings.config().words.join(" "));
}
