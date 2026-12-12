enum DeferredInlineMapValue {
	Empty;
	Number(value:Int);
}

class InlineEnumMapKey {
	public function new() {}
}
struct InlineLayoutAnchor {
	public final value:Int;
	public function new(value:Int) this.value = value;
}

/**
 * A map by identity that is not `@:generic`: its enum and struct instances get physical owners, and `InlineTable<Dynamic, Dynamic>`
 * is the erased class, whose calls dispatch to them.
 */
class InlineTable<K, V> {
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

class ErasedInlineEnumMapCase {
	// Register another physical owner without constructing it on the entry path.
	public static function unused():Bool
		return new InlineTable<InlineEnumMapKey, DeferredInlineMapValue>().exists(new InlineEnumMapKey());

	public static function run():Int {
		var key = new InlineEnumMapKey();
		var numbers = new InlineTable<InlineEnumMapKey, Int>();
		var values = new InlineTable<InlineEnumMapKey, InlineLayoutAnchor>();
		var erased:InlineTable<Dynamic, Dynamic> = numbers;
		erased.set(key, 42);
		return !values.exists(key) && numbers.get(key) == 42 ? 42 : 1;
	}
}
function main():Int return ErasedInlineEnumMapCase.run();
