import std.Equality;
import std.expression.Value;
import std.test.Expect;

@:test function scalarValueEquality():Void {
	Expect.equal(Value.Number(3.5, "length"), Value.Number(3.5, "length"));
	Expect.that(Value.Number(3.5, "length") != Value.Number(3.5, "time"));
	Expect.that(Value.Number(3.5, "length") != Value.Number(3.5, ""));
	Expect.that(Value.Number(3.5, "") != Value.Number(4.5, ""));

	// Canonical IEEE-754 numeric equality: -0.0 == 0.0, NaN != NaN.
	Expect.equal(Value.Number(-0.0, ""), Value.Number(0.0, ""));
	Expect.equal(Value.Number(-0.0, "length"), Value.Number(0.0, "length"));
	final nanValue = Value.Number(Math.NaN, "");
	Expect.that(!(nanValue == nanValue));
	Expect.that(!nanValue.equals(Value.Number(Math.NaN, "")));
	Expect.that(nanValue != Value.Number(Math.NaN, ""));
	Expect.equal(Value.Number(Math.POSITIVE_INFINITY, ""), Value.Number(Math.POSITIVE_INFINITY, ""));
	Expect.that(Value.Number(Math.POSITIVE_INFINITY, "") != Value.Number(Math.NEGATIVE_INFINITY, ""));

	Expect.equal(Value.Text("hello"), Value.Text("hello"));
	Expect.equal(Value.Text(""), Value.Text(""));
	Expect.that(Value.Text("hello") != Value.Text("world"));

	Expect.equal(Value.Boolean(true), Value.Boolean(true));
	Expect.equal(Value.Boolean(false), Value.Boolean(false));
	Expect.that(Value.Boolean(true) != Value.Boolean(false));

	Expect.equal(Value.Nil, Value.Nil);
	Expect.that(Value.Nil != Value.Boolean(false));
	Expect.that(Value.Nil != Value.Number(0.0, ""));
	Expect.that(Value.Nil != Value.Text(""));
	Expect.that(Value.Nil != Value.List([]));
	Expect.that(Value.Nil != Value.Record([]));
}

@:test function listValueEquality():Void {
	Expect.equal(Value.List([]), Value.List([]));
	Expect.equal(Value.List([Number(1.0, ""), Text("a"), Boolean(true), Nil]),
		Value.List([Number(1.0, ""), Text("a"), Boolean(true), Nil]));
	Expect.that(Value.List([Number(1.0, ""), Number(2.0, "")]) != Value.List([Number(2.0, ""), Number(1.0, "")]));
	Expect.that(Value.List([Number(1.0, "")]) != Value.List([Number(1.0, ""), Number(2.0, "")]));

	// Nested lists and NaN inside lists.
	final nestedA = Value.List([List([Number(-0.0, "m"), Text("x")]), Nil]);
	final nestedB = Value.List([List([Number(0.0, "m"), Text("x")]), Nil]);
	Expect.equal(nestedA, nestedB);
	final nanList = Value.List([Number(Math.NaN, "")]);
	Expect.that(!(nanList == nanList));
	Expect.that(nanList != Value.List([Number(Math.NaN, "")]));
}

@:test function recordValueEquality():Void {
	Expect.equal(Value.Record([]), Value.Record([]));

	// Insertion order must not affect record equality.
	final first:Map<String, Value> = [];
	first.set("a", Number(1.0, "length"));
	first.set("b", Text("ok"));
	final second:Map<String, Value> = [];
	second.set("b", Text("ok"));
	second.set("a", Number(1.0, "length"));
	Expect.equal(Value.Record(first), Value.Record(second));

	// Extra, missing, or mismatched keys/values.
	final extra:Map<String, Value> = ["a" => Number(1.0, "length"), "b" => Text("ok"), "c" => Nil];
	Expect.that(Value.Record(first) != Value.Record(extra));
	Expect.that(Value.Record(extra) != Value.Record(first));
	Expect.that(Value.Record(["a" => Number(1.0, "")]) != Value.Record(["b" => Number(1.0, "")]));
	Expect.that(Value.Record(["a" => Number(1.0, "")]) != Value.Record(["a" => Number(2.0, "")]));

	// Deeply nested records and lists.
	final deepA = Value.Record([
		"items" => List([Record(["z" => Number(-0.0, ""), "flag" => Boolean(false)]), Nil]),
		"meta" => Record(["name" => Text("wall")])
	]);
	final deepB = Value.Record([
		"meta" => Record(["name" => Text("wall")]),
		"items" => List([Record(["flag" => Boolean(false), "z" => Number(0.0, "")]), Nil])
	]);
	Expect.equal(deepA, deepB);

	// NaN inside a record is never equal to itself.
	final nanRecord = Value.Record(["bad" => Number(Math.NaN, "")]);
	Expect.that(!(nanRecord == nanRecord));
	Expect.that(nanRecord != Value.Record(["bad" => Number(Math.NaN, "")]));
}

@:test function crossVariantAndEquatableIntegration():Void {
	final samples:Array<Value> = [
		Number(0.0, ""),
		Text("0"),
		Boolean(false),
		Nil,
		List([]),
		Record([])
	];
	for (i in 0...samples.length) {
		for (j in 0...samples.length) {
			Expect.equal(samples[i] == samples[j], i == j);
			Expect.equal(Equality.equals(samples[i], samples[j]), i == j);
		}
	}
	Expect.that(samples.contains(Value.List([])));
	Expect.that(samples.contains(Value.Record([])));
	Expect.that(!samples.contains(Value.Text("missing")));

	final absentA:Null<Value> = null;
	final absentB:Null<Value> = null;
	final present:Null<Value> = Value.Nil;
	Expect.that(absentA == absentB);
	Expect.that(absentA != present);
}
