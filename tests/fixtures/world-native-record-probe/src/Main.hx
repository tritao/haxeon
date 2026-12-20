import world.Entity;

class Main {
	static function main():Int {
		var entity = new Entity(-9, 214),
			absent:Null<Entity> = null,
			present:Null<Entity> = entity,
			readAbsent = function():Bool return absent == null,
			readPresent = function():Bool {
				// A capture is not narrowed in the closure that reads it; a local of its own is.
				var read = present;
				return read != null && read.slot == (cast - 9) && read.generation == (cast 214);
			};
		return sizeof<Transform>() == 24 && alignof<Transform>() == 8 && offsetof<Transform>("x") == 0
			&& offsetof<Transform>("y") == 8
			&& offsetof<Transform>("z") == 16 && sizeof<Entity>() == 8 && alignof<Entity>() == 4
			&& offsetof<Entity>("slot") == 0
			&& offsetof<Entity>("generation") == 4 && entity.slot == -9 && entity.generation == 214
			&& entity.same(present) && absent == null
			&& present != null && readAbsent() && readPresent() ? 42 : 1;
	}
}
