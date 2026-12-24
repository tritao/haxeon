import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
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
