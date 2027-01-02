// StringBuf (Haxe) vs StringBuilder (Haxeon): empty output, ASCII/UTF-8 strings, Unicode code points and repeated reads.
class Main {
	static function main():Void {
		var buf = new StringBuf();
		Sys.println("[" + buf.toString() + "]");

		buf.add("hello");
		buf.add("");
		buf.add(" ");
		buf.addChar(65);
		buf.addChar(0x00E9);
		buf.addChar(0x20AC);
		buf.addChar(0x1F600);
		Sys.println(buf.toString());

		// Continuing to append after toString() keeps earlier text intact.
		for (i in 0...25) {
			buf.add("-");
			buf.add(Std.string(i));
		}
		var result = buf.toString();
		Sys.println(result);
		Sys.println(buf.toString() == result);
	}
}
