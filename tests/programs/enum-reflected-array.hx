import runtime.DynamicAccess;

enum Value<T:Equatable> implements Equatable {
	Item(value:T);
}
class Holder {
	public var items:Array<Value<Int>>;
	public function new() items = [Value.Item(7), Value.Item(7)];
}
function main():Int {
	var raw:Dynamic = DynamicAccess.field(new Holder(), "items"), view:Array<Dynamic>= cast raw;
	return view[0] == view[1] ? 42 : 1;
}
