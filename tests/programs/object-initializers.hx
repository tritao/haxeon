// Object initializers (`new T { field = value }` and `new T(args) { field = value }`):
// classes, structs with setters, generics, subtype expectations, evaluation order, and switch disambiguation.

interface Named {
	function getName():String;
}

class Config {
	public var host:String = "";
	public var port:Int = 0;

	public function new() {}
}

class Button implements Named {
	public final label:String;
	public var disabled:Bool = false;
	public var tooltip:String = "";

	public function new(label:String) {
		this.label = label;
	}

	public function getName():String
		return label + ":" + tooltip;
}

class Box<T> {
	public var value:Null<T>;
	public var tag:String = "";

	public function new(?value:T) {
		this.value = value;
	}
}

struct Style {
	public var gap(default, set):Int = 0;
	public var padding(default, set):Int = 0;
	public var visible(default, set):Bool = true;
	public var assigned:Int = 0;

	public function new() {}

	function set_gap(v:Int):Int {
		assigned |= 1;
		return gap = v;
	}

	function set_padding(v:Int):Int {
		assigned |= 2;
		return padding = v;
	}

	function set_visible(v:Bool):Bool {
		assigned |= 4;
		return visible = v;
	}
}

class Counter {
	public static var log = "";
	public var a:Int = 0;
	public var b:Int = 0;

	public function new() {
		log += "C";
	}
}

function record(tag:String, v:Int):Int {
	Counter.log += tag;
	return v;
}

function main():Int {
	// 1. Class without parens + trailing comma + type inference.
	var cfg = new Config {
		host = "localhost",
			port = 8080,
	};
	if (cfg.host != "localhost" || cfg.port != 8080)
		return 1;

	// 2. Constructor arguments + optional properties.
	var btn = new Button("Save") {
		disabled = true,
			tooltip = "Save file"
	};
	if (btn.label != "Save" || !btn.disabled || btn.tooltip != "Save file")
		return 2;

	// 3. Struct with property setters (assigned bitmask) in any field order.
	var style = new Style {
		visible = false,
			gap = 12,
	};
	if (style.gap != 12 || style.padding != 0 || style.visible != false || style.assigned != 5)
		return 3;

	// 4. Generic class with explicit and inferred type arguments.
	var box1 = new Box<Int>(7) {
		tag = "seven"
	};
	var box2:Box<String> = new Box {
		value = "hi",
			tag = "greeting"
	};
	if (box1.value != 7 || box1.tag != "seven" || box2.value != "hi" || box2.tag != "greeting")
		return 4;

	// 5. Subtype expectation keeps concrete subclass type for field assignments.
	var named:Named = new Button("Go") {
		tooltip = "now"
	};
	if (named.getName() != "Go:now")
		return 5;

	// 6. Empty initializers.
	var empty1 = new Config {};
	var empty2 = new Config() {};
	if (empty1.port != 0 || empty2.port != 0)
		return 6;

	// 7. Evaluation order: constructor once, then fields left-to-right.
	var ordered = new Counter {
		b = record("B", 2),
			a = record("A", 1)
	};
	if (ordered.a != 1 || ordered.b != 2 || Counter.log != "CBA")
		return 7;

	// 8. Postfix access after initializer.
	if (new Config {
		port = 9000
	}.port != 9000)
		return 8;

	// 9. Unparenthesized switch on `new T()` is not misparsed as an object initializer.
	var matched = switch new Config() {
		case c if (c.port == 0): 1;
		default: 0;
	};
	if (matched != 1)
		return 9;

	return 42;
}
