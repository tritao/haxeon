#if !wasm
import std.memory.Collector;
#end

/**
 * A generic struct keeps each argument it stores in place, unboxed, and a struct held in a struct crosses a call as its fields
 * (docs/design/STRUCTS.md): each case below makes, changes, passes and returns such values through functions that are not inlined,
 * and asks the collector for nothing. The numbers are past the small integers HashLink keeps boxes of, which would hide a box.
 * `DispatchDefaultArgumentsMain` counts the same cases (`Census`) on wasm32 and Wasm GC, where this program is run for its results.
 */
struct Box<T> {
	public var value:T;

	/** Returns from two places. */
	@:noGc public function or(other:Box<T>, first:Bool):Box<T> {
		if (first)
			return this;
		return other;
	}
}

struct Pair<A, B> {
	public var a:A;
	public var b:B;

	#if !wasm
	@:noInline #end @:noGc public function swapped():Pair<B, A>
		return Pair(b, a);

	#if !wasm
	@:noInline #end @:noGc public function setA(value:A):Void
		a = value;
}

struct Vec2 implements Equatable {
	public var x:Float;
	public var y:Float;

	#if !wasm
	@:noInline #end @:noGc public function dot(other:Vec2):Float
		return x * other.x + y * other.y;
}

struct Inner {
	public var count:Int;
	public var at:Vec2;

	#if !wasm
	@:noInline #end @:noGc public function weight(by:Float):Float
		return at.dot(at) * by + count;
}

struct Outer {
	public var inner:Inner;
	public var tag:Int64;

	#if !wasm
	@:noInline #end @:noGc public function weight():Float
		return inner.weight(2.0) + inner.at.x;

	/** Calls methods of its nested structs, and passes one of them on. */
	#if !wasm
	@:noInline #end @:noGc public function moved(by:Vec2):Outer
		return Outer(Inner(inner.count + 1, sum(inner.at, by)), tag);
}

/** A generic struct of a nested struct, and a nested struct of a generic one. */
struct Deep {
	public var pair:Pair<Outer, Int>;
	public var box:Box<Box<Vec2>>;
}

#if !wasm
@:noInline #end @:noGc function sum(a:Vec2, b:Vec2):Vec2
	return Vec2(a.x + b.x, a.y + b.y);

#if !wasm
@:noInline #end @:noGc function numbers(pair:Pair<Int, Float>, by:Int):Pair<Int, Float> {
	var next = pair;
	next.a += by;
	next.b *= 2.0;
	return next;
}

#if !wasm
@:noInline #end @:noGc function boxed(box:Box<Vec2>, by:Float):Box<Vec2> {
	var next = box;
	next.value.x += by;
	return next.or(box, by > 0.0);
}

#if !wasm
@:noInline #end @:noGc function wide(pair:Pair<Vec2, Int64>):Pair<Vec2, Int64> {
	var next = pair;
	next.a.y = next.a.x + 1.0;
	next.b += 5000000000;
	return next;
}

/** Generic itself: checked and specialized for each argument. */
#if !wasm
@:noInline #end @:noGc function pick<T>(first:Box<T>, second:Box<T>, which:Bool):Box<T>
	return which ? first : second;

#if !wasm
@:noInline #end @:noGc function outer(from:Int):Outer
	return Outer(Inner(from, Vec2(from, 1.0)), 7000000000);

/** Two levels, changed in a local copy. */
#if !wasm
@:noInline #end @:noGc function changed(value:Outer, by:Int):Outer {
	var next = value;
	next.inner.count += by;
	next.inner.at.y = 3.0;
	next.tag += 1;
	return next;
}

#if !wasm
@:noInline #end @:noGc function innerOf(value:Outer):Inner
	return value.inner;

#if !wasm
@:noInline #end @:noGc function deep(value:Outer, by:Int):Deep
	return Deep(Pair(value, by), Box(Box(value.inner.at)));

