import std.collections.ByteColumn;
import std.collections.IntColumn;

// std.collections.IntColumn and ByteColumn: growable pointer-free 32-bit int and unsigned 8-bit byte columns.
function main():Int {
	var intResult = testIntColumn();
	if (intResult != 0)
		return intResult;
	var byteResult = testByteColumn();
	if (byteResult != 0)
		return byteResult;
	return 42;
}

function throws(action:Void->Void):Bool {
	try
		action()
	catch (_:Exception)
		return true;
	return false;
}

function testIntColumn():Int {
	var col = new IntColumn();
	if (col.length != 0)
		return 1;
	if (!throws(() -> col[0]) || !throws(() -> col[-1]))
		return 2;
	if (!throws(() -> col[-1] = 5) || !throws(() -> col.resize(-1)))
		return 3;

	col.reserve(16);
	if (col.length != 0)
		return 4;

	for (i in 0...10) {
		var len = col.push(i * 10 - 50);
		if (len != i + 1)
			return 5;
	}
	if (col.length != 10 || col[0] != -50 || col[9] != 40)
		return 6;

	// Writing past the end lengthens and zero-fills the gap.
	col[14] = 999;
	if (col.length != 15 || col[10] != 0 || col[13] != 0 || col[14] != 999)
		return 7;

	// Resize grow (zero-filled) and truncate.
	col.resize(18);
	if (col.length != 18 || col[15] != 0 || col[17] != 0)
		return 8;
	col.truncate(100);
	if (col.length != 18)
		return 9;
	col.truncate(5);
	if (col.length != 5 || col[4] != -10 || !throws(() -> col[5]))
		return 10;

	// Copy is independent; assign replaces contents; appendFrom appends in bulk.
	var copy = col.copy();
	copy[0] = 12345;
	if (col[0] != -50 || copy[0] != 12345)
		return 11;

	var other = IntColumn.of([100, 200, 300]);
	col.appendFrom(other);
	if (col.length != 8 || col[5] != 100 || col[6] != 200 || col[7] != 300)
		return 12;

	// Self-append and self-assign.
	other.appendFrom(other);
	if (other.length != 6 || other[0] != 100 || other[3] != 100 || other[5] != 300)
		return 13;
	other.assign(other);
	if (other.length != 6 || other[5] != 300)
		return 14;

	copy.assign(other);
	if (copy.length != 6 || copy[0] != 100 || copy[5] != 300)
		return 15;

	// Iterator.
	var iterated = [for (v in copy) v];
	if (iterated.join(",") != "100,200,300,100,200,300")
		return 16;

	// Release empties and column remains usable.
	copy.release();
	if (copy.length != 0 || !throws(() -> copy[0]))
		return 17;
	for (i in 0...1500)
		copy.push(i * 7);
	if (copy.length != 1500 || copy[0] != 0 || copy[1499] != 1499 * 7)
		return 18;
	copy.release();
	return 0;
}

function testByteColumn():Int {
	var col = new ByteColumn();
	if (col.length != 0)
		return 21;
	if (!throws(() -> col[0]) || !throws(() -> col[-1]))
		return 22;
	if (!throws(() -> col[-1] = 1) || !throws(() -> col.resize(-1)))
		return 23;

	col.reserve(16);
	col.push(0);
	col.push(127);
	col.push(128);
	col.push(255);
	col.push(256);
	col.push(-1);
	if (col.length != 6 || col[0] != 0 || col[1] != 127 || col[2] != 128 || col[3] != 255 || col[4] != 0
		|| col[5] != 255)
		return 24;

	// Writing past the end lengthens and zero-fills.
	col[9] = 0xAB;
	if (col.length != 10 || col[6] != 0 || col[8] != 0 || col[9] != 0xAB)
		return 25;

	col.resize(12);
	if (col.length != 12 || col[10] != 0 || col[11] != 0)
		return 26;
	col.truncate(50);
	if (col.length != 12)
		return 27;
	col.truncate(4);
	if (col.length != 4 || col[3] != 255 || !throws(() -> col[4]))
		return 28;

	// Copy, assign, appendFrom, self-append.
	var copy = col.copy();
	copy[0] = 42;
	if (col[0] != 0 || copy[0] != 42)
		return 29;

	var other = ByteColumn.of([10, 20, 250]);
	col.appendFrom(other);
	if (col.length != 7 || col[4] != 10 || col[5] != 20 || col[6] != 250)
		return 30;

	other.appendFrom(other);
	if (other.length != 6 || other[0] != 10 || other[3] != 10 || other[5] != 250)
		return 31;
	other.assign(other);
	copy.assign(other);
	if (copy.length != 6 || copy[5] != 250)
		return 32;

	var iterated = [for (v in copy) v];
	if (iterated.join(",") != "10,20,250,10,20,250")
		return 33;

	// Release and large growth.
	copy.release();
	if (copy.length != 0 || !throws(() -> copy[0]))
		return 34;
	for (i in 0...1500)
		copy.push(i & 0xFF);
	if (copy.length != 1500 || copy[0] != 0 || copy[255] != 255 || copy[1499] != (1499 & 0xFF))
		return 35;
	copy.release();
	return 0;
}
