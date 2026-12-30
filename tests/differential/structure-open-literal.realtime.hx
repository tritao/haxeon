// An object literal typed without an expected structure stays open while its unit is typed: it gains the optional fields of
// the structures it meets, in place, so every alias of it sees them (docs/design/STRUCTURE_VALUES.md, slice 5). Here through a
// local, an argument used twice, an array element (Parser.hx's `arguments.push({...})`), a nested literal, a nullable, a
// function type's result and argument, a generic class's and a map's type parameter.
import runtime.DynamicAccess;
import runtime.ValueText;

typedef Argument = {name:String, ?optional:Bool, ?defaultValue:String};
typedef Options = {verbose:Bool, ?level:Int, ?tag:String};

class Box<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;
}

class Main {
	static function describe(arguments:Array<Argument>):String
		return [
			for (argument in arguments)
				argument.name + (argument.optional == true ? "?" : "")
				+ (argument.defaultValue == null ? "" : "=" + argument.defaultValue)
		].join(",");

	static function configure(options:Options):String
		return ValueText.of(options.verbose) + ":" + ValueText.of(options.level) + ":" + ValueText.of(options.tag);

	static function sortedFields(value:Dynamic):String {
		var fields = DynamicAccess.fields(value);
		std.Comparison.sort(fields);
		return fields.join(",");
	}

	static function main():Void {
		var c = {name: "y"};
		var d:{name:String, ?optional:Bool} = c;
		println(d.name + " " + d.optional);
		d.optional = true;
		println(ValueText.of(c.optional) + " " + (c == d) + " " + sortedFields(c));

		var options = {verbose: true};
		println(configure(options));
		println(configure(options));
		options.level = 3;
		println(configure(options));

		var arguments = [];
		for (name in ["a", "b", "c"])
			arguments.push({name: name, optional: name != "a"});
		println(describe(arguments));
		arguments[2].defaultValue = "1";
		println(describe(arguments));

		var nested = {inner: {a: 1}};
		var wide:{inner:{a:Int, ?b:Int}} = nested;
		wide.inner.b = 2;
		println(nested.inner.a + " " + nested.inner.b);

		var maybe:Null<{name:String, ?w:Int}> = null;
		var q = {name: "q"};
		maybe = q;
		println(maybe.name + " " + maybe.w);

		var lit = {k: 1};
		var f = () -> lit;
		var g:() -> {k:Int, ?z:String} = f;
		println(g().k + " " + g().z);

		var arg = {k: 2};
		var h = function(v:{k:Int, ?t:Int}):Int return v.k + (v.t == null ? 0 : v.t);
		println(h(arg));
		arg.t = 5;
		println(h(arg));

		var boxed = {k: 3};
		var box = new Box(boxed);
		var wideBox:Box<{k:Int, ?s:String}> = box;
		boxed.s = "s";
		println(wideBox.value.k + " " + wideBox.value.s);

		var entry = {k: 4};
		var map = new Map<String, {k:Int, ?r:Int}>();
		map.set("e", entry);
		entry.r = 5;
		println(map.get("e").r);
	}
}
