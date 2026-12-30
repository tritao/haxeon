import runtime.ValueText;
import std.Hashing;

enum AuditKey implements Hashable {

	Empty;
	Item(value:Int);
}
enum AuditTag {
	Ready;
	Waiting;
}

enum OtherAuditTag {
	Started;
	Stopped;
}

class AuditObject {
	public function new() {}

	public function toString():String
		return "custom";
}

enum AuditPayload {
	Count(value:Int);
	Pair(first:Int, second:String);
	Nested(value:AuditKey);
	Mixed(flag:Bool, value:Null<String>);
	Tagged(value:AuditTag);
	OtherTagged(value:OtherAuditTag);
	Number(value:Float);
	Large(value:std.Int64);
	Optional(value:Null<Int>);
	Object(value:AuditObject);
	Items(values:Array<Int>);
	Erased(value:Dynamic);
}

function main():Int {
	var first:AuditKey = Item(7),
		same:AuditKey = Item(7),
		other:AuditKey = Item(8);
	var erased:Dynamic = first,
		erasedSame:Dynamic = same,
		erasedOther:Dynamic = other;
	if (!(erased == erasedSame) || erased == erasedOther || !runtime.EnumOf.enumEq(erased, erasedSame))
		return 2;
	if (ValueText.of(erased) != ValueText.of(first))
		return 3;
	if (ValueText.of(erased) != "Item(7)")
		return 6;
	var count:Dynamic = AuditPayload.Count(9);
	if (ValueText.of(count) != "Count(9)")
		return 15;
	var negative:Dynamic = AuditPayload.Count(-2147483648);
	if (ValueText.of(negative) != "Count(-2147483648)")
		return 18;
	var pair:Dynamic = AuditPayload.Pair(3, "abc");
	var nested:Dynamic = AuditPayload.Nested(Item(7));
	var mixed:Dynamic = AuditPayload.Mixed(true, null);
	if (ValueText.of(pair) != "Pair(3,abc)")
		return 7;
	if (ValueText.of(nested) != "Nested(Item(7))")
		return 8;
	if (ValueText.of(mixed) != "Mixed(true,null)")
		return 9;
	var tagged:Dynamic = AuditPayload.Tagged(Ready);
	if (ValueText.of(tagged) != "Tagged(Ready)")
		return 10;
	var otherTagged:Dynamic = AuditPayload.OtherTagged(Started);
	if (ValueText.of(otherTagged) != "OtherTagged(Started)")
		return 16;
	var number:Dynamic = AuditPayload.Number(2.5),
		present:Dynamic = AuditPayload.Optional(7),
		absent:Dynamic = AuditPayload.Optional(null);
	if (ValueText.of(number) != "Number(2.5)")
		return 11;
	var large:Dynamic = AuditPayload.Large(std.Int64.make(1, 1));
	if (ValueText.of(large) != "Large(4294967297)")
		return 17;
	var negativeLarge:Dynamic = AuditPayload.Large(std.Int64.make(-1, -1));
	if (ValueText.of(negativeLarge) != "Large(-1)")
		return 19;
	if (ValueText.of(present) != "Optional(7)" || ValueText.of(absent) != "Optional(null)")
		return 12;
	var object:Dynamic = AuditPayload.Object(new AuditObject());
	if (ValueText.of(object) != "Object(custom)")
		return 13;
	var items:Dynamic = AuditPayload.Items([1, 2]),
		erasedItems:Dynamic = AuditPayload.Erased([3, 4]);
	if (ValueText.of(items) != "Items([1,2])" || ValueText.of(erasedItems) != "Erased([3,4])")
		return 14;
	var restored:AuditKey = cast erased;
	if (Hashing.hash(restored) != Hashing.hash(same))
		return 4;
	var keys:Map<AuditKey, Int> = [];
	keys.set(first, 42);
	if (keys.get(same) != 42 || keys.exists(other))
		return 5;
	return 42;
}
