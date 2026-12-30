function subtotal(unitPrice:Int, quantity:Int) {
	return unitPrice * quantity;
}

function main():Void {
	final item = "notebook";
	var quantity = 2;
	quantity += 1;
	final total = subtotal(1_000, quantity);
	final mask = 0b1100_0101;
	println('$quantity × $item = ${total} credits');
	println('mask=$mask');
}
