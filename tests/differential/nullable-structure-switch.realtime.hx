// A structure pattern never matches null: a null subject reaches the first case that matches null, else the default, as in Haxe.
class Main {
	static function described(option:Null<{label:String}>):String
		return switch option {
			case {label: "x"}: "x";
			case {label: label} if (label.byteLength() > 3): "long " + label;
			case other: other == null ? "null" : "other " + other.label;
		}

	static function defaulted(option:Null<{label:String}>):String {
		var result = "";
		switch option {
			case {label: label}: result = label;
			default:
				result = "default";
		}
		return result;
	}

	static function main() {
		println(described({label: "x"}));
		println(described({label: "wide"}));
		println(described({label: "y"}));
		println(described(null));
		println(defaulted({label: "z"}));
		println(defaulted(null));
	}
}
