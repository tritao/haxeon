function main():Int {
	var negative = -42;
	var minimum:Int = -2147483647 - 1;
	var missing:Dynamic = null;
	if ('${0}' != "0" || '${40}' != "40" || '$negative' != "-42"
		|| '$minimum' != "-2147483648")
		return 0;
	if ('${true}' != "true" || '${false}' != "false")
		return 0;
	if ('${3.5}' != "3.5" || '${-3.5}' != "-3.5" || '${0.005}' != "0.005"
		|| '${3.25}' != "3.25")
		return 0;
	if ('${"ready"}' != "ready" || '$missing' != "null")
		return 0;
	return 42;
}
