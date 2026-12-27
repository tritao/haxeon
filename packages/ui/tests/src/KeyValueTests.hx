import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.StateStore;
import std.test.Expect;

class KeyValueMain {
	final context = new BuildContext(new StateStore());
	final body:() -> Int = answer;
	static function answer():Int return 42;
	public function new() {
		@:privateAccess context.withSlot(new Key("known"), body);
	}
	public function perform(count:Int):Int {
		var done = 0;
		for (_ in 0...count) {
			if (@:privateAccess context.withSlot(new Key("known"), body) == 42) done++;
		}
		return done;
	}
	public static function keyedScopes():Void {
		var root = Slot.root();
		if (root.child(new Key("same")) != root.child(new Key("same"))) return Expect.fail("check 1");
		var left = root.child(new Key("ab")).child(new Key("c")).nodeId("leaf");
		var right = root.child(new Key("a")).child(new Key("bc")).nodeId("leaf");
		if (left.equals(right)) throw new Exception("Key path boundaries collided");
		var unicode = "a:b|λ/😀";
		if (new Key(unicode).rawValue != unicode) throw new Exception("Key contents changed");
		for (invalid in [null, ""]) {
			var rejected = false;
			try new Key(invalid) catch (error:Exception) {
				if ('$error' != "Widget keys must not be empty") throw error;
				rejected = true;
			}
			if (!rejected) throw new Exception("Invalid key accepted");
		}
		var main = new KeyValueMain();
		main.perform(8);
		var done = 0;
		Expect.noAllocations("scoped-keys", () -> done = main.perform(1024));
		Expect.equal(done, 1024);
	}
}

@:test function keyedScopes():Void
	KeyValueMain.keyedScopes();
