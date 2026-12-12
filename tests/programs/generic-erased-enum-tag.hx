enum DeferredTagMapValue {
	Rapid;
	Cut;
}

class TagEnumMapKey {
	public function new() {}
}
struct TagLayoutAnchor {
	public final value:Int;
	public function new(value:Int) this.value = value;
}

/**
 * A map by identity that is not `@:generic`: its enum and struct instances get physical owners, and `TagTable<Dynamic, Dynamic>`
 * is the erased class, whose calls dispatch to them.
 */
class TagTable<K, V> {
	final keys:Array<K> = [];
	final values:Array<V> = [];

	public function new() {}

	public function set(key:K, value:V):Void {
		var index = keys.indexOf(key);
		if (index < 0) {
			keys.push(key);
			values.push(value);
		} else
			values[index] = value;
	}

	public function get(key:K):Null<V> {
		var index = keys.indexOf(key);
		return index < 0 ? null : values[index];
	}

	public function exists(key:K):Bool
		return keys.indexOf(key) >= 0;
}

class ErasedTagEnumMapCase {
	// Register another physical owner without constructing it on the entry path.
	public static function unused():Bool
		return new TagTable<TagEnumMapKey, DeferredTagMapValue>().exists(new TagEnumMapKey());

	public static function run():Int {
		var key = new TagEnumMapKey();
		var numbers = new TagTable<TagEnumMapKey, Int>();
		var values = new TagTable<TagEnumMapKey, TagLayoutAnchor>();
		var erased:TagTable<Dynamic, Dynamic> = numbers;
		erased.set(key, 42);
		return !values.exists(key) && numbers.get(key) == 42 ? 42 : 1;
	}
}
function main():Int return ErasedTagEnumMapCase.run();
