// Reflect.deleteField on a fixed-layout object (a typed record or a class instance) resets the field to what a
// deleted field reads as on HashLink (null, or zero for plain numbers) and reports success; hasField keeps the slot.
import runtime.DynamicAccess;

typedef Record = {
	var count:Int;
	var label:String;
	@:optional var weight:Null<Float>;
}

@:nullSafety(Off)
class Holder {
	public var name:String = "holder";
	public var size:Float = 2.5;

	public function new() {}

	public function describe():String
		return name;
}

@:nullSafety(Off)
function main():Int {
	var record:Record = {count: 3, label: "three", weight: 1.5};
	if (!DynamicAccess.deleteField(record, "weight") || record.weight != null)
		return 1;
	if (!DynamicAccess.deleteField(record, "label") || record.label != null)
		return 2;
	if (!DynamicAccess.deleteField(record, "count") || record.count != 0)
		return 3;
	if (!DynamicAccess.hasField(record, "label"))
		return 4;
	if (DynamicAccess.deleteField(record, "missing"))
		return 5;
	var holder = new Holder();
	if (!DynamicAccess.deleteField(holder, "name") || holder.name != null)
		return 6;
	if (!DynamicAccess.deleteField(holder, "size") || holder.size != 0)
		return 7;
	// Methods are not data fields.
	if (DynamicAccess.deleteField(holder, "describe"))
		return 8;
	return 42;
}
