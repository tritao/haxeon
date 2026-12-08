function main():Int {
	var f = String.fromCharCode;
	var text = String.fromCharCode(72) + f(0x263A);
	if (Int.MAX + 1 != Int.MIN || Int.MIN.abs() != Int.MIN || Int.MAX != 2147483647)
		return 1;
	return text.charCodeAt(0) == 72 && text.substr(1) == f(0x263A) ? 42 : 2;
}
