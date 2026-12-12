class Step {
	public var amount:Int;

	public inline function new(amount:Int) {
		this.amount = amount;
	}
}

// Both fresh arguments keep their positions as depth changes.
@:noInline function sum(step:Step, depth:Int, base:Array<Int>):Int {
	if (depth == 0)
		return base[0];
	return step.amount + sum(step, depth - 1, base);
}

// Passing the same object to a writable parameter makes later reads observe that write.
@:noInline function update(source:Step, target:Step, depth:Int):Int {
	target.amount += 1;
	if (depth == 0)
		return source.amount;
	return update(source, source, depth - 1) + source.amount;
}

function main():Int {
	if (sum(new Step(5), 8, [2]) != 42)
		return 1;
	if (update(new Step(20), new Step(0), 1) != 42)
		return 2;
	return 42;
}
