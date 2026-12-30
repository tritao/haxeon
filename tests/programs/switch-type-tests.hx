// `case name is Type:` matches a value of the type and binds it as one; `case _ is Type:` only matches it. A guard reads the
// name too. A null is of no type, and goes on to the later cases.

import std.Exception;
import std.async.Future;

interface Named {
	function name():String;
}

class Base {
	public function new() {}
}

class Child extends Base {
	public final code:Int;

	public function new(code:Int) {
		super();
		this.code = code;
	}
}

class Tagged extends Base implements Named {
	public function new()
		super();

	public function name():String
		return "tagged";
}

class Box<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;
}

class Failure extends Exception {
	public final reason:String;

	public function new(reason:String) {
		super("failure");
		this.reason = reason;
	}
}

struct Point {
	public var x:Int;
}

enum Shape {
	Circle(radius:Int);
	Empty;
}

enum Slot {
	Full(value:Null<Any>);
	Free;
}

function describe(value:Null<Any>):String
	return switch value {
		case count is Int if (count > 100): "big" + (count + 1);
		case count is Int: "int" + (count + 1);
		case ratio is Float: "float" + (ratio + 0.25);
		case text is String: text.toUpperCase();
		case flag is Bool: flag ? "yes" : "no";
		case point is Point: "point" + point.x;
		case shape is Shape:
			switch shape {
				case Circle(radius): "circle" + radius;
				case Empty: "empty";
			}
		case named is Named: named.name();
		case child is Child if (child.code == 0): "zero";
		case box is Box: "box" + box.value;
		case _ is Base: "base";
		case null: "null";
		case _: "other";
	};

function statement(value:Null<Any>):Int {
	var total = 0;
	switch value {
		case child is Child if (child.code > 5):
			total += child.code;
		case _ is Child, _ is Tagged:
			return 1;
		case ratio is Float:
			total += Math.trunc(ratio * 2);
	}
	return total;
}

function message(error:Exception):String {
	return switch error {
		case failure is Failure: failure.reason;
		case other: other.message;
	};
}

function nested(slot:Slot):String
	return switch slot {
		case Full(count is Int) if (count > 5): "big";
		case Full(count is Int): "int" + count;
		case Full(_ is String): "text";
		case Full(_): "full";
		case Free: "free";
	};

function pair(left:Any, right:Any):String
	return switch [left, right] {
		case [count is Int, text is String]: text + (count + 1);
		case [_ is Int, _]: "int";
		case _: "none";
	};

var evaluated = 0;

function subject():Any {
	evaluated++;
	return "subject";
}

function captured():Int {
	var value:Null<Base> = new Child(3);
	final read = () -> switch value {
		case child is Child: child.code;
		case _: 0;
	};
	final first = read();
	value = null;
	return first * 10 + read();
}

async function later(value:Null<Any>):Future<Int> {
	final ready = await Future.resolved(1);
	switch value {
		case count is Int:
			final more = await Future.resolved(count);
			return count + more + ready;
		case text is String:
			return text.byteLength();
		case _:
			return (value as? Child)?.code ?? -1;
	}
}

function settled(future:Future<Int>):Int {
	var result = -100;
	future.onComplete(outcome -> switch outcome {
		case Success(value): result = value;
		case _:
	});
	return result;
}

function main():Int {
	final values:Array<Null<Any>> = [
		500, 1, 2.5, "a", true, new Point(3), Circle(4), Empty, new Tagged(), new Child(0), new Child(1),
		new Box<Int>(8), new Base(), null
	];
	final all = [for (value in values) describe(value)].join(",");
	if (all != "big501,int2,float2.75,A,yes,point3,circle4,empty,tagged,zero,base,box8,base,null")
		return 1;
	if (statement(new Child(7)) != 7 || statement(new Child(1)) != 1 || statement(new Tagged()) != 1)
		return 2;
	if (statement(3) != 6 || statement("x") != 0 || statement(null) != 0)
		return 3;
	if (message(new Failure("why")) != "why" || message(new Exception("plain")) != "plain")
		return 4;
	if (nested(Full(9)) != "big" || nested(Full(2)) != "int2" || nested(Full("s")) != "text"
		|| nested(Full(null)) != "full" || nested(Free) != "free")
		return 5;
	if (pair(1, "a") != "a2" || pair(1, 2) != "int" || pair("a", 1) != "none")
		return 6;
	final length = switch subject() {
		case _ is Int: 0;
		case text is String: text.byteLength();
		case _: -1;
	};
	if (length != 7 || evaluated != 1)
		return 7;
	if (captured() != 30)
		return 8;
	return settled(later(4)) == 9 && settled(later("abc")) == 3 && settled(later(new Child(5))) == 5
		&& settled(later(null)) == -1 ? 42 : 9;
}
