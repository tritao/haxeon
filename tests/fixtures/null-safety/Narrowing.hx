@:nullSafety(MODE)
class Main {
	var f:Null<String>;
	function new() {}
	function sideEffect() f = null;
	function narrowing() {
		if (f != null) {
			sideEffect();
			trace(f.byteLength());
		}
		if (f == null) return;
		trace(f.byteLength());
	}
	static function main() {
		var o:Dynamic = new Main();
		var m:Main = o;
		var c = 0;
		var arr = ["a"];
		var s:String = arr[10];
		trace(s.byteLength());
		var k:Main = cast o;
	}
}
