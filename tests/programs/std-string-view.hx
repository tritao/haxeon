import std.bytes.Bytes;
import std.bytes.BytesView;
import std.memory.Arena;
import std.text.StringView;
#if !wasm
import std.memory.Collector;
#end

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** The whole of `bytes` as text. */
@:noGc function whole(bytes:Bytes):StringView
	return StringView.ofUtf8(BytesView.of(bytes, 0, bytes.length));

/** Parts, trimming and comparing, with characters of two to four bytes among the text. */
function views():Int {
	var bytes = Bytes.ofString(" \t\n h\u{e9}llo w\u{f6}rld \u{1f600} \r\x0b\x0c"), text = whole(bytes);
	if (text.byteLength() != bytes.length || text.isEmpty() || text.byteAt(0) != " ".code)
		return 1;
	if (text.trim().toString() != "h\u{e9}llo w\u{f6}rld \u{1f600}")
		return 2;
	if (!text.trimLeft().startsWithLiteral("h\u{e9}") || !text.trimLeft().endsWithLiteral("\x0c")
		|| !text.trimRight().startsWithLiteral(" \t") || !text.trimRight().endsWithLiteral("\u{1f600}"))
		return 3;
	var trimmed = text.trim();
	if (!trimmed.equalsLiteral("h\u{e9}llo w\u{f6}rld \u{1f600}") || trimmed.equalsLiteral("h\u{e9}llo")
		|| trimmed.equalsLiteral("H\u{e9}llo w\u{f6}rld \u{1f600}"))
		return 4;
	var space = trimmed.indexOfByte(" ".code), word = trimmed.slice(0, space);
	if (space != 6 || !word.equalsLiteral("h\u{e9}llo") || trimmed.indexOfByte("z".code) != -1)
		return 5;
	if (!trimmed.startsWith(word) || word.startsWith(trimmed) || trimmed.endsWith(word)
		|| !trimmed.endsWith(trimmed.slice(space, trimmed.byteLength() - space)) || !word.equals(trimmed.slice(0, 6))
		|| word.equals(trimmed.slice(1, 6)))
		return 6;
	var blank = whole(Bytes.ofString(" \t ")), none = blank.trim();
	if (!none.isEmpty() || !blank.trimLeft().isEmpty() || !blank.trimRight().isEmpty() || !none.equalsLiteral("")
		|| !trimmed.startsWith(none) || !trimmed.endsWith(none) || none.indexOfByte(0) != -1 || none.toString() != ""
		|| !none.trim().isEmpty())
		return 7;
	if (!throws(() -> word.byteAt(6)) || !throws(() -> word.byteAt(-1)) || !throws(() -> word.slice(2, 5))
		|| !throws(() -> word.slice(-1, 2)))
		return 8;
	return 0;
}

/** `text` read as an Int, whatever lies around it in memory. */
function int(text:String):Int
	return whole(Bytes.ofString('9${text}9')).slice(1, text.byteLength()).parseInt(-77);

function float(text:String):Float
	return whole(Bytes.ofString('9${text}9')).slice(1, text.byteLength()).parseFloat();

/** Numbers read as `Int.parse` and `Float.parse` read them. */
function numbers():Int {
	for (text in [
		"0", "-0", "+7", "42", "007", "2147483647", "-2147483648", "2147483648", "-2147483649", "21474836470",
		"-21474836480", "99999999999999999999", "", "-", "+", " 1", "1 ", "1.5", "0x10", "--1", "1-", "\u{663}"
	]) {
		var read = switch Int.parse(text) {
			case Ok(value): value;
			case Err(_): -77;
		};
		if (int(text) != read)
			return 11;
	}
	var long = "1" + [for (_ in 0...300) "0"].join("");
	for (text in [
		"0", "-0", "1", "+2.5", "-2.5", ".5", "2.", "1e3", "1E-3", "1e+3", "0.1", "3.141592653589793", "1e308",
		"1.7976931348623157e308", "1e309", "-1e309", "4.9e-324", "2.4703282292062327e-324", "2.4703282292062328e-324",
		"1e-400", "0e999999999", "123456789012345678901234567890",
		"0.000000000000000000000000000012345678901234567890123",
		// Halfway between two doubles, and just off it, past the 19th digit.
		"9007199254740993", "9007199254740993.0", "9007199254740993.00000000000000000001",
		"9007199254740992.99999999999999999999", "9007199254740995.00000000000000000000",
		"1.00000000000000011102230246251565404",
		"1.00000000000000011102230246251565405", "1.00000000000000011102230246251565403", '${long}', '${long}.5',
		'0.${long}1',
		'-${long}e-300', "inf", "-Inf", "+infinity", "nan", "NAN", "", "-", ".", "e5", "1e", "1e+", "1.5x", " 1", "1 ",
		"infin",
		"1..2", "0x1p3", "1,5"
	]) {
		var expected = switch Float.parse(text) {
			case Ok(value): value;
			case Err(_): Float.NaN;
		};
		var read = float(text);
		if (read != expected && !(read != read && expected != expected) || 1 / read != 1 / expected && read == 0)
			return 12;
	}
	return 0;
}

/** Reads the lines of `name: value` in `text` into sums, as a parser of headers would. */
@:noGc function parse(text:StringView, arena:Arena):Float {
	var total = 0.0, at = 0, lengths = arena.list<Int>(2);
	while (at < text.byteLength()) {
		var rest = text.slice(at, text.byteLength() - at), end = rest.indexOfByte("\n".code);
		var line = rest.slice(0, end < 0 ? rest.byteLength() : end);
		at += line.byteLength() + 1;
		var colon = line.indexOfByte(":".code);
		if (colon < 0)
			continue;
		var name = line.slice(0, colon).trim(), value = line.slice(colon + 1, line.byteLength() - colon - 1).trim();
		lengths.push(name.byteLength());
		if (name.equalsLiteral("count"))
			total += value.parseInt(0);
		else if (name.startsWithLiteral("x-") && !name.endsWithLiteral("-off"))
			total += value.parseFloat();
		else if (value.equals(name))
			total += 1000;
	}
	for (index in 0...lengths.length)
		total += lengths.get(index);
	return total;
}

/** An island over a text of any memory makes no object and takes no byte from the collector. */
function island():Int {
	var source =
		Bytes.ofString("count: 12\nx-rate:  2.5 \nsame:same\n\nnone\nx-far: 1.00000000000000011102230246251565405\nx-late-off: 9"),
		total = 0.0;
	scoped var arena = Arena(1 << 16);
	var copy = arena.allocBytes(source.length);
	copy.setBytes(0, source.view());
	#if !wasm
	var objects = Collector.allocations(), bytes = Collector.allocatedBytes();
	#end
	for (_ in 0...1000) {
		var mark = arena.save();
		total += parse(whole(source), arena) + parse(StringView.ofUtf8(copy.asView()), arena);
		arena.restore(mark);
	}
	#if !wasm
	var madeBytes = Collector.allocatedBytes() - bytes, madeObjects = Collector.allocations() - objects;
	println('$madeObjects objects, $madeBytes bytes');
	if (madeObjects != 0 || madeBytes != 0)
		return 21;
	#end
	// 12 + 2.5 + 1000 + 1.0000000000000002, and the names' 5 + 6 + 4 + 5 + 10 bytes.
	return (total / 2000 - 1045.5).abs() < 1e-6 ? 0 : 22;
}

function main():Int {
	var failed = views();
	if (failed == 0)
		failed = numbers();
	if (failed == 0)
		failed = island();
	return failed == 0 ? 42 : failed;
}
