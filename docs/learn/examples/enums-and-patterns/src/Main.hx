enum Delivery {
	Pickup;
	Courier(address:String);
}

typedef Order = {delivery:Delivery, paid:Bool};

function describe(order:Order):String {
	return switch (order) {
		case {paid: false}: "Awaiting payment";
		case {paid: true, delivery: Pickup}: "Ready for pickup";
		case {paid: true, delivery: Courier(address)}: 'Send to $address';
	};
}

function shippingLabel(order:Order):String {
	if (order.delivery is Courier(address))
		return 'Courier: $address';
	return "Store pickup";
}

function main():Void {
	final order:Order = {delivery: Courier("8 Oak Street"), paid: true};
	println(describe({delivery: Pickup, paid: false}));
	println(describe({delivery: Pickup, paid: true}));
	println(describe(order));
	println(shippingLabel(order));
}
