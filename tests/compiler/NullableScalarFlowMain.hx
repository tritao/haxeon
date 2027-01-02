import compiler.Frontend;
import compiler.ir.Ir;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrObjectLayout;

class NullableScalarFlowMain {
	static function checkLayout():Void {
		var program = Frontend.compile('class Packed { public var a:Null<Int>; public var b:Null<Int>; '
			+ 'public var c:Null<Int>; public var d:Null<Int>; public var link:Null<Packed>; '
			+ 'public var x:Null<Float>; public var y:Null<Float>; public function new() {} } '
			+ 'function main():Int { var p = new Packed(); p.a = 42; return p.a == null ? 0 : p.a; }');
		var expected = [];
		for (group in [["a", "b", "c", "d"], ["x", "y"]]) {
			if (group[0] == "x")
				expected.push("link");
			for (presence in [true, false])
				for (name in group)
					expected.push(IrInlineValueLayout.fieldSlot(name, presence));
		}
		for (object in program.objects)
			if (object.fields.length > 0 && object.fields[0].name == expected[0]) {
				var actual = [for (field in object.fields) field.name];
				if (actual.join(",") != expected.join(","))
					throw 'Unexpected nullable field layout $actual';
				return;
			}
		throw "Missing nullable field layout";
	}

	static function checkMixedLayout():Void {
		// In a derived class the parent's last byte may leave no spare alignment padding.
		for (hasBase in [false, true]) {
			var layout = new IrObjectLayout(true, hasBase);
			layout.add("time", Nullable(F64), null);
			layout.add("count", Nullable(I32), null);
			layout.add("ready", Nullable(Bool), null);
			layout.add("stamp", Nullable(I64), null);
			layout.add("end", Nullable(I64), null);
			var groups = hasBase ? [["time"], ["count", "ready", "stamp", "end"]] : [
				["time", "count", "ready"],
				["stamp", "end"]
			];
			var expected = [];
			for (group in groups)
				for (presence in [true, false])
					for (name in group)
						expected.push(IrInlineValueLayout.fieldSlot(name, presence));
			var actual = [for (field in layout.finish()) field.name];
			if (actual.join(",") != expected.join(","))
				throw 'Unexpected mixed nullable field layout $actual';
		}
	}

	static function checkSeparatedFlags():Void {
		for (hasBase in [false, true]) {
			var layout = new IrObjectLayout(true, hasBase);
			layout.add("a", Nullable(I32), null);
			layout.add("middle", F64, null);
			layout.add("b", Nullable(F64), null);
			layout.add("c", Nullable(F64), null);
			layout.add("counter", I32, null);
			layout.add("d", Nullable(I32), null);
			layout.add("next", I32, null);
			layout.add("e", Nullable(I32), null);
			// A plus sign denotes a hidden presence byte.
			var expected = hasBase
				? "+a a middle +b +c +d +e b c counter d next e" : "+a +b +c +d a middle b c counter d next +e e";
			var names = [for (name in expected.split(" "))
				if (name.byteLength() == 1) IrInlineValueLayout.fieldSlot(name, false)
				else if (name.startsWith("+")) IrInlineValueLayout.fieldSlot(name.removePrefix("+"), true)
				else name];
			var actual = [for (field in layout.finish()) field.name];
			if (actual.join(",") != names.join(","))
				throw 'Unexpected separated flags $actual';
		}
	}

