/**
 * An optional field of a structure that holds null is absent, as an optional field a literal never wrote is in Haxe
 * (docs/design/STRUCTURE_VALUES.md, decision 4): `Reflect.fields` leaves it out, `Reflect.hasField` is false, and `Std.string`,
 * string interpolation and `trace` skip it. A written value, zero and false included, is listed and printed. A required field
 * that holds null, and a class's variable seen through an optional field, are always there.
 */
import runtime.DynamicAccess;
import runtime.ValueText;

enum Shade {
	Light;
	Dark;
}

class Item {
	public var a:Int;
	public var b:Null<Int>;

	public function new(a:Int) {
		this.a = a;
	}
}

typedef Sparse = {
	a:Int,
	?count:Int,
	?ratio:Float,
	?flag:Bool,
	?text:String,
	?item:Item,
	?inner:{x:Int},
	?list:Array<Int>,
	?shade:Shade,
	?callback:() -> Int
};

typedef Leading = {?alpha:Int, ?beta:String, omega:Int};

function sorted(value:Dynamic):String {
	var fields = DynamicAccess.fields(value);
	std.Comparison.sort(fields);
	return fields.join(",");
}

function main():Int {
	var sparse:Sparse = {a: 1};
	if (sorted(sparse) != "a")
		return 1;
	for (name in ["count", "ratio", "flag", "text", "item", "inner", "list", "shade", "callback"])
		if (DynamicAccess.hasField(sparse, name) || DynamicAccess.field(sparse, name) != null)
			return 2;
	if (!DynamicAccess.hasField(sparse, "a") || ValueText.of(sparse) != "{a : 1}" || '$sparse' != "{a : 1}")
		return 3;
	trace(sparse);

	// Written values are fields, zero and false among them.
	sparse.count = 0;
	sparse.flag = false;
	if (sorted(sparse) != "a,count,flag" || !DynamicAccess.hasField(sparse, "count")
		|| !DynamicAccess.hasField(sparse, "flag"))
		return 4;
	if (ValueText.of(sparse) != "{a : 1, count : 0, flag : false}")
		return 5;
	sparse.ratio = 0.5;
	sparse.text = "t";
	sparse.item = new Item(2);
	sparse.inner = {x: 3};
	sparse.list = [4];
	sparse.shade = Dark;
	sparse.callback = () -> 5;
	if (sorted(sparse) != "a,callback,count,flag,inner,item,list,ratio,shade,text")
		return 6;
	for (name in ["ratio", "text", "item", "inner", "list", "shade", "callback"])
		if (!DynamicAccess.hasField(sparse, name))
			return 7;

	// Null again is absent again (Haxe would list a field set to null; decision 4 accepts the difference).
	sparse.count = null;
	sparse.text = null;
	sparse.item = null;
	if (sorted(sparse) != "a,callback,flag,inner,list,ratio,shade" || DynamicAccess.hasField(sparse, "count"))
		return 8;

	// Separators when the fields before one are optional and absent (a structure's fields are in name order).
	var leading:Leading = {omega: 1};
	if (ValueText.of(leading) != "{omega : 1}" || sorted(leading) != "omega")
		return 9;
	leading.beta = "s";
	if (ValueText.of(leading) != "{beta : s, omega : 1}")
		return 10;
	leading.alpha = 0;
	if (ValueText.of(leading) != "{alpha : 0, beta : s, omega : 1}" || sorted(leading) != "alpha,beta,omega")
		return 11;
	var onlyOptional:{?x:Int, ?y:Int} = {};
	if (ValueText.of(onlyOptional) != "{}" || DynamicAccess.fields(onlyOptional).length != 0)
		return 12;
	onlyOptional.y = 2;
	if (ValueText.of(onlyOptional) != "{y : 2}" || sorted(onlyOptional) != "y")
		return 13;

	// A required field that holds null is there.
	var required:{name:Null<String>, ?note:String} = {name: null};
	if (sorted(required) != "name" || !DynamicAccess.hasField(required, "name")
		|| ValueText.of(required) != "{name : null}")
		return 14;

	// An open literal that gained an optional field, inside an array, and copied.
	var open = {a: 6};
	var gained:Sparse = open;
	var all:Array<Sparse> = [open, {a: 7, flag: true}];
	if (sorted(gained) != "a" || ValueText.of(all) != "[{a : 6},{a : 7, flag : true}]")
		return 15;
	gained.count = 8;
	if (sorted(open) != "a,count")
		return 16;
	var copy = DynamicAccess.copy(all[1]);
	if (copy == null || sorted(copy) != "a,flag" || ValueText.of(copy) != "{a : 7, flag : true}")
		return 17;

	// A class's variable is always a field, also through a structure that makes it optional.
	var view:{a:Int, ?b:Int} = new Item(9);
	if (sorted(view) != "a,b" || !DynamicAccess.hasField(view, "b"))
		return 18;
	return 42;
}
