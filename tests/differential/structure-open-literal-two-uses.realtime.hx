// An open literal meeting two structures with different optional fields gains both, whatever their order, and a narrower use
// does not close it (docs/design/STRUCTURE_VALUES.md): the narrower use is a view of the literal's object (slice 4).
class Main {
	static function useA(value:{name:String, ?x:Int}):String
		return value.name + ":" + value.x;

	static function useB(value:{name:String, ?y:String}):String
		return value.name + ":" + value.y;

	static function useN(value:{name:String}):String
		return value.name;

	static function main():Void {
		var c = {name: "c"};
		Sys.println(useA(c));
		Sys.println(useB(c));
		var e = {name: "e"};
		Sys.println(useN(e));
		Sys.println(useA(e));
	}
}
