// A Dynamic value reads as a Bool where one is needed: a condition, `!`, `&&` and `||`, as in Haxe.
class Main {
	static function main() {
		var parsed:Dynamic = haxe.Json.parse('{"ok":false,"on":true,"items":[1,2,3]}');
		if (!parsed.ok)
			Sys.println("not ok");
		if (parsed.on)
			Sys.println("on");
		Sys.println(parsed.on && !parsed.ok ? "mixed" : "same");
		Sys.println(parsed.ok || parsed.on);
		var count = 0;
		var state:Dynamic = {more: true};
		while (state.more) {
			count++;
			state.more = count < 3;
		}
		do count++ while (state.more);
		Sys.println(count);
		Sys.println([for (i in 0...4) if (parsed.on) i].length);
	}
}
