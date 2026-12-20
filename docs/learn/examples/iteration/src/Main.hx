class Countdown {
	var remaining:Int;

	public function new(start:Int) {
		remaining = start;
	}

	public function hasNext():Bool {
		return remaining > 0;
	}

	public function next():Int {
		return remaining--;
	}
}

function main():Void {
	for (i in 0...2)
		println(i);
	for (step in 1..=3)
		println('step $step');
	for (index => fruit in ["pear", "plum"])
		println('$index: $fruit');
	for (number in Countdown(2))
		println('T-$number');
}
