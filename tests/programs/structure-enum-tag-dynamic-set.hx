enum Color {
	Red;
	Green;
	Blue;
}

typedef Holder = {
	var value:Dynamic;
}

class Main {
	static function write(holder:Holder, color:Color):Void {
		holder.value = color;
	}

	static function main():Int {
		var holder:Holder = {value: null};
		write(holder, Green);
		var read:Color = holder.value;
		return switch read {
			case Green: 42;
			default: 1;
		};
	}
}
