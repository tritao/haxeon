import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
import std.expression.Value;
import std.test.Expect;

@:test function references():Void {
	final bindings:Map<String, Expression> = [
		"a" => Decimal("4", "m"),
		"b" => Binary("-", Path(["a"]), Decimal("500", "mm")),
		"loop" => Path(["loop"]),
		"bad" => Binary("+", Path(["a"]), Decimal("1", "")),
		"zero" => Binary("/", Path(["a"]), Decimal("0", "")),
		"missing" => Path(["other"])
	];
	final context = new Context();
	context.units.set("m", {factor: 1000.0, dimension: "length"});
	context.units.set("mm", {factor: 1.0, dimension: "length"});
	final ev = new Evaluator(context, bindings);
	Expect.that(ev.resolve("b").unwrap().match(Number(3500.0, "length")));
	Expect.equal(ev.dependencies("b")[0], "a");
	for (name in ["loop", "bad", "zero", "missing"]) Expect.that(ev.resolve(name).isErr());
	Expect.that(new Evaluator(new Context(), bindings).resolve("a").isErr());
}

@:test function diamond():Void {
	final ctx = new Context();
	var calls = 0;
	ctx.functions.set("tap", args -> {
		calls++;
		return Ok(args[0]);
	});
	final inputs:Map<String, Expression>= [
		"x" => Decimal("1", ""),
		"a" => Call("tap", [Path(["x"])]),
		"b" => Call("tap", [Path(["x"])]),
		"sum" => Binary("+", Path(["a"]), Path(["b"])),
		"other" => Call("tap", [Decimal("12", "")])
	];
	final first = new Evaluator(ctx, inputs);
	Expect.that(first.resolve("sum").unwrap().match(Number(2.0, "")));
	Expect.that(first.resolve("other").isOk());
	Expect.equal(calls, 3);
	inputs.set("x", Decimal("4", ""));
	final next = first.update(inputs);
	Expect.that(next.resolve("sum").unwrap().match(Number(8.0, "")));
	Expect.that(next.resolve("other").isOk());
	Expect.equal(next.reusedKeys().join(","), "other");
	Expect.equal(next.evaluatedKeys().join(","), "x,a,b,sum");
	Expect.equal(calls, 5);
	Expect.that(first.resolve("sum").unwrap().match(Number(2.0, "")));
	final noChange = next.update(inputs);
	Expect.equal(noChange.reusedKeys().length, 5);
	Expect.equal(noChange.dependencies("sum").join(","), "a,b");
	final refresh = noChange.update(inputs, ctx, ["a"]);
	Expect.that(refresh.resolve("sum").isOk());
	Expect.equal(refresh.evaluatedKeys().join(","), "a,sum");
	Expect.equal(calls, 6);
}

@:test function dynamicCapabilities():Void {
	final ctx = new Context();
	ctx.units.set("cm", {factor: 10.0, dimension: "length"});
	ctx.functions.set("measure", args -> Ok(args[0]));
	final inputs:Map<String, Expression>= [
		"length" => Decimal("4", "cm"),
		"areaInput" => Call("measure", [Path(["length"])]),
		"other" => Decimal("3", "")
	];
	final initial = new Evaluator(ctx, inputs);
	Expect.that(initial.resolve("areaInput").unwrap().match(Number(40.0, "length")));
	Expect.that(initial.resolve("other").isOk());
	ctx.units.set("cm", {factor: 100.0, dimension: "length"});
	final scaled = initial.update(inputs, ctx);
	Expect.that(scaled.resolve("areaInput").unwrap().match(Number(400.0, "length")));
	Expect.equal(scaled.reusedKeys().join(","), "other");
	ctx.functions.set("measure", args -> Ok(Number(77.0, "length")));
	final replaced = scaled.update(inputs, ctx);
	Expect.that(replaced.resolve("areaInput").unwrap().match(Number(77.0, "length")));
	Expect.equal(replaced.evaluatedKeys().join(","), "areaInput");
	ctx.functions.remove("measure");
	Expect.that(replaced.update(inputs, ctx).resolve("areaInput").isErr());
	Expect.that(initial.resolve("areaInput").unwrap().match(Number(40.0, "length")));
}

