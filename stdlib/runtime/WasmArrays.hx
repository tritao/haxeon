package runtime;

#if wasm
/**
 * Shared Wasm implementations of Array algorithms (`joinStrings`, `indexOf`, `remove`, `reverse`, `unshift`, `insert`,
 * `shift`) built on top of the minimal array representation primitives (`length`, `[]`, `[]=`, `push`, `truncate`).
 */
class WasmArrays {
	/** `values.join(separator)` for `Array<String>`; null elements and a null separator concatenate as `"null"`. */
	@:pure public static function joinStrings(values:Array<String>, separator:String):String {
		var len = values.length;
		var result = "";
		for (index in 0...len) {
			if (index > 0)
				result += separator;
			result += values[index];
		}
		return result;
	}

	/** `values.indexOf(value)`: first index of an element equal to `value`, or `-1`. */
	@:pure public static function indexOf<T>(values:Array<T>, value:T):Int {
		var len = values.length;
		for (index in 0...len)
			if (values[index] == value)
				return index;
		return -1;
	}

	/** `values.remove(value)`: removes the first element equal to `value`, returning whether one was found. */
	public static function remove<T>(values:Array<T>, value:T):Bool {
		var len = values.length;
		for (index in 0...len) {
			if (values[index] == value) {
				var cursor = index + 1;
				while (cursor < len) {
					values[cursor - 1] = values[cursor];
					cursor++;
				}
				values.truncate(len - 1);
				return true;
			}
		}
		return false;
	}

	/** `values.reverse()`: reverses the elements in place. */
	public static function reverse<T>(values:Array<T>):Void {
		var left = 0, right = values.length - 1;
		while (left < right) {
			var tmp = values[left];
			values[left] = values[right];
			values[right] = tmp;
			left++;
			right--;
		}
	}

	/** `values.unshift(value)`: inserts `value` at index 0 and returns the new length. */
	public static function unshift<T>(values:Array<T>, value:T):Int {
		var len = values.length;
		values.push(value);
		var index = len;
		while (index > 0) {
			values[index] = values[index - 1];
			index--;
		}
		values[0] = value;
		return len + 1;
	}

	/** `values.insert(pos, value)`: inserts `value` before `pos`; a negative index counts from the end. */
	public static function insert<T>(values:Array<T>, pos:Int, value:T):Void {
		var len = values.length;
		var index = pos < 0 ? pos + len : pos;
		if (index < 0)
			index = 0;
		else if (index > len)
			index = len;
		values.push(value);
		var cursor = len;
		while (cursor > index) {
			values[cursor] = values[cursor - 1];
			cursor--;
		}
		values[index] = value;
	}

	/** `values.shift()`: removes and returns the first element, or `null` when the array is empty. */
	public static function shift<T>(values:Array<T>):Null<T> {
		var len = values.length;
		if (len == 0)
			return null;
		var first = values[0];
		var index = 1;
		while (index < len) {
			values[index - 1] = values[index];
			index++;
		}
		values.truncate(len - 1);
		return first;
	}
}
#end