#if !wasm
@:noInline #end @:noGc function turned(value:Deep):Deep {
	var next = value;
	next.pair.a.inner.at.x += next.pair.b;
	next.box.value.value.y = value.box.value.value.x;
	return next;
}

#if !wasm
@:noInline #end @:noGc function maybe(from:Int):Null<Outer>
	return from % 2 == 0 ? null : outer(from);

#if !wasm
@:noInline #end @:noGc function heavier(value:Null<Outer>, least:Float):Null<Outer> {
	if (value == null)
		return null;
	var held:Outer = value;
	return held.weight() > least ? held.moved(Vec2(1.0, 1.0)) : null;
}

#if !wasm
@:noInline #end @:noGc function maybePair(value:Null<Pair<Int, Vec2>>, from:Int):Null<Pair<Int, Vec2>> {
	if (value != null)
		return from % 2 == 0 ? value : null;
	return Pair(from, Vec2(1.0, 2.0));
}

@:noGc function genericCase(from:Int):Bool {
	var pair = numbers(Pair(from, 0.5), 3), back = pair.swapped();
	back.setA(4.5);
	var box = boxed(Box(Vec2(from, 2.0)), 1.5), other = wide(Pair(Vec2(from, 0.0), 8000000000));
	return pair.a == from + 3 && pair.b == 1.0 && back.a == 4.5 && back.b == from + 3 && box.value.x == from + 1.5
		&& other.a.y == from + 1.0 && other.b == 13000000000 && pick(Box(from), Box(1), from % 2 == 0).value > 0
		&& pick(box, box, true).value.y == 2.0;
}

@:noGc function nestedCase(from:Int):Bool {
	var first = outer(from), next = changed(first, 2), moved = next.moved(Vec2(1.0, 1.0));
	return first.inner.count == from && first.inner.at.y == 1.0 && next.inner.count == from + 2
		&& next.inner.at.y == 3.0 && next.tag == 7000000001 && innerOf(next).at.x == from
		&& moved.weight() > next.weight();
}

@:noGc function deepCase(from:Int):Bool {
	var value = deep(outer(from), 5), next = turned(value);
	return value.pair.a.inner.at.x == from && next.pair.a.inner.at.x == from + 5 && next.box.value.value.y == from
		&& value.box.value.value.y == 1.0;
}

@:noGc function nullableCase(from:Int):Bool {
	var value = maybe(from), next = heavier(value, 10.0), pair = maybePair(null, from), again = maybePair(pair, from);
	if (from % 2 == 0)
		return value == null && next == null && again != null && again.a == from && again.b.y == 2.0;
	return next != null && next.inner.at.x == from + 1.0 && again == null && heavier(value, 1.0e300) == null;
}

class Census {
	static final FIRST = 1000000;

	public static function prepare():Void {}

	/** 4 for each of `rounds` rounds in which each case gave what it should. */
	public static function perform(rounds:Int):Int {
		var right = 0;
		for (from in FIRST...FIRST + rounds) {
			if (genericCase(from))
				right++;
			if (nestedCase(from))
				right++;
			if (deepCase(from))
				right++;
			if (nullableCase(from))
				right++;
		}
		return right;
	}
}

function objects():Int64
	return #if wasm 0 #else Collector.allocations() #end;

function allocated():Int64
	return #if wasm 0 #else Collector.allocatedBytes() #end;

function main():Int {
	// The first pass makes what the program makes once.
	Census.prepare();
	if (Census.perform(1000) != 4000)
		return 1;
	var before = objects(), beforeBytes = allocated(), right = Census.perform(1000);
	var madeBytes = allocated() - beforeBytes, made = objects() - before;
	println('$made objects, $madeBytes bytes');
	return right != 4000 ? 1 : made != 0 || madeBytes != 0 ? 2 : 42;
}

// `@:noInline` keeps the calls, to test their ABI. Wasm passes a struct in a box that only inlining removes, so not there.