@:test function rewired():Void {
	final inputs:Map<String, Expression>= [
		"x" => Decimal("1", ""), "y" => Decimal("2", ""),
		"target" => Path(["x"]), "result" => Negative(Negative(Path(["target"])))
	];
	final first = new Evaluator(new Context(), inputs);
	Expect.that(first.resolve("result").isOk());
	inputs.set("target", Path(["y"]));
	final second = first.update(inputs);
	Expect.that(second.resolve("result").unwrap().match(Number(2.0, "")));
	Expect.equal(second.dependencies("target").join(","), "y");
	inputs.remove("x");
	final removed = second.update(inputs);
	Expect.equal(removed.reusedKeys().length, 3);
	Expect.that(removed.resolve("x").isErr());
	inputs.set("y", Path(["result"]));
	Expect.that(removed.update(inputs).resolve("result").isErr());
	inputs.remove("y");
	Expect.that(removed.update(inputs).resolve("result").isErr());
	Expect.equal(first.dependencies("target").join(","), "x");
	Expect.that(first.resolve("result").unwrap().match(Number(1.0, "")));
}

@:test function nestedValues():Void {
	final first = new Evaluator(new Context(), ["r" => Record(["foo" => Items([Boolean(true), Nil, Text("a")])])]);
	Expect.that(first.resolve("r").isOk());
	final copy = first.update(["r" => Record(["foo" => Items([Boolean(true), Nil, Text("a")])])]);
	Expect.equal(copy.reusedKeys().length, 1);
	final diff = copy.update(["r" => Record(["foo" => Items([Boolean(true), Nil, Text("b")])])]);
	Expect.equal(diff.reusedKeys().length, 0);
}

@:test function independentCalculations():Void {
	final ctx = new Context();
	var calls = 0;
	ctx.functions.set("measure", args -> {
		calls++;
		return Ok(args[0]);
	});
	final inputs:Map<String, Expression>= [];
	for (i in 0...1000) {
		inputs.set('item$i.width', Decimal('$i', ""));
		inputs.set('item$i.measured', Call("measure", [Path(['item$i', "width"])]));
	}
	final initial = new Evaluator(ctx, inputs);
	for (i in 0...1000) Expect.that(initial.resolve('item$i.measured').isOk());
	Expect.equal(calls, 1000);
	inputs.set("item421.width", Decimal("1234", ""));
	final updated = initial.update(inputs);
	for (i in 0...1000) Expect.that(updated.resolve('item$i.measured').isOk());
	Expect.equal(calls, 1001);
	Expect.equal(updated.reusedKeys().length, 1998);
	Expect.equal(updated.evaluatedKeys().join(","), "item421.width,item421.measured");
	Expect.that(updated.resolve("item421.measured").unwrap().match(Number(1234.0, "")));
	Expect.that(initial.resolve("item421.measured").unwrap().match(Number(421.0, "")));
	final returned = updated.dependencies("item421.measured");
	returned.push("unexpected");
	Expect.equal(initial.dependencies("item421.measured").length, 1);
	Expect.equal(updated.dependencies("item421.measured").length, 1);
}

@:test function blockReferences():Void {
	final inputs:Map<String, Expression> = [
		"wall" => Items([Reference("p1"), Call("f", [Negative(Reference("p2"))])]),
		"one" => Reference("p1")
	];
	final ids:Array<String> = [];
	inputs.get("wall")?.visit(part -> switch part {
		case Reference(id): ids.push(id);
		default:
	});
	Expect.equal(ids.join(","), "p1,p2");
	final model = new Evaluator(new Context(), inputs);
	Expect.that(model.resolve("one").unwrap().match(Text("p1")));
	inputs.set("one", Reference("p1"));
	Expect.equal(model.update(inputs).reusedKeys().join(","), "one");
	inputs.set("one", Text("p1"));
	Expect.equal(model.update(inputs).reusedKeys().length, 0);
}

