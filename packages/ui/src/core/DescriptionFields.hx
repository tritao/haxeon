package haxeon.ui.core;

#if haxeon_ui_explain_rebuilds
import std.reflect.Mirror;
#end

/**
 * Two descriptions compared field by field, as the compiler's synthesized equality compares a struct: each field by its
 * own equality, an array element by element. It reads the fields by reflection, so it costs a lookup per field and pulls in
 * `std.reflect.Mirror`: it is compiled only with `-D haxeon_ui_explain_rebuilds` for the rebuild report
 * (`UiDiagnostics.explainRebuilds`), which names the field that made a body run again.
 */
class DescriptionFields {
	/** The first field, in declaration order, in which `previous` and `next` differ; null when every field is equal or when built without `-D haxeon_ui_explain_rebuilds`. */
	public static function firstUnequal(previous:View, next:View):Null<String> {
		#if haxeon_ui_explain_rebuilds
		var nextMirror = Mirror.of(next);
		for (field in Mirror.of(previous).fields()) {
			if (!same(field.value, nextMirror.field(field.name)))
				return field.name;
		}
		#end
		return null;
	}

	#if haxeon_ui_explain_rebuilds
	static function same(left:Null<Any>, right:Null<Any>):Bool {
		if (left is Array && right is Array) {
			var before = Mirror.of(left).fields(), after = Mirror.of(right).fields();
			if (before.length != after.length)
				return false;
			for (index in 0...before.length) {
				if (!same(before[index].value, after[index].value))
					return false;
			}
			return true;
		}
		// Reflected Mirror field values have erased runtime types; Equality.equals dispatches Equatable via Dynamic.
		var leftValue:Dynamic = left, rightValue:Dynamic = right;
		return std.Equality.equals(leftValue, rightValue);
	}
	#end
}
