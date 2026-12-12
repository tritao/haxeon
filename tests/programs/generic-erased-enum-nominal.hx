enum DeferredNominalMapValue {
	Empty;
	Link(next:DeferredNominalMapValue);
}

class NominalEnumMapKey {
	public function new() {}
}
struct NominalLayoutAnchor {
	public final value:Int;
	public function new(value:Int) this.value = value;
}

/**
 * A map by identity that is not `@:generic`: its enum and struct instances get physical owners, and `NominalTable<Dynamic, Dynamic>`
 * is the erased class, whose calls dispatch to them.
 */
class NominalTable<K, V> {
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

class ErasedNominalEnumMapCase {
	// Register another physical owner without constructing it on the entry path.
	public static function unused():Bool
		return new NominalTable<NominalEnumMapKey, DeferredNominalMapValue>().exists(new NominalEnumMapKey());

	public static function run():Int {
		var key = new NominalEnumMapKey();
		var numbers = new NominalTable<NominalEnumMapKey, Int>();
		var values = new NominalTable<NominalEnumMapKey, NominalLayoutAnchor>();
		var erased:NominalTable<Dynamic, Dynamic> = numbers;
		erased.set(key, 42);
		return !values.exists(key) && numbers.get(key) == 42 ? 42 : 1;
	}
}
function main():Int return ErasedNominalEnumMapCase.run();
