var writes = 0;

function effect():Int {
	writes++;
	return 99;
}

function main():Int {
	var total = 0;
	for (i in 0...4) {
		var values = new Array<Int>(16);
		values[0] = effect();
		values[15] = i;
		values.push(6);
		if (i % 2 == 0)
			values[10] = 4;
		total += values[15] + values[10] + values[16];
		if (values.length != 17)
			return 0;
	}
	return total + writes;
}