@:test function referencePaths():Void {
	final ctx = new Context();
	ctx.units.set("m", {factor: 1000.0, dimension: "length"});
	// Direct `#id.field` binding without aliases.
	final direct = new Evaluator(ctx, [
		"#bedroom_1.width" => Decimal("4", "m"),
		"#hall.width" => Decimal("2", "m"),
		"total" => Binary("+", ReferencePath("bedroom_1", ["width"]), ReferencePath("hall", ["width"]))
	]);
	Expect.that(direct.resolve("total").unwrap().match(Number(6000.0, "length")));
	Expect.equal(direct.dependencies("total").join(","), "#bedroom_1.width,#hall.width");

	// Aliased `#id.field` binding (as Schema uses: `#id` -> block path prefix).
	final inputs:Map<String, Expression> = [
		"space.master.width" => Decimal("4", "m"),
		"space.hall.width" => Binary("+", ReferencePath("bedroom_1", ["width"]), Decimal("1", "m")),
		"space.total.width" => Binary("*", ReferencePath("hall", ["width"]), Decimal("2", "")),
		"space.other.width" => Decimal("3", "m")
	];
	final aliases:Map<String, String> = [
		"bedroom_1" => "space.master",
		"hall" => "space.hall",
		"total" => "space.total",
		"other" => "space.other"
	];
	final first = new Evaluator(ctx, inputs, aliases);
	Expect.that(first.resolve("space.total.width").unwrap().match(Number(10000.0, "length")));
	Expect.that(first.resolve("space.other.width").unwrap().match(Number(3000.0, "length")));
	Expect.equal(first.dependencies("space.hall.width").join(","), "space.master.width");
	Expect.equal(first.dependencies("space.total.width").join(","), "space.hall.width");

	// Incremental update: changing `#bedroom_1.width` re-evaluates only its transitive dependents.
	inputs.set("space.master.width", Decimal("5", "m"));
	final second = first.update(inputs, ctx, null, aliases);
	Expect.that(second.resolve("space.total.width").unwrap().match(Number(12000.0, "length")));
	Expect.equal(second.evaluatedKeys().join(","), "space.master.width,space.hall.width,space.total.width");
	Expect.equal(second.reusedKeys().join(","), "space.other.width");

	// Alias remapping invalidates dependents of the remapped ID.
	final renamedInputs:Map<String, Expression> = [
		"space.primary.width" => Decimal("6", "m"),
		"space.hall.width" => Binary("+", ReferencePath("bedroom_1", ["width"]), Decimal("1", "m")),
		"space.total.width" => Binary("*", ReferencePath("hall", ["width"]), Decimal("2", "")),
		"space.other.width" => Decimal("3", "m")
	];
	final renamedAliases:Map<String, String> = [
		"bedroom_1" => "space.primary",
		"hall" => "space.hall",
		"total" => "space.total",
		"other" => "space.other"
	];
	final third = second.update(renamedInputs, ctx, null, renamedAliases);
	Expect.that(third.resolve("space.total.width").unwrap().match(Number(14000.0, "length")));
	Expect.equal(third.dependencies("space.hall.width").join(","), "space.primary.width");
	Expect.equal(third.reusedKeys().join(","), "space.other.width");

	// Cycles and unknown fields via `#id.field` fail cleanly.
	final cyclic = new Evaluator(ctx, [
		"a.x" => ReferencePath("b", ["x"]),
		"b.x" => ReferencePath("a", ["x"])
	], [
		"a" => "a",
		"b" => "b"
	]);
	Expect.that(cyclic.resolve("a.x").isErr());
	Expect.that(first.resolve("space.master.missing").isErr());

	// Expression.visit visits ReferencePath.
	var visited = 0;
	Binary("+", ReferencePath("a", ["x"]), ReferencePath("b", ["y"])).visit(e -> switch e {
		case ReferencePath(_, _): visited++;
		default:
	});
	Expect.equal(visited, 2);
}

