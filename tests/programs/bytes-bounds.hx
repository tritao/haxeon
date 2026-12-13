// Bytes outside its range, on every target: readers, writers, `sub` and `getString` throw, catchable, without changing the
// bytes.
import haxe.io.Bytes;

function rejects(action:() -> Void):Bool {
	try {
		action();
		return false;
	} catch (error:haxe.Exception) {
		return error.message == "the position or range is outside the bytes";
	}
}

function main():Int {
	var bytes = Bytes.alloc(8);
	for (index in 0...8)
		bytes.set(index, index + 1);
	// Every read, at a negative position, one past its last whole value, and where `pos + width` overflows.
	var outside = [-1, -8, -0x7FFFFFFF - 1, 0x7FFFFFFF, 0x7FFFFFFE, 0x7FFFFFFC, 0x7FFFFFF9];
	for (pos in outside)
		if (!rejects(() -> _ = bytes.get(pos)) || !rejects(() -> _ = bytes.getUInt16(pos))
			|| !rejects(() -> _ = bytes.getInt32(pos)) || !rejects(() -> _ = bytes.getInt64(pos))
			|| !rejects(() -> _ = bytes.getFloat(pos)) || !rejects(() -> _ = bytes.getDouble(pos)))
			return 1;
	if (!rejects(() -> _ = bytes.get(8)) || !rejects(() -> _ = bytes.getUInt16(7))
		|| !rejects(() -> _ = bytes.getInt32(5))
		|| !rejects(() -> _ = bytes.getInt64(1)) || !rejects(() -> _ = bytes.getFloat(5))
		|| !rejects(() -> _ = bytes.getDouble(1)))
		return 2;
	if (bytes.get(7) != 8 || bytes.getUInt16(6) != 0x0807 || bytes.getInt32(4) != 0x08070605
		|| bytes.getInt64(0).high != 0x08070605 || bytes.getInt64(0).low != 0x04030201
		|| !(bytes.getFloat(4) > 0) || !(bytes.getDouble(0) > 0))
		return 3;
	if (!rejects(() -> bytes.set(-1, 0)) || !rejects(() -> bytes.set(8, 0)) || !rejects(() -> bytes.setInt32(5, 0))
		|| !rejects(() -> bytes.setFloat(5, 0)) || !rejects(() -> bytes.setDouble(1, 0)))
		return 4;
	if (!rejects(() -> bytes.blit(4, bytes, 0, 5)) || !rejects(() -> bytes.blit(0, bytes, 4, 5))
		|| !rejects(() -> bytes.blit(0, bytes, 0, -1)) || !rejects(() -> bytes.blit(-1, bytes, 0, 1))
		|| !rejects(() -> bytes.blit(1, bytes, 0, 0x7FFFFFFF)))
		return 5;
	if (!rejects(() -> bytes.sub(4, 5)) || !rejects(() -> bytes.sub(-1, 2)) || !rejects(() -> bytes.sub(0, -1))
		|| !rejects(() -> bytes.getString(4, 5)) || !rejects(() -> bytes.getString(0, -1)))
		return 6;
	for (index in 0...8)
		if (bytes.get(index) != index + 1)
			return 7;
	bytes.set(0, 0x141);
	bytes.blit(8, bytes, 0, 0);
	if (bytes.get(0) != 0x41 || bytes.sub(8, 0).length != 0 || bytes.getString(0, 1) != "A")
		return 8;
	return 42;
}
