function main():Int {
	var ascii = String.fromCharCode(65);
	var latin = String.fromCharCode(321);
	var latinStart = String.fromCharCode(256);
	return ascii == "A" && ascii.byteLength() == 1 && ascii.utf8Bytes().codePointAt(0) == 65 && latin == "Ł"
		&& latin.byteLength() == 2
		&& latin.utf8Bytes().codePointAt(0) == 321 && latinStart == "Ā" && latinStart.byteLength() == 2
		&& latinStart.utf8Bytes().codePointAt(0) == 256 ? 42 : 0;
}
