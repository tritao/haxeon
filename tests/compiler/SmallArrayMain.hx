import compiler.Compiler;
import compiler.ir.model.Ir;
import compiler.ir.model.IrOpcode;

/** Verifies `std.collections.SmallArray` semantics, inline storage, spilling, value/ref types, and SRoA elimination. */
class SmallArrayMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function runProgram(source:String, expectedExit:Int, label:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main");
		var code = GeneratedProgramRunner.exitCode(result);
		if (code != expectedExit)
			throw '$label failed with exit code $code (expected $expectedExit)';
	}

	static function testIntLifecycle():Void {
		var source =
			'
import std.collections.SmallArray;

function main():Int {
	var a = new SmallArray<Int>();
	if (a.length != 0 || !a.isEmpty() || a.isSpilled()) return 1;
	if (a.pop() != null || a.first() != null || a.last() != null) return 2;
	if (a.toArray().length != 0) return 3;
	var iterCount = 0;
	for (v in a) iterCount++;
	if (iterCount != 0) return 4;

	// Out-of-bounds checks on empty
	var oobGet = false;
	try { a.get(0); } catch (_:Exception) { oobGet = true; }
	var oobNeg = false;
	try { a.get(-1); } catch (_:Exception) { oobNeg = true; }
	var oobSet = false;
	try { a.set(0, 99); } catch (_:Exception) { oobSet = true; }
	if (!oobGet || !oobNeg || !oobSet) return 5;

	// 1..4 inline elements: zero spill
	if (a.push(10) != 1 || a.length != 1 || a.isEmpty() || a.isSpilled()) return 6;
	if (a.first() != 10 || a.last() != 10 || a.get(0) != 10) return 7;
	if (a.push(20) != 2 || a.isSpilled()) return 8;
	if (a.push(30) != 3 || a.isSpilled()) return 9;
	if (a.push(40) != 4 || a.length != 4 || a.isSpilled()) return 10;
	if (a.first() != 10 || a.last() != 40) return 11;
	if (a.get(0) != 10 || a.get(1) != 20 || a.get(2) != 30 || a.get(3) != 40) return 12;

	// set inline
	if (a.set(2, 35) != 35 || a.get(2) != 35) return 13;
	var oobInline = false;
	try { a.get(4); } catch (_:Exception) { oobInline = true; }
	if (!oobInline) return 14;

	// toArray inline (must be independent)
	var arr = a.toArray();
	if (arr.join(",") != "10,20,35,40") return 15;
	arr[0] = 999;
	if (a.get(0) != 10) return 16;

	// iteration inline
	var sum = 0;
	for (v in a) sum += v;
	if (sum != 105) return 17;

	// copy inline (must stay inline and independent)
	var c = a.copy();
	if (c.isSpilled() || c.length != 4 || c.toArray().join(",") != "10,20,35,40") return 18;
	c.set(1, 25);
	if (a.get(1) != 20 || c.get(1) != 25) return 19;

	// pop inline back down and re-push
	if (c.pop() != 40 || c.pop() != 35 || c.length != 2 || c.isSpilled()) return 20;
	if (c.pop() != 25 || c.pop() != 10 || !c.isEmpty() || c.pop() != null) return 21;
	c.push(7);
	c.push(8);
	if (c.length != 2 || c.isSpilled() || c.toArray().join(",") != "7,8") return 22;

	// Spill past 4
	if (a.push(50) != 5 || a.length != 5 || !a.isSpilled()) return 23;
	if (a.push(60) != 6 || a.length != 6 || !a.isSpilled()) return 24;
	if (a.first() != 10 || a.last() != 60) return 25;
	if (a.toArray().join(",") != "10,20,35,40,50,60") return 26;
	if (a.set(4, 55) != 55 || a.get(4) != 55) return 27;

	var spilledSum = 0;
	for (v in a) spilledSum += v;
	if (spilledSum != 220) return 28;

	// copy spilled (> 4)
	var c2 = a.copy();
	if (!c2.isSpilled() || c2.length != 6 || c2.toArray().join(",") != "10,20,35,40,55,60") return 29;
	c2.set(0, 1);
	if (a.get(0) != 10 || c2.get(0) != 1) return 30;

	// pop spilled back down below 4 and copy (copy should compact back to inline!)
	if (c2.pop() != 60 || c2.pop() != 55 || c2.pop() != 40 || c2.length != 3) return 31;
	var c3 = c2.copy();
	if (c3.isSpilled() || c3.length != 3 || c3.toArray().join(",") != "1,20,35") return 32;
	if (c2.pop() != 35 || c2.pop() != 20 || c2.pop() != 1 || !c2.isEmpty() || c2.pop() != null) return 33;

	// clear() releases overflow and returns to inline mode
	a.clear();
	if (a.length != 0 || !a.isEmpty() || a.isSpilled() || a.pop() != null) return 34;
	a.push(100);
	a.push(200);
	if (a.length != 2 || a.isSpilled() || a.toArray().join(",") != "100,200") return 35;

	// SmallArray.of
	var small = SmallArray.of([1, 2, 3, 4]);
	var big = SmallArray.of([1, 2, 3, 4, 5]);
	if (small.isSpilled() || small.length != 4 || !big.isSpilled() || big.length != 5) return 36;
	if (small.toArray().join(",") != "1,2,3,4" || big.toArray().join(",") != "1,2,3,4,5") return 37;

	return 42;
}
';
		runProgram(source, 42, "SmallArray<Int> lifecycle");
	}

	static function testTypesAndAliasing():Void {
		var source =
			'
import std.collections.SmallArray;

class Item {
	public var name:String;
	public function new(name:String) this.name = name;
}

struct Vec2 {
	public var x:Int;
	public var y:Int;
	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

function appendTwo(target:SmallArray<String>, a:String, b:String):Void {
	target.push(a);
	target.push(b);
}

function main():Int {
	// Float
	var floats = new SmallArray<Float>();
	floats.push(1.5);
	floats.push(2.25);
	floats.push(3.5);
	floats.push(4.75);
	if (floats.isSpilled() || floats.get(0) != 1.5 || floats.get(3) != 4.75) return 1;
	floats.push(5.0);
	if (!floats.isSpilled() || floats.length != 5 || floats.get(4) != 5.0) return 2;
	var fsum = 0.0;
	for (f in floats) fsum += f;
	if (fsum != 17.0) return 3;

	// Reference type (String) + reference semantics across spill
	var words = new SmallArray<String>();
	var alias = words;
	appendTwo(words, "a", "b");
	if (alias.length != 2 || alias.isSpilled() || alias.get(1) != "b") return 4;
	appendTwo(alias, "c", "d");
	if (words.length != 4 || words.isSpilled()) return 5;
	appendTwo(words, "e", "f");
	if (alias.length != 6 || !alias.isSpilled() || alias.toArray().join("") != "abcdef") return 6;
	if (words.pop() != "f" || alias.length != 5) return 7;

	// Class objects
	var items = new SmallArray<Item>();
	items.push(new Item("one"));
	items.push(new Item("two"));
	if (items.isSpilled() || items.get(0).name != "one" || items.get(1).name != "two") return 8;
	items.push(new Item("three"));
	items.push(new Item("four"));
	items.push(new Item("five"));
	if (!items.isSpilled() || items.length != 5 || items.get(4).name != "five") return 9;
	items.clear();
	if (!items.isEmpty() || items.isSpilled()) return 10;

	// Value struct
	var vecs = new SmallArray<Vec2>();
	vecs.push(new Vec2(1, 2));
	vecs.push(new Vec2(3, 4));
	vecs.push(new Vec2(5, 6));
	vecs.push(new Vec2(7, 8));
	if (vecs.isSpilled() || vecs.get(2).x != 5 || vecs.get(2).y != 6) return 11;
	vecs.push(new Vec2(9, 10));
	if (!vecs.isSpilled() || vecs.length != 5 || vecs.get(4).x != 9 || vecs.get(4).y != 10) return 12;
	var vx = 0;
	var vy = 0;
	for (v in vecs) {
		vx += v.x;
		vy += v.y;
	}
	if (vx != 25 || vy != 30) return 13;

	return 42;
}
';
		runProgram(source, 42, "SmallArray types and aliasing");
	}

	static function testNullableElements():Void {
		var source =
			'
import std.collections.SmallArray;

function main():Int {
	var items = new SmallArray<Null<String>>();
	items.push("first");
	items.push(null);
	items.push("third");
	if (items.isSpilled() || items.length != 3) return 1;
	if (items.get(0) != "first" || items.get(1) != null || items.get(2) != "third") return 2;
	items.push(null);
	items.push("fifth");
	if (!items.isSpilled() || items.length != 5) return 3;
	if (items.get(1) != null || items.get(3) != null || items.get(4) != "fifth") return 4;
	if (items.pop() != "fifth" || items.pop() != null || items.length != 3) return 5;
	return 42;
}
';
		runProgram(source, 42, "SmallArray<Null<String>>");
	}

	static function testEscapeSroaReadiness():Void {
		var source =
			'
import std.collections.SmallArray;

function sumIter(buf:SmallArray<Int>):Int {
	var total = 0;
	for (v in buf)
		total += v;
	return total;
}

function sumThree(a:Int, b:Int, c:Int):Int {
	var buf = new SmallArray<Int>();
	buf.push(a);
	buf.push(b);
	buf.push(c);
	return buf.get(0) + buf.get(1) + buf.get(2);
}

function main():Int {
	var buf = SmallArray.of([10, 15, 17]);
	return sumThree(10, 15, 17) == 42 && sumIter(buf) == 42 ? 42 : 1;
}
';
		var compiler = new Compiler("stdlib");
		compiler.developmentMetadata = false;
		compiler.livePatching = false;
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main");
		expect(GeneratedProgramRunner.exitCode(result) == 42, "sumThree/sumIter must return 42");
		// Verify `new`, `push`, and `get` inline cleanly with zero escaping non-field uses of `SmallArray`.
		for (fn in result.ir.functions) {
			if (fn.name == "Main.sumThree") {
				var body = fn.encodedBody();
				var smallObj = -1;
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.NewObject) {
							var out = body.output(row);
							if (Std.string(body.valueType(out)).indexOf("SmallArray") >= 0)
								smallObj = out;
						}
						row = body.nextRow(row);
					}
				}
				if (smallObj >= 0) {
					var escapingUses = 0;
					for (block in 0...body.blockCount()) {
						var row = body.firstRow(block);
						while (row >= 0) {
							var op = body.opcode(row);
							if (op != IrOpcode.FieldGet && op != IrOpcode.FieldSet) {
								var n = body.operandCount(row);
								for (i in 0...n) {
									if (body.resolve(body.operand(row, i)) == smallObj) {
										escapingUses++;
										break;
									}
								}
							}
							row = body.nextRow(row);
						}
					}
					expect(escapingUses == 0,
						'expected zero non-field uses of non-escaping SmallArray in sumThree, found $escapingUses');
				}
			}
		}
	}

	static function main():Void {
		testIntLifecycle();
		testTypesAndAliasing();
		testNullableElements();
		testEscapeSroaReadiness();
		Sys.println("PASS: std.collections.SmallArray passes lifecycle, type, aliasing, nullable, and SRoA-readiness tests");
	}
}
