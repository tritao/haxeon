import RustDemo;
import RustDemo.Vec2;
import std.bytes.Bytes;

function main() {
	println('add(19, 23) = ${RustDemo.add(19, 23)}');

	var a = Vec2();
	a.x = 3.0;
	a.y = 4.0;
	var b = Vec2();
	b.x = 2.0;
	b.y = -1.0;
	println('dot((3, 4), (2, -1)) = ${RustDemo.dot(a, b)}');

	var payload = Bytes.ofString("hello from haxeon");
	var hash = RustDemo.fnv1a(payload);
	println('fnv1a("hello from haxeon") = $hash');
}
