// A type parameter's value compared to null is tested where its representation can be null and is never null where it
// cannot, in the class's code and in each specialization.
class Table<T> {
	final entries:Map<String, T> = [];

	public function new() {}

	public function put(name:String, value:T):Void
		entries.set(name, value);

	public function get(name:String):T
		return cast entries.get(name);

	public function required(name:String):T {
		var found = get(name);
		if (found == null)
			throw 'missing $name';
		return found;
	}

	public function present(name:String):Bool
		return null != get(name);
}

function main():Int {
	var texts = new Table<String>(), counts = new Table<Int>();
	texts.put("a", "x");
	counts.put("a", 40);
	var thrown = 0;
	try {
		texts.required("b");
	} catch (message:Exception) {
		thrown = message.message == "missing b" ? 1 : 0;
	}
	if (texts.required("a") != "x" || !texts.present("a") || texts.present("b") || !counts.present("a"))
		return 1;
	return counts.required("a") + thrown + (counts.present("b") ? 0 : 1);
}
