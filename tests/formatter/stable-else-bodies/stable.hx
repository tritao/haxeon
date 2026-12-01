// An else after braceless bodies continues the nearest if: the bodies inside that if end with it.
function pick(items:Array<Int>, take:Bool, inner:Bool):Int {
	var total = 0;
	if (take)
		for (item in items)
			total += item;
	else
		total = -1;
	if (take)
		if (inner)
			total++;
		else
			total--;
	while (total > 100)
		if (inner)
			total -= 2;
		else
			total -= 1;
	return total;
}