/** The value of `expr` with `on` true, `off` false, `wide` 2m and `loop` a cycle. */
function evaluated(expr:Expression):Result<Value, String> {
	final context = new Context();
	context.units.set("m", {factor: 1.0, dimension: "length"});
	context.units.set("cm", {factor: 0.01, dimension: "length"});
	context.units.set("mm", {factor: 0.001, dimension: "length"});
	context.units.set("s", {factor: 1.0, dimension: "time"});
	return new Evaluator(context, [
		"x" => expr,
		"on" => Boolean(true),
		"off" => Boolean(false),
		"wide" => Decimal("2", "m"),
		"loop" => Path(["loop"])
	]).resolve("x");
}

function expectTrue(expr:Expression):Void Expect.that(evaluated(expr).unwrap().match(Boolean(true)));

function expectFault(expr:Expression, message:String):Void {
	switch evaluated(expr) {
		case Err(found): Expect.equal(found, "x: " + message);
		case Ok(_): throw Exception("Expected: " + message);
	}
}

@:test function comparisons():Void {
	expectTrue(Binary("<", Decimal("200", "mm"), Decimal("1", "m")));
	expectTrue(Binary(">=", Path(["wide"]), Decimal("2000", "mm")));
	expectTrue(Binary("!=", Decimal("1", "m"), Decimal("1", "mm")));
	expectTrue(Binary("<=", Text("a"), Text("b")));
	expectTrue(Binary(">", Text("é"), Text("z")));
	expectTrue(Binary("==", Text("a"), Text("a")));
	expectTrue(Binary("!=", Boolean(true), Boolean(false)));
	expectTrue(Binary("==", Nil, Nil));
	expectTrue(Binary("!=", Decimal("1", "mm"), Nil));
	// Units and sums round; neighbouring whole numbers do not merge.
	expectTrue(Binary("==", Decimal("3", "mm"), Decimal("0.3", "cm")));
	expectTrue(Binary("==", Binary("+", Decimal("0.1", ""), Decimal("0.2", "")), Decimal("0.3", "")));
	expectTrue(Binary("<", Decimal("1125899906842622", ""), Decimal("1125899906842623", "")));
	for (op in ["==", "!=", "<", "<=", ">", ">="]) {
		expectFault(Binary(op, Decimal("1", "mm"), Decimal("1", "s")),
			'Cannot compare a quantity of length with a quantity of time for $op');
		expectFault(Binary(op, Decimal("1", "mm"), Decimal("1", "")),
			'Cannot compare a quantity of length with a number for $op');
		expectFault(Binary(op, Text("1"), Decimal("1", "")), 'Cannot compare text with a number for $op');
		expectFault(Binary(op, Items([]), Items([])), 'Cannot compare a list with a list for $op');
	}
	expectFault(Binary("<", Boolean(false), Boolean(true)), "Cannot compare a boolean with a boolean for <");
	expectFault(Binary("<", Nil, Decimal("1", "")), "Cannot compare null with a number for <");
}

@:test function logic():Void {
	expectTrue(Not(Path(["off"])));
	expectTrue(Binary("&&", Path(["on"]), Not(Path(["off"]))));
	expectTrue(Binary("||", Path(["off"]), Path(["on"])));
	// The right side is not evaluated once the left decides.
	expectTrue(Binary("||", Path(["on"]), Path(["loop"])));
	expectTrue(Not(Binary("&&", Path(["off"]), Path(["loop"]))));
	Expect.that(evaluated(Binary("&&", Path(["on"]), Path(["loop"]))).isErr());
	expectFault(Binary("&&", Decimal("1", ""), Boolean(true)), "Expected a boolean for &&, found a number");
	expectFault(Binary("||", Boolean(false), Text("yes")), "Expected a boolean for ||, found text");
	expectFault(Not(Nil), "Expected a boolean for !, found null");
}

