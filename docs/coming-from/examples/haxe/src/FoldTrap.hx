function foldExample(values:Array<Int>):Int {
	final sum = values.fold(0, (acc, item) -> acc + item);
	return sum;
}
