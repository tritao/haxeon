// Accessing a private field from outside its declaring class is reported with Haxe's message and location.
class Vault {
	var secret:Int = 42;

	public function new() {}
}

class Main {
	static function main():Void {
		var v = new Vault();
		var n = v.secret;
	}
}
