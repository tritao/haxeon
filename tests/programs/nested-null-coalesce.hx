import std.Exception;
// A `??` or an inclusive range whose operand starts with a declaration of its own: another `??`, or a lambda's parameter.
class Node {
	final text:Null<String>;
	final next:Null<Node>;

	public function new(text:Null<String>, ?next:Node) {
		this.text = text;
		this.next = next;
	}

	public function label():Null<String>
		return text;

	public function child():Null<Node>
		return next;
}

var evaluated = 0;

function counted(node:Null<Node>):Null<Node> {
	evaluated++;
	return node;
}

function labelOf(a:Null<Node>, b:Node):String
	return (a ?? b).label() ?? throw new Exception("no label");

function statement(a:Null<Node>, b:Node):String {
	final label = (counted(a) ?? b).label() ?? throw new Exception("no label");
	return label;
}

@:noReturn
function fail(message:String):Void
	throw new Exception(message);

function helper(a:Null<Node>, b:Node):String
	return (a ?? b).label() ?? fail("no helper label");

function chained(a:Null<Node>, b:Node, c:Node):String
	return (((a ?? b).child() ?? c).label() ?? (b ?? c).label()) ?? throw new Exception("no chain");

function grouped(a:Null<String>, b:Null<String>):String
	return (a ?? b) ?? "neither";

function rightmost(a:Null<String>, b:Null<String>):String
	return a ?? b ?? "neither";

function safe(a:Null<Node>, b:Node):String
	return (a ?? b).child()?.label() ?? "childless";

function thrown(run:() -> String):String
	return try run() catch (e:Exception) e.message;

function some(value:Null<Int>):Null<Int>
	return value;

function main():Int {
	final a = new Node("a"), b = new Node("b"), blank = new Node(null);
	if (labelOf(a, b) != "a" || statement(a, b) != "a" || helper(a, b) != "a")
		return 1;
	if (labelOf(null, b) != "b" || statement(null, b) != "b" || helper(null, b) != "b")
		return 2;
	if (thrown(() -> labelOf(null, blank)) != "no label" || thrown(() -> statement(null, blank)) != "no label")
		return 3;
	// A present `a` is chosen for itself: its missing label does not fall back to `b`.
	if (thrown(() -> labelOf(blank, b)) != "no label" || thrown(() -> helper(blank, b)) != "no helper label")
		return 4;
	// Each of the three calls of `statement` evaluated its operand once.
	if (evaluated != 3)
		return 5;
	if (chained(new Node(null, a), b, blank) != "a" || chained(null, b, a) != "a" || chained(a, b, blank) != "b")
		return 6;
	if (thrown(() -> chained(null, blank, blank)) != "no chain")
		return 7;
	if (grouped("a", "b") != "a" || grouped(null, "b") != "b" || grouped(null, null) != "neither")
		return 8;
	if (rightmost("a", null) != "a" || rightmost(null, "b") != "b" || rightmost(null, null) != "neither")
		return 9;
	if (safe(null, new Node(null, a)) != "a" || safe(null, b) != "childless")
		return 10;
	final applied:Null<Int> = ((x:Int) -> some(x + 1))(1) ?? 9;
	if (applied != 2)
		return 11;
	var sum = 0;
	for (i in (some(null) ?? 1)..=(some(null) ?? 3))
		sum += i;
	for (i in ((x:Int) -> x)(4)..=((x:Int) -> x)(5))
		sum += i;
	if (sum != 15)
		return 12;
	return 42;
}
