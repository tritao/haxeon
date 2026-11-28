// A case value is a constant, an enum constructor or null: an expression is rejected, as in Haxe.
class Main {
	static function main() {
		var k = 2;
		Sys.println(switch k {
			case 1 + 1: 1;
			case _: 0;
		});
	}
}
