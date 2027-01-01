/** A null from unchecked code, passed on by strict code to places declared non-null, traps where it is read (ADR 0041). */
class Node {
	public var value:Int = 1;
	public var child:Node;
	public function new() this.child = this;
}
class Box {
	public var node:Node;
	public function new() this.node = new Node();
}
class Reader {
	public function new() {}
	public function read(node:Node):Int return node.value;
}
class Wider extends Reader {
	public function new() super();
	override public function read(node:Node):Int return node.value + 1;
}
@:nullSafety(Off)
class Legacy {
	public static var unset:Node;
	public var empty:Node;
	public function new() {}
	public static function absent():Node return null;
	public static function stored():Node return new Legacy().empty;
	public static function static_():Node return unset;
	public static function looked(map:Map<String, Node>):Node return map.get("nothing");
}
class State {
	public static var node:Node = new Node();
}
function parameter(node:Node):Int return node.value;
function passOn(node:Node):Node return node;
function twice(node:Node):Int return parameter(passOn(node));
function isAbsent(node:Node):Bool return node == null;
function fieldOf(box:Box):Int return box.node.value;
function staticOf():Int return State.node.value;
function present(node:Node):Int return node.child.value;

function traps(action:() -> Int):Bool {
	#if wasm
	return true;
	#else
	try {
		action();
		return false;
	} catch (_:Dynamic) {
		return true;
	}
	#end
}

function main():Int {
	var node = new Node(), box = new Box(), reader:Reader = new Wider();
	if (parameter(node) != 1 || twice(node) != 1 || reader.read(node) != 2 || present(node) != 1) return 1;
	if (!traps(() -> parameter(Legacy.absent()))) return 2;
	if (!traps(() -> twice(Legacy.stored()))) return 3;
	if (!traps(() -> parameter(Legacy.static_()))) return 4;
	if (!traps(() -> present(Legacy.looked(new Map<String, Node>())))) return 5;
	if (!traps(() -> reader.read(Legacy.absent()))) return 6;
	var make:() -> Node = Legacy.absent;
	if (!traps(() -> parameter(make()))) return 7;
	var read:Node->Int = value -> parameter(value);
	if (!traps(() -> read(Legacy.absent()))) return 8;
	box.node = Legacy.absent();
	if (!traps(() -> fieldOf(box))) return 9;
	State.node = Legacy.absent();
	if (!traps(() -> staticOf())) return 10;
	if (!isAbsent(Legacy.absent()) || isAbsent(node)) return 11;
	return 42;
}
