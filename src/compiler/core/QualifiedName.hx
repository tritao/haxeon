package compiler.core;

import compiler.core.ByteText;

/** Operations on canonical dot-separated compiler names. */
class QualifiedName {
	public static function parent(path:String):Null<String> {
		var separator = path.findLast(".");
		return separator == null ? null : path.slice(path.startIndex(), separator);
	}

	public static function parentOrEmpty(path:String):String {
		var value = parent(path);
		return value == null ? "" : value;
	}

	public static function first(path:String):String {
		var separator = path.find(".");
		return separator == null ? path : path.slice(path.startIndex(), separator);
	}

	public static function last(path:String):String {
		var separator = path.findLast(".");
		return separator == null ? path : path.slice(path.indexAfter(separator));
	}

	/** Whether `path` is `owner + "." + name`, found without building it. */
	public static function isMember(path:String, owner:String, name:String):Bool
		return path.byteLength() == owner.byteLength() + 1 + name.byteLength()
			&& ByteText.at(path, owner.byteLength()) == ".".code && path.startsWith(owner) && path.endsWith(name);

	public static function split(path:String):Array<String> {
		var parts:Array<String> = [], length = path.byteLength(), start = 0;
		for (cursor in 0...length)
			if (ByteText.at(path, cursor) == ".".code) {
				parts.push(ByteText.slice(path, start, cursor));
				start = cursor + 1;
			}
		parts.push(ByteText.slice(path, start, length));
		return parts;
	}

	/**
	 * `table` by owner, then by the last component of its names: for a `name` without a dot, `table.get(owner + "." + name)` is
	 * `byOwner(table).get(owner).get(name)`, found without building the qualified name.
	 */
	public static function byOwner<V>(table:Map<String, V>):Map<String, Map<String, V>> {
		var result:Map<String, Map<String, V>> = [];
		for (key => value in table) {
			var separator = key.findLast(".");
			if (separator == null)
				continue;
			var owner = key.slice(key.startIndex(), separator), members = result.get(owner);
			if (members == null) {
				members = [];
				result.set(owner, members);
			}
			members.set(key.slice(key.indexAfter(separator)), value);
		}
		return result;
	}
}
