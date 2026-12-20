package haxeon.ui.core;

import std.reflect.Mirror;

/**
 * Two descriptions compared field by field, as the compiler's synthesized equality compares a struct: each field by its
 * own equality, an array element by element. It reads the fields by reflection, so it costs a lookup per field: it is for
 * the rebuild report (`UiDiagnostics.explainRebuilds`), which names the field that made a body run again.
 */
class DescriptionFields {
	/** The first field, in declaration order, in which `previous` and `next` differ; null when every field is equal. */
	public static function firstUnequal(previous:View, next:View):Null<String> {
		var nextMirror = Mirror.of(next);
		for (field in Mirror.of(previous).fields())
			if (!same(field.value, nextMirror.field(field.name)))
				return field.name;
		return null;
	}

	static function same(left:Null<Any>, right:Null<Any>):Bool {
		if (left is Array && right is Array) {
			var before = Mirror.of(left).fields(), after = Mirror.of(right).fields();
			if (before.length != after.length)
				return false;
			for (index in 0...before.length)
				if (!same(before[index].value, after[index].value))
					return false;
			return true;
		}
		var leftValue:Dynamic = left, rightValue:Dynamic = right;
		return std.Equality.equals(leftValue, rightValue);
	}
}
