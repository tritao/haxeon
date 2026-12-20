package haxeon.ui.core;

import runtime.DynamicAccess;

/**
 * Two descriptions compared field by field, as the compiler's synthesized equality compares a struct: each field by its
 * own equality, an array element by element. It reads the fields by reflection, so it costs a lookup per field: it is for
 * the rebuild report (`UiDiagnostics.explainRebuilds`), which names the field that made a body run again.
 */
class DescriptionFields {
	/** The first field, in declaration order, in which `previous` and `next` differ; null when every field is equal. */
	public static function firstUnequal(previous:View, next:View):Null<String> {
		for (field in DynamicAccess.fields(previous))
			if (!same(DynamicAccess.field(previous, field), DynamicAccess.field(next, field)))
				return field;
		return null;
	}

	static function same(left:Dynamic, right:Dynamic):Bool {
		if (left is Array && right is Array) {
			var before:Array<Dynamic> = cast left, after:Array<Dynamic> = cast right;
			if (before.length != after.length)
				return false;
			for (index in 0...before.length)
				if (!same(before[index], after[index]))
					return false;
			return true;
		}
		return std.Equality.equals(left, right);
	}
}
