package runtime;

#if wasm
/**
 * Dynamic objects for Wasm, which has no native dynamic-object runtime. HashLink uses its own
 * `HDYNOBJ` instead. Fields keep insertion order.
 */
class DynamicObject {
	final indices:Map<String, Int> = [];
	final names:Array<String> = [];
	final values:Array<Dynamic> = [];

	/** An object with no fields. */
	public function new() {}

	/** Allocation for `{...}` literals typed as Dynamic. */
	public static function create():DynamicObject
		return new DynamicObject();

	/** Field initialization for `{...}` literals typed as Dynamic. */
	public static function initialize(object:DynamicObject, name:String, value:Dynamic):Void
		object.set(name, value);

	/** The dynamic object behind `value`, or null when it is any other value. */
	public static function of(value:Dynamic):Null<DynamicObject>
		return value is DynamicObject ? cast value : null;

	/** The value of the field `name`, or null when there is none. */
	public function get(name:String):Dynamic {
		var index = indices.get(name);
		return index == null ? null : values[index];
	}

	/** Sets the field `name` to `value`, adding it after the others when it is new. */
	public function set(name:String, value:Dynamic):Void {
		var index = indices.get(name);
		if (index == null) {
			indices.set(name, names.length);
			names.push(name);
			values.push(value);
		} else
			values[index] = value;
	}

	/** Whether the object has the field `name`. */
	public function has(name:String):Bool
		return indices.exists(name);

	/** Removes a field, keeping the insertion order of the rest. */
	public function remove(name:String):Bool {
		var index = indices.get(name);
		if (index == null)
			return false;
		names.splice(index, 1);
		values.splice(index, 1);
		indices.remove(name);
		for (later in index...names.length)
			indices.set(names[later], later);
		return true;
	}

	/** How many fields the object has. */
	public function count():Int
		return names.length;

	/** The name of the field `index`, in insertion order, or null outside them. */
	public function nameAt(index:Int):Null<String>
		return index < 0 || index >= names.length ? null : names[index];

	/** The object as `{name: value, ...}`. */
	public function toString():String {
		var output = new std.text.StringBuilder();
		output.append("{");
		for (index in 0...names.length) {
			if (index > 0)
				output.append(", ");
			output.append(names[index]);
			output.append(" : ");
			output.append('${values[index]}');
		}
		output.append("}");
		return output.toString();
	}
}
#end
