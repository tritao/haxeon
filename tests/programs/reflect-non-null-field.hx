// ADR 0041 Stage 2: Reflect.setField(obj, f, null) and Reflect.deleteField(obj, f) throw on non-nullable
// reference fields of @:nullSafety(Strict) classes, while still allowing nullable fields and unchecked classes.
import runtime.DynamicAccess;

@:nullSafety(Strict)
class StrictHolder {
	public var label:String;
	public var opt:Null<String>;
	public var count:Int;

	public function new(label:String, opt:Null<String>, count:Int) {
		this.label = label;
		this.opt = opt;
		this.count = count;
	}
}

@:nullSafety(Off)
class LegacyHolder {
	public var label:String;

	public function new(label:String) {
		this.label = label;
	}
}

function main():Int {
	var strict = new StrictHolder("init", "present", 7);

	// Non-null write to a non-nullable field succeeds.
	DynamicAccess.setField(strict, "label", "updated");
	if (strict.label != "updated")
		return 1;

	// Writing null to a non-nullable reference field throws.
	var setThrew = false;
	try {
		DynamicAccess.setField(strict, "label", null);
	} catch (_:Dynamic) {
		setThrew = true;
	}
	if (!setThrew || strict.label != "updated")
		return 2;

	// Deleting a non-nullable reference field throws.
	var deleteThrew = false;
	try {
		DynamicAccess.deleteField(strict, "label");
	} catch (_:Dynamic) {
		deleteThrew = true;
	}
	if (!deleteThrew || strict.label != "updated")
		return 3;

	// Nullable field allows both setField(..., null) and deleteField.
	DynamicAccess.setField(strict, "opt", null);
	if (strict.opt != null)
		return 4;
	DynamicAccess.setField(strict, "opt", "again");
	if (!DynamicAccess.deleteField(strict, "opt") || strict.opt != null)
		return 5;

	// Scalar field with natural default allows deleteField (resets to 0).
	if (!DynamicAccess.deleteField(strict, "count") || strict.count != 0)
		return 6;

	// Unchecked (@:nullSafety(Off)) class preserves legacy Reflect semantics.
	var legacy = new LegacyHolder("legacy");
	DynamicAccess.setField(legacy, "label", null);
	if (legacy.label != null)
		return 7;
	DynamicAccess.setField(legacy, "label", "restored");
	if (!DynamicAccess.deleteField(legacy, "label") || legacy.label != null)
		return 8;

	return 0;
}
