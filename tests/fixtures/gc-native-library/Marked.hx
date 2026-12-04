// Calls a native of gc_library_marked.hdll (tests/native/gc_native_library.c) between collections, for test-gc-young.sh.
@:hlNative("gc_library_marked", "next") extern function next(value:Int):Int;

class Marked {
	static function main():Void {
		var kept:Array<Array<Int>> = [];
		var total = 0;
		for (round in 0...200) {
			kept.push([for (i in 0...2000) next(i + round)]);
			if (kept.length > 20)
				kept.shift();
			total += kept[kept.length - 1][0];
		}
		Sys.println("calls checked " + total);
	}
}
