// A class implementing an interface must provide every method declared by the interface.
interface Runnable {
	function run():Void;
	function stop():Void;
}

class Partial implements Runnable {
	public function new() {}

	public function run():Void {}
}

class Main {
	static function main():Void {
		new Partial();
	}
}
