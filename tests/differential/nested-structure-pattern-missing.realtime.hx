// A structure below a constructor that can fail leaves the constructor uncovered.
enum Shape {
	Named(item:{name:String, size:Int});
	Empty;
}

class Main {
	static function main() {
		var s = Named({name: "a", size: 1});
		var r = switch s {
			case Named({name: "big"}): 1;
			case Empty: 0;
		}
		Sys.println(r);
	}
}
