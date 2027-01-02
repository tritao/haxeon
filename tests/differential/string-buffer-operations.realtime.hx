// StringBuf (Haxe) vs StringBuilder (Haxeon): empty output, ASCII/UTF-8 strings, Unicode code points and repeated reads.
import std.text.StringBuilder;

class Main {
	static function main():Void {
		var buf = new StringBuilder();
		println("[" + buf.toString() + "]");

		buf.append("hello");
		buf.append("");
		buf.append(" ");
		buf.appendChar(65);
		buf.appendChar(0x00E9);
		buf.appendChar(0x20AC);
		buf.appendChar(0x1F600);
		println(buf.toString());

		// Continuing to append after toString() keeps earlier text intact.
		for (i in 0...25) {
			buf.append("-");
			buf.append('$i');
		}
		var result = buf.toString();
		println(result);
		println(buf.toString() == result);
	}
}