@:test function conditionals():Void {
	Expect.that(evaluated(Conditional(Path(["on"]), Path(["wide"]), Path(["loop"]))).unwrap()
		.match(Number(2.0, "length")));
	Expect.that(evaluated(Conditional(Path(["off"]), Path(["loop"]), Text("b"))).unwrap().match(Text("b")));
	expectFault(Conditional(Decimal("1", ""), Nil, Nil), "Expected a boolean for if, found a number");
	var visited = 0;
	Conditional(Not(Nil), Path(["a"]), Binary("<", Nil, Nil)).visit(_ -> visited++);
	Expect.equal(visited, 7);
}

@:test function conditionalDependencies():Void {
	final inputs:Map<String, Expression> = [
		"flag" => Boolean(true),
		"a" => Decimal("1", ""),
		"b" => Decimal("2", ""),
		"pick" => Conditional(Path(["flag"]), Path(["a"]), Path(["b"]))
	];
	final first = new Evaluator(new Context(), inputs);
	Expect.that(first.resolve("pick").unwrap().match(Number(1.0, "")));
	Expect.equal(first.dependencies("pick").join(","), "flag,a");
	// The branch not taken is no dependency until the condition turns.
	inputs.set("b", Decimal("3", ""));
	final other = first.update(inputs);
	Expect.that(other.reusedKeys().contains("pick"));
	inputs.set("flag", Not(Boolean(true)));
	final turned = other.update(inputs);
	Expect.that(turned.resolve("pick").unwrap().match(Number(3.0, "")));
	Expect.equal(turned.dependencies("pick").join(","), "flag,b");
	inputs.set("pick", Conditional(Path(["flag"]), Path(["b"]), Path(["b"])));
	Expect.that(!turned.update(inputs).reusedKeys().contains("pick"));
}

@:test function membershipIn():Void {
	expectTrue(Binary("in", Text("oak"), Items([Text("oak"), Text("ash")])));
	Expect.that(evaluated(Binary("in", Text("pine"), Items([Text("oak"), Text("ash")]))).unwrap()
		.match(Boolean(false)));
	expectTrue(Binary("in", Decimal("3", "mm"), Items([Decimal("0.3", "cm"), Decimal("1", "m")])));
	expectTrue(Binary("in", Boolean(true), Items([Boolean(false), Boolean(true)])));
	expectTrue(Binary("in", Nil, Items([Nil, Text("a")])));
	Expect.that(evaluated(Binary("in", Nil, Items([Text("a")]))).unwrap().match(Boolean(false)));
	expectTrue(Binary("in", Text("a"), Items([Nil, Text("a")])));
	Expect.that(evaluated(Binary("in", Text("a"), Items([]))).unwrap().match(Boolean(false)));
	expectFault(Binary("in", Text("a"), Text("abc")), "Expected a list for in, found text");
	expectFault(Binary("in", Decimal("1", ""), Decimal("2", "")), "Expected a list for in, found a number");
	expectFault(Binary("in", Decimal("1", "mm"), Items([Decimal("1", "")])),
		"Cannot compare a quantity of length with a number for in");
	expectFault(Binary("in", Decimal("1", "mm"), Items([Decimal("1", "mm"), Decimal("1", "s")])),
		"Cannot compare a quantity of length with a quantity of time for in");
}

