import compiler.CompileOptions;
import compiler.Compiler;

/**
 * Which structure shapes a program opens (ADR 0040): a generic type parameter opens the shapes it is instantiated with only when
 * the program converts a value that may be foreign into it. A `cast null` into a type parameter, a generic that only moves its
 * values, and a native that takes and returns its type parameter open nothing; `Dynamic` converted or cast into the parameter
 * opens the instantiated shape.
 */
class StructureOpeningsMain {
	static final pair = "typedef Pair = {x:Int, y:Int};\n";

	static function main():Void {
		closed("a cast of null into a generic class's parameter", [
			"class Holder<T> {",
			"	public var value:T;",
			"	public function new() value = cast null;",
			"}",
			"function main():Int {",
			"	var holder = new Holder<Pair>();",
			"	holder.value = {x: 20, y: 22};",
			"	return holder.value.x + holder.value.y;",
			"}"
		]);
		closed("a cast of null passed from a generic body to a generic function", [
			"function remember<T>(values:Array<T>, value:T):Int {",
			"	values.push(value);",
			"	return values.length - 1;",
			"}",
			"function reserve<T>(values:Array<T>):Int return remember(values, cast null);",
			"function main():Int {",
			"	var values:Array<Pair> = [];",
			"	var at = reserve(values);",
			"	values[at] = {x: 20, y: 22};",
			"	return values[at].x + values[at].y;",
			"}"
		]);
		closed("a thread-local structure", [
			"function main():Int {",
			"	var local = new std.thread.ThreadLocal<Pair>();",
			"	local.value = {x: 20, y: 22};",
			"	var held = local.value ?? {x: 0, y: 0};",
			"	return held.x + held.y;",
			"}"
		]);
		closed("generics that only move their values", [
			"function identity<T>(value:T):T return value;",
			"function outer<T>(value:T):T return identity(value);",
			"function apply<T, R>(value:T, f:T->R):R return f(value);",
			"class Store<T> {",
			"	final items:Map<String, T> = [];",
			"	final list:Array<T> = [];",
			"	public function new() {}",
			"	public function put(key:String, value:T):Void {",
			"		items.set(key, value);",
			"		list.push(outer(value));",
			"	}",
			"	public function get(key:String):Null<T> return items.get(key);",
			"	public function first():T return cast list[0];",
			"}",
			"function main():Int {",
			"	var store = new Store<Pair>();",
			"	store.put(\"a\", {x: 20, y: 22});",
			"	var p = apply(store.first(), (v:Pair) -> v);",
			"	var q = store.get(\"a\") ?? p;",
			"	return p.x + q.y;",
			"}"
		]);
		opens("Dynamic converted into a generic function's parameter", [
			"@:nullSafety(Off) function fromDynamic<T>(d:Dynamic):T return d;",
			"function main():Int {",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	var p:Pair = fromDynamic(d);",
			"	return p.x + p.y;",
			"}"
		]);
		opens("Dynamic cast into a generic class's parameter beside a cast of null", [
			"class Holder<T> {",
			"	public var value:T;",
			"	public function new() value = cast null;",
			"	public function take(d:Dynamic):Void value = cast d;",
			"}",
			"function main():Int {",
			"	var holder = new Holder<Pair>();",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	holder.take(d);",
			"	return holder.value.x + holder.value.y;",
			"}"
		]);
		closed("a generic class converted to its own instantiation", [
			"class Holder<T> {",
			"	public var value:T;",
			"	public function new(value:T) this.value = value;",
			"}",
			"function main():Int {",
			"	var holder:Holder<Pair> = new Holder<Pair>({x: 20, y: 22});",
			"	return holder.value.x + holder.value.y;",
			"}"
		]);
		opens("Dynamic written through a Dynamic view of a generic class", [
			"class Holder<T> {",
			"	public var value:T;",
			"	public function new(value:T) this.value = value;",
			"}",
			"function main():Int {",
			"	var holder = new Holder<Pair>({x: 20, y: 22});",
			"	var view:Holder<Dynamic> = holder;",
			"	view.value = {x: 1, y: 2};",
			"	return holder.value.x + holder.value.y;",
			"}"
		]);
		opens("a write through a nested generic view opens the original element", [
			"class Holder<T> { public var value:T; public function new(v:T) value = v; }",
			"function main():Int {",
			"	var holder = new Holder<Holder<Pair>>(new Holder<Pair>({x: 20, y: 22}));",
			"	var view:Holder<Holder<Dynamic>> = cast holder;",
			"	view.value.value = {x: 1, y: 2};",
			"	return holder.value.value.x;",
			"}"
		]);
		opens("Dynamic written through a Dynamic view of a generic subclass", [
			"class Holder<T> {",
			"	public var value:T;",
			"	public function new(value:T) this.value = value;",
			"}",
			"class Derived<T> extends Holder<T> {",
			"	public function new(value:T) super(value);",
			"}",
			"function main():Int {",
			"	var derived = new Derived<Pair>({x: 20, y: 22});",
			"	var view:Holder<Dynamic> = derived;",
			"	view.value = {x: 1, y: 2};",
			"	return derived.value.x + derived.value.y;",
			"}"
		]);
		closed("an empty array whose elements a later use fixes, passed to an optional argument or a nullable branch", [
			"function count(?into:Array<Pair>):Int return into == null ? 0 : into.length;",
			"function main():Int {",
			"	var pairs = [], more = [];",
			"	var counted = count(pairs) + count(counted() ? more : null);",
			"	pairs.push({x: 20, y: 22});",
			"	more.push({x: 1, y: 2});",
			"	return counted + pairs[0].x + more[0].y;",
			"}",
			"function counted():Bool return true;"
		]);
		opens("Dynamic converted into a parameter another generic forwards its own to", [
			"@:nullSafety(Off) function inner<U>(d:Dynamic):U return d;",
			"@:nullSafety(Off) function outer<T>(d:Dynamic):T return inner(d);",
			"function main():Int {",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	var p:Pair = outer(d);",
			"	return p.x + p.y;",
			"}"
		]);
		opens("Dynamic converted by a generic class a generic function builds", [
			"class Holder<T> {",
			"	public function new() {}",
			"	@:nullSafety(Off) public function take(d:Dynamic):T return d;",
			"}",
			"function make<V>():Holder<V> return new Holder<V>();",
			"function main():Int {",
			"	var holder:Holder<Pair> = make();",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	return holder.take(d).x;",
			"}"
		]);
		opens("Dynamic converted by the generic base a subclass fixes", [
			"class Holder<T> {",
			"	public function new() {}",
			"	@:nullSafety(Off) public function take(d:Dynamic):T return d;",
			"}",
			"class Fixed extends Holder<Pair> { public function new() super(); }",
			"function main():Int {",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	return new Fixed().take(d).x;",
			"}"
		]);
		opens("Dynamic converted by an interface default the class fixes", [
			"interface Taking<T> { @:nullSafety(Off) public function take(d:Dynamic):T { return d; } }",
			"class Fixed implements Taking<Pair> { public function new() {} }",
			"function main():Int {",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	return new Fixed().take(d).x;",
			"}"
		]);
		opens("a function value called through Dynamic", [
			"function read(p:Pair):Int return p.x;",
			"function main():Int {",
			"	var held:Dynamic = read;",
			"	var d:Dynamic = {x: 20, y: 22};",
			"	return held(d);",
			"}"
		]);
		closed("a subclass of a generic that converts nothing", [
			"class Holder<T> {",
			"	public var value:Null<T>;",
			"	public function new() {}",
			"}",
			"class Fixed extends Holder<Pair> { public function new() super(); }",
			"function main():Int {",
			"	var fixed = new Fixed();",
			"	fixed.value = {x: 20, y: 22};",
			"	var held = fixed.value;",
			"	return held == null ? 0 : held.x + held.y;",
			"}"
		]);
		closed("copying a record and keying an object map", [
			"class Key { public function new() {} }",
			"function main():Int {",
			"	var map:Map<Key, Pair> = new Map();",
			"	var key = new Key();",
			"	map.set(key, {x: 20, y: 22});",
			"	var held = runtime.DynamicAccess.copy(map.get(key));",
			"	return held == null ? 0 : held.x + held.y;",
			"}"
		]);
		println("PASS: generic type parameters open structure shapes only for values that may be foreign");
	}

	static function closed(name:String, lines:Array<String>):Void {
		var count = openedShapes(lines);
		if (count != 0)
			throw '$name: expected no open structure shape, got $count';
	}

	static function opens(name:String, lines:Array<String>):Void {
		var count = openedShapes(lines);
		if (count != 1)
			throw '$name: expected Pair to be open, got $count open shapes';
	}

	static function openedShapes(lines:Array<String>):Int {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({});
		compiler.addSourceRoot("stdlib");
		compiler.update("Main.hx", pair + lines.join("\n") + "\n");
		compiler.compile("Main");
		var facts = compiler.state.lastProgramFacts;
		if (facts == null)
			throw "the build kept no program facts";
		if (facts.allStructuresOpen)
			throw "a build that is not live opened every structure";
		var count = 0;
		for (_ in facts.openStructures.keys())
			count++;
		return count;
	}
}
