// A method of a null String, an Array's length and a Dynamic value's field throw a catchable null access on null, as in Haxe; Reflect.field does not.
import runtime.DynamicAccess;

@:nullSafety(Off)
class Holder {
	public var text:String;
	public var other:Holder;

	public function new(text:String) {
		this.text = text;
	}
}

/** 1 when `read` throws a value `catch (e:Dynamic)` catches and an exception `catch (e:haxe.Exception)` catches. */
function throwsBoth(read:() -> Dynamic, message:String):Int {
	var caught = 0;
	try {
		read();
	} catch (e:Dynamic) {
		caught++;
	}
	try {
		read();
	} catch (e:Exception) {
		// Wasm names no field: its message is the one HashLink gives a null Dynamic.
		if (e.message != #if wasm "Null access" #else message #end)
			return 0;
		caught++;
	}
	return caught == 2 ? 1 : 0;
}

@:nullSafety(Off)
function lengthOf(text:String):Int
	return text.byteLength();

/** The second read of the same string is proven non-null by the first and stays unchecked. */
@:nullSafety(Off)
function twice(text:String):Int
	return text.byteLength() + text.byteLength();

@:nullSafety(Off)
function arrayLength(values:Array<Int>):Int
	return values.length;

/** An Int array write checks the array receiver before writing via OSetArray. */
@:nullSafety(Off)
function writeFirst(values:Array<Int>):Int {
	values[0] = 1;
	return 0;
}

@:nullSafety(Off)
function fieldOf(value:Dynamic):Dynamic
	return value.name;

@:nullSafety(Off)
function main():Int {
	var count = 0;
	var missing:String = null;
	count += throwsBoth(() -> lengthOf(missing), "Null access");
	count += throwsBoth(() -> twice(missing), "Null access");
	var noValues:Array<Int> = null;
	count += throwsBoth(() -> arrayLength(noValues), "Null access .length");
	count += throwsBoth(() -> writeFirst(noValues), "Null access");
	var holder = new Holder(null);
	count += throwsBoth(() -> holder.text.byteLength(), "Null access");
	count += throwsBoth(() -> holder.other.text, "Null access .text");
	if (lengthOf("abc") + twice("ab") + new Holder("held").text.byteLength() == 11)
		count++;
	var nothing:Dynamic = null;
	count += throwsBoth(() -> fieldOf(nothing), "Null access");
	count += throwsBoth(() -> nothing.name.length, "Null access");
	count += throwsBoth(() -> {
		nothing.name = "set";
		return 0;
	}, "Null access");
	// Reflect.field reads null of null, where a field read throws.
	if (DynamicAccess.field(nothing, "name") == null)
		count++;
	var named:Dynamic = {name: "named"};
	if (fieldOf(named) == "named" && (fieldOf(named):String).byteLength() == 5)
		count++;
	return count * 3 + 6;
}
