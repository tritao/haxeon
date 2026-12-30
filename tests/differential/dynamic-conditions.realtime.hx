// A Dynamic value reads as a Bool where one is needed: a condition, `!`, `&&` and `||`, as in Haxe.

class Main {
	static function main() {
		var parsed:Dynamic = {ok: false, on: true, items: [1, 2, 3]};
		if (!parsed.ok)
			println("not ok");
		if (parsed.on)
			println("on");
		println(parsed.on && !parsed.ok ? "mixed" : "same");
		println(parsed.ok || parsed.on);
		var count = 0;
		var state:Dynamic = {more: true};
		while (state.more) {
			count++;
			state.more = count < 3;
		}
		do count++ while (state.more);
		println(count);
		println([for (i in 0...4) if (parsed.on) i].length);
	}
}
