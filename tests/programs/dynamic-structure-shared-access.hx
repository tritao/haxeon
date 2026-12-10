// Several functions read Dynamic records as the same structure, and as a record holding an array of it: the records are not the
// structure's own, so every access reads by name, through one accessor per structure field whichever function asks for it. A
// field the record lacks reads as its type's default, as in Haxe.
typedef Point = {x:Int, y:Int, ?label:String};
typedef Path = {points:Array<Point>};

class Reader {
	public static function point(value:Dynamic):Point
		return value;

	public static function sum(value:Dynamic):Int {
		var p:Point = value;
		return p.x + p.y;
	}

	public static function path(value:Dynamic):Path
		return value;
}

function main():Int {
	var record:Dynamic = {x: 3, y: 4, label: "a"};
	var first = Reader.point(record);
	var all = Reader.path({points: [{x: 1, y: 2}, {x: 5, y: 6}]}).points;
	first.y = 10;
	return first.x == 3 && first.label == "a" && Reader.sum(record) == 13 && record.y == 10 && all.length == 2
		&& all[1].y == 6 && all[0].label == null && Reader.sum({x: 1}) == 1 ? 42 : 1;
}
