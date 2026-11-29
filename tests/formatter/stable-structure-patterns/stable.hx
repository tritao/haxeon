class A {
	function f(option:Null<{label:String}>, shape:Shape) {
		var v = switch option {
			case {label: "x"}: 1;
			case {label: label} if (label.length > 3): 2;
			case p = {label: _}: 3;
			case null: 0;
		};
		switch [option, 1] {
			case [{label: label}, n]:
				use(label, n);
			default:
		}
		return switch shape {
			case Named({name: "big", size: size}): size;
			case Group([{name: first}, {size: size}], _) | Pair({name: first}, {size: size}): size;
			default: -1;
		};
	}
}
