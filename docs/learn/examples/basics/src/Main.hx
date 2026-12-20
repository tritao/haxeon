function subtotal(unitPrice:Int, quantity:Int) {
	return unitPrice * quantity;
}

function main():Void {
	final item = "notebook";
	var quantity = 2;
	quantity += 1;
	final total = subtotal(1_000, quantity);
	final mask = 0b1100_0101;
	final scale:Float32 = (1.75:Float32).clamp((0.0:Float32), (1.5:Float32));
	println('$quantity × $item = ${total} credits');
	println('mask=$mask scale=${scale.round().toInt()}');
}
