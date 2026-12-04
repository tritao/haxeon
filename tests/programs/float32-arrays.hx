// An Array<Float32> holds four-byte floats: a value stored in one rounds to Float32, and every array operation keeps it
// (ADR 0024).

class Mesh {
	public final vertices:Array<Float32> = [];

	public function new() {}

	public function add(x:Float32, y:Float32):Int {
		vertices.push(x);
		return vertices.push(y);
	}
}

function total(values:Array<Float32>):Float32 {
	var sum:Float32 = 0;
	for (value in values)
		sum += value;
	return sum;
}

function main():Int {
	var values:Array<Float32> = [1.5, 2.25];
	// 16777217 is not a Float32: the element rounds to 16777216, and the Float32 sum rounds too.
	values.push(16777217);
	if (values.length != 3 || values[2] != 16777216 || total(values) != 16777220)
		return 1;
	var wide:Float = 0.1;
	values[0] = cast wide;
	var read:Float = values[0];
	if (read == 0.1 || read != (0.1:Float32))
		return 2;
	values.unshift(-1);
	values.insert(1, 4);
	if (values.length != 5 || values[0] != -1 || values[1] != 4 || values.indexOf(2.25) != 3)
		return 3;
	if (values.pop() != 16777216 || values.shift() != -1 || values.length != 3)
		return 4;
	if (!values.remove(4) || values.remove(4) || values.length != 2)
		return 5;
	var copy = values.copy();
	copy.reverse();
	var joined = copy.concat([8, 16]);
	if (copy[0] != 2.25 || joined.length != 4 || joined[3] != 16)
		return 6;
	var middle = joined.slice(1, 3);
	var removed = joined.splice(0, 2);
	if (middle.length != 2 || middle[1] != 8 || removed[1] != (0.1:Float32) || joined[0] != 8)
		return 7;
	joined.resize(4);
	if (joined.length != 4 || joined[3] != 0)
		return 8;
	var mesh = new Mesh();
	mesh.add(0.5, 0.25);
	if (mesh.add(1, 2) != 4 || total(mesh.vertices) != 3.75)
		return 9;
	// Text, Dynamic and Array<Dynamic> see each element as the Float that holds it, as a Float32 value boxes.
	var small:Array<Float32> = [2.5, 0.1, 1];
	var any:Dynamic = small;
	var view:Array<Dynamic> = cast small;
	if ('$small' != "[2.5,0.10000000149011612,1]" || any[1] != (0.1:Float32) || view[0] != 2.5)
		return 10;
	view[2] = 0.75;
	small.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
	if (small[0] != (0.1:Float32) || small[1] != 0.75 || small.map(v -> v * 2)[2] != 5
		|| small.filter(v -> v > 0.5).length != 2 || !small.contains(2.5))
		return 11;
	return 42;
}
