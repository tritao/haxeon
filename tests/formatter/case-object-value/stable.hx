class CaseObjectValue {
	static function path(kind:Int, name:String):Null<{key:String, field:Null<String>}> {
		return switch kind {
			case 0: {key: name, field: null};
			case 1:
				var last = name;
				{key: "cap:" + last, field: null};
			case 2:
				var last = name;
				{
					key: "local:" + last,
					field: last
				};
			case 3:
				if (name == "")
					return null;
				{"key": name, "field": name};
			default:
				{
					trace(name);
					null;
				}
		};
	}
}
