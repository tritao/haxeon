/** An interface method implemented by a method a class inherits from a generic base, in the base's own parameter. */
interface Readable {
	function get(index:Int):String;
}

class Holder<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;

	public function get(index:Int):T
		return value;
}

class Named extends Holder<String> implements Readable {
	public function new()
		super("xy");
}

function main():Int {
	var readable:Readable = new Named();
	return readable.get(0).byteLength() + 40;
}
