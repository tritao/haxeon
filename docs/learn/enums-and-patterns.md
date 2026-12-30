# Enums and pattern matching

Declare an `enum` when a value takes one of a fixed set of forms. Cases can carry payloads (`Courier`) or stand alone (`Pickup`):

```haxe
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
```

Structure patterns match the fields you name, so `case {paid: false}:` handles both unpaid pickup and unpaid courier
orders. Because the cases cover every `Order`, the `switch` produces a `String` without a default branch.

When you only need to match one case, use `is` to test the variant and bind its payload inside the branch:

```haxe
function shippingLabel(order:Order):String {
	if (order.delivery is Courier(address))
		return 'Courier: $address';
	return "Store pickup";
}
```

```haxe
function main():Void {
	final order:Order = {delivery: Courier("8 Oak Street"), paid: true};
	println(describe({delivery: Pickup, paid: false}));
	println(describe({delivery: Pickup, paid: true}));
	println(describe(order));
	println(shippingLabel(order));
}
```

```text title="Output"
Awaiting payment
Ready for pickup
Send to 8 Oak Street
Courier: 8 Oak Street
```

[Example project](examples/enums-and-patterns/) · [Try in Playground](/playground/?sample=enums) · [Language support](../reference/LANGUAGE_SUPPORT.md)