	static function main():Void {
		checkSeparatedFlags();
		checkLayout();
		checkMixedLayout();
		var program = Frontend.compile('function identity(value:Null<Int>):Int return value == null ? 7 : value; '
			+ 'function sum(a:Null<Int>, b:Null<Int>):Int return a != null && b != null ? a + b : -1; '
			+ '@:nullSafety(Off) function other(a:Null<Int>, b:Null<Int>):Int return a == null ? 7 : b; '
			+ 'function exercise(flag:Bool):Int { var x:Null<Int> = flag ? 21 : null; return sum(x, x) + other(x, x); } '
			+ 'function forward(value:Null<Int>):Int return identity(value); '
			+ 'function choose(flag:Bool):Int { var value:Null<Int> = flag ? 42 : null; return forward(value); } '
			+ 'function escape(value:Int):Dynamic { var optional:Null<Int> = value; return optional; } '
			+ 'function main():Int return choose(true);');
		// Spell the checked unbox explicitly in IR. An implicit nullable-to-Int conversion can default to zero.
		var b = new compiler.ir.IrBuilder();
		var first = b.argument("a", Nullable(I32)), second = b.argument("b", Nullable(I32));
		var absent = b.createBlock(), present = b.createBlock();
		b.branch(b.equal(first, b.constNull(Nullable(I32))), absent, present);
		b.select(absent);
		b.returnValue(b.constInt(7));
		b.select(present);
		b.returnValue(b.safeCast(second, I32));
		var name = Frontend.functionName("other");
		program.functions[program.functions.indexOf(find(program, name))] = b.finish(name, I32, Ordinary);
		var before = new IrInterpreter(program);
		if (before.run(Frontend.functionName("choose"), [true]) != 42
			|| before.run(Frontend.functionName("choose"), [false]) != 7
			|| before.run(Frontend.functionName("escape"), [13]) != 13)
			throw "Unexpected nullable scalar baseline";
		IrNullableScalarFlow.rewrite(program);
		IrVerifier.verify(program);
		var after = new IrInterpreter(program),
			choose = find(program, Frontend.functionName("choose")),
			escape = find(program, Frontend.functionName("escape"));
		if (after.run(Frontend.functionName("choose"), [true]) != 42 || after.run(Frontend.functionName("choose"),
			[false]) != 7 || after.run(Frontend.functionName("escape"), [13]) != 13)
			throw "Nullable scalar control flow changed";
		var chooseBoxes = countBoxes(choose), escapeBoxes = countBoxes(escape);
		if (chooseBoxes != 0 || escapeBoxes != 1)
			throw 'Expected scalar components for local values and a box at the dynamic escape, got $chooseBoxes and $escapeBoxes';
		find(program, "$nullable-scalar:split:" + Frontend.functionName("forward"));
		find(program, "$nullable-scalar:split:" + Frontend.functionName("identity"));
		var sum = find(program, IrNullableScalarFlow.SPLIT_PREFIX + Frontend.functionName("sum"));
		var other = find(program, IrNullableScalarFlow.SPLIT_PREFIX + Frontend.functionName("other"));
		if (checks(sum) != 0 || checks(other) != 1)
			throw 'Expected only the unguarded input to need a check, got ${checks(sum)} and ${checks(other)}';
		if (after.run(Frontend.functionName("exercise"), [true]) != 63
			|| after.run(Frontend.functionName("exercise"), [false]) != 6)
			throw "Nullable guards changed the result";
		checkPreservesNonNullMask();
		println("PASS: nullable scalar joins stay unboxed and dynamic escapes retain their box");
	}

	static function checkPreservesNonNullMask():Void {
		var program = Frontend.compile('function pick(n:Null<Int>, text:String):String return n == null ? text : text; '
			+ 'function useLocal(flag:Bool, text:String):String { var n:Null<Int> = flag ? 1 : null; return pick(n, text); } '
			+ 'function main():Int return useLocal(true, "ok").byteLength();');
		var useLocalName = Frontend.functionName("useLocal"),
			pickName = Frontend.functionName("pick");
		var useLocalBefore = find(program, useLocalName),
			pickBefore = find(program, pickName);
		if (!useLocalBefore.hasNonNullReturn() || !useLocalBefore.hasNonNullArgument(1))
			throw "Expected strict non-null declarations on useLocal before rewrite";
		if (!pickBefore.hasNonNullReturn() || !pickBefore.hasNonNullArgument(1))
			throw "Expected strict non-null declarations on pick before rewrite";
		IrNullableScalarFlow.rewrite(program);
		IrVerifier.verify(program);
		var useLocalAfter = find(program, useLocalName);
		if (!useLocalAfter.hasNonNullReturn() || !useLocalAfter.hasNonNullArgument(1))
			throw "In-place nullable scalar rewrite dropped nonNullMask declarations";
		var pickSplit = find(program, IrNullableScalarFlow.SPLIT_PREFIX + pickName);
		// Arg 0 (Null<Int>) split into (present:Bool, payload:Int), shifting `text:String` from index 1 to index 2.
		if (!pickSplit.hasNonNullReturn() || pickSplit.hasNonNullArgument(1) || !pickSplit.hasNonNullArgument(2))
			throw 'Split nullable scalar specialization lost or mis-shifted nonNullMask (${pickSplit.nonNullMask})';
	}

	static function find(program:IrProgram, name:String):compiler.ir.IrFunction {
		for (fn in program.functions) if (fn.name == name) return fn;
		throw 'Missing function $name';
	}

	static function checks(fn:compiler.ir.IrFunction):Int
		return IrRows.count(fn, compiler.ir.IrOpcode.Call,
			(body, row) -> (body.symbol(row).name).startsWith(IrNullableScalarFlow.PREFIX));

	static function countBoxes(fn:compiler.ir.IrFunction):Int {
		return IrRows.count(fn, compiler.ir.IrOpcode.ToDyn,
			(body, row) -> runtime.EnumOf.enumEq(body.valueType(body.output(row)), Nullable(I32))
			&& body.valueType(body.operand(row, 0)) == I32);
	}
}