@:test function listArithmetic():Void {
	Expect.that(evaluated(Binary("+", Items([Text("a"), Text("b")]), Items([Text("c")]))).unwrap()
		.equals(List([Text("a"), Text("b"), Text("c")])));
	Expect.that(evaluated(Binary("+", Items([]), Items([Decimal("1", ""), Decimal("2", "")]))).unwrap()
		.equals(List([Number(1.0, ""), Number(2.0, "")])));
	Expect.that(evaluated(Binary("-", Items([Text("a"), Text("b"), Text("a"), Text("c")]),
		Items([Text("a"), Text("z")]))).unwrap().equals(List([
			Text("b"),
			Text("c")
		])));
	Expect.that(evaluated(Binary("-", Items([Decimal("100", "mm"), Decimal("200", "mm"), Decimal("300", "mm")]),
		Items([Decimal("0.1", "m"), Decimal("0.3", "m")]))).unwrap().equals(List([Number(0.2, "length")])));
	Expect.that(evaluated(Binary("-", Items([Nil, Text("a")]), Items([Nil]))).unwrap().equals(List([Text("a")])));
	expectFault(Binary("+", Items([Decimal("1", "")]), Decimal("2", "")), "Expected numbers or lists for +");
	expectFault(Binary("-", Decimal("1", ""), Items([Decimal("1", "")])), "Expected numbers or lists for -");
	expectFault(Binary("-", Items([Decimal("1", "m")]), Items([Decimal("1", "")])),
		"Cannot compare a quantity of length with a number for -");
}

@:test function scopedLocals():Void {
	final inputs:Map<String, Expression> = [
		"$let:a:v" => Decimal("10", ""),
		"$let:b:v" => Decimal("20", ""),
		"a.x" => Binary("+", Path(["v"]), Decimal("1", "")),
		"b.x" => Binary("+", Path(["v"]), Decimal("2", ""))
	];
	final locals:Map<String, Map<String, String>> = [
		"a.x" => ["v" => "$let:a:v"],
		"b.x" => ["v" => "$let:b:v"]
	];
	final first = new Evaluator(new Context(), inputs, null, locals);
	Expect.that(first.resolve("a.x").unwrap().match(Number(11.0, "")));
	Expect.that(first.resolve("b.x").unwrap().match(Number(22.0, "")));

	// Changing a's local invalidates only a.x; b's local and b.x stay cached.
	inputs.set("$let:a:v", Decimal("30", ""));
	final updated = first.update(inputs, null, null, null, locals);
	Expect.that(updated.resolve("a.x").unwrap().match(Number(31.0, "")));
	Expect.that(updated.resolve("b.x").unwrap().match(Number(22.0, "")));
	Expect.that(updated.reusedKeys().contains("b.x") && updated.reusedKeys().contains("$let:b:v"));
	Expect.that(!updated.reusedKeys().contains("a.x"));

	// Rebinding a.x's local scope to b's local invalidates a.x even though its expression text did not change.
	final reboundLocals:Map<String, Map<String, String>> = [
		"a.x" => ["v" => "$let:b:v"],
		"b.x" => ["v" => "$let:b:v"]
	];
	final rebound = updated.update(inputs, null, null, null, reboundLocals);
	Expect.that(rebound.resolve("a.x").unwrap().match(Number(21.0, "")));
	Expect.that(rebound.reusedKeys().contains("b.x"));
	Expect.that(!rebound.reusedKeys().contains("a.x"));
}

@:test function hostVariables():Void {
	final ctx = new Context();
	ctx.variables.set("os", Text("linux"));
	final inputs:Map<String, Expression> = [
		"is_posix" => Binary("in", Path(["os"]), Items([Text("linux"), Text("macos")])),
		"other" => Decimal("7", "")
	];
	final first = new Evaluator(ctx, inputs);
	Expect.that(first.resolve("is_posix").unwrap().match(Boolean(true)));
	Expect.that(first.resolve("other").isOk());
	ctx.variables.set("os", Text("windows"));
	final next = first.update(inputs, ctx);
	Expect.that(next.resolve("is_posix").unwrap().match(Boolean(false)));
	Expect.that(next.reusedKeys().contains("other"));
	Expect.that(!next.reusedKeys().contains("is_posix"));
}
