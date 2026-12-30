function main():Int {
	var value = "bananabanana";
	if (value.utf8Bytes().lastIndexOf("ana") != 9 || value.utf8Bytes().take(10).utf8Bytes().lastIndexOf("ana") != 7
		|| value.utf8Bytes().take(8).utf8Bytes().lastIndexOf("ana") != 3)
		return 1;
	if (value.utf8Bytes().lastIndexOf("x") != -1 || value.utf8Bytes().lastIndexOf("") != value.byteLength())
		return 2;
	if ("".utf8Bytes().lastIndexOf("") != 0)
		return 3;
	if ("Hello, Wasm GC!".toLowerCase() != "hello, wasm gc!")
		return 4;
	if ("Hello, Wasm GC!".toUpperCase() != "HELLO, WASM GC!")
		return 5;
	return 42;
}
