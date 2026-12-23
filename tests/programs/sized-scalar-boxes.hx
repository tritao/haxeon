// A sized integer boxed to Dynamic is a box of its own width, which compares, hashes, prints and converts as its value and
// answers a type test by lossless widening (ADR 0024 decision 5, step 6).

function main():Int {
	var big:UInt32 = 4000000000, small:Int8 = -5, short:Int16 = -300, byte:UInt8 = 250, word:UInt16 = 65000;
	var boxedBig:Dynamic = big,
		boxedSmall:Dynamic = small,
		boxedShort:Dynamic = short,
		boxedByte:Dynamic = byte,
		boxedWord:Dynamic = word;
	// Text.
	if ('${[boxedBig, boxedSmall, boxedShort, boxedByte, boxedWord]}' != "[4000000000,-5,-300,250,65000]")
		return 1;
	// Comparison and equality by value, against other number boxes.
	var zero:Dynamic = 0,
		wide:Dynamic = 4000000000.0,
		five:Dynamic = 5,
		smallFive:Int8 = 5,
		boxedSmallFive:Dynamic = smallFive;
	if (!(boxedBig > zero) || boxedBig != wide || boxedSmall >= zero || boxedSmallFive != five)
		return 2;
	if (Reflect.compare(boxedBig, wide) != 0 || Reflect.compare(boxedShort, boxedSmall) >= 0)
		return 3;
	// Arithmetic on a Dynamic operand takes the boxed value.
	var sum:Float = boxedBig + 1, difference:Float = boxedBig - boxedSmall;
	if (sum != 4000000001.0 || difference != 4000000005.0)
		return 9;
	// Round trips through Dynamic.
	var backBig:UInt32 = boxedBig, backSmall:Int8 = boxedSmall, backShort:Int16 = boxedShort;
	var asFloat:Float = boxedBig, asInt:Int = boxedShort;
	if (backBig != big || backSmall != small || backShort != short || asFloat != 4000000000.0 || asInt != -300)
		return 4;
	// A box is its own width and each type its type widens to without loss; an Int is no width of its own.
	if (!widthTestsHold(boxedBig, boxedSmall, boxedShort, boxedByte, boxedWord))
		return 14;
	if (Type.typeof(boxedSmall) != TInt || Type.typeof(boxedWord) != TInt)
		return 15;
	// A Float32 boxes at its width too: it is a Float32 and a Float, prints and compares as its value.
	var single:Float32 = 1.5, boxedSingle:Dynamic = single, half:Dynamic = 1.5, one:Dynamic = 1;
	if (!floatTestsHold(boxedSingle, half, one) || '$boxedSingle' != "1.5" || boxedSingle != half
		|| !(boxedSingle > one) || Type.typeof(boxedSingle) != TFloat)
		return 16;
	// A UInt64 boxes at its width: past the Int64 range it prints, compares and converts as its value, and it is no Int64.
	var huge:UInt64 = 0;
	huge -= 1;
	var boxedHuge:Dynamic = huge,
		ones:Dynamic = (-1:haxe.Int64),
		boxedHolder:Dynamic = new Holder(huge),
		hugeElements:Array<UInt64> = [huge],
		hugeView:Array<Dynamic> = cast hugeElements;
	var backHuge:UInt64 = boxedHuge, hugeNumber:Float = boxedHuge, hugeDifference:Float = boxedHuge - 1;
	if (!unsignedTestsHold(boxedHuge, boxedBig, boxedByte, boxedSmall, five) || '$boxedHuge' != "18446744073709551615"
		|| boxedHuge == ones || !(boxedHuge > ones) || !(boxedHuge > wide) || Reflect.compare(boxedHuge, ones) <= 0
		|| backHuge != huge || hugeNumber != 18446744073709551615.0 || hugeDifference != hugeNumber
		|| '${Reflect.field(boxedHolder, "value")}' != '$huge'
		|| '${hugeView[0]}' != '$huge' || '$hugeElements' != '[$huge]')
		return 17;
	// Type tests: a byte or a short is an Int and a Float; a UInt32 an Int64, not an Int.
	if (!(boxedSmall is Int) || !(boxedShort is Float) || !(boxedByte is Int) || !(boxedWord is Int))
		return 5;
	if (boxedBig is Int || !(boxedBig is haxe.Int64))
		return 6;
	// A Null of a sized number boxes the same way, or is null.
	var maybe:Null<UInt32> = 4000000001,
		boxedMaybe:Dynamic = maybe,
		maybeByte:Null<Int8> = -5,
		maybeWord:Null<UInt16> = 65000,
		maybeHuge:Null<UInt64> = huge,
		maybeSingle:Null<Float32> = 1.5,
		absent:Null<Int16> = null;
	var boxedMaybeByte:Dynamic = maybeByte,
		boxedMaybeWord:Dynamic = maybeWord,
		boxedMaybeHuge:Dynamic = maybeHuge,
		boxedMaybeSingle:Dynamic = maybeSingle,
		boxedAbsent:Dynamic = absent;
	if ('$boxedMaybe' != "4000000001" || !(boxedMaybe > zero) || !(boxedMaybe is UInt32)
		|| !widthTestsHold(boxedMaybe, boxedMaybeByte, boxedShort, boxedByte, boxedMaybeWord)
		|| boxedMaybeHuge != boxedHuge
		|| !unsignedTestsHold(boxedMaybeHuge, boxedMaybe, boxedByte, boxedMaybeByte, five)
		|| !floatTestsHold(boxedMaybeSingle, half, one) || boxedAbsent != null)
		return 7;
	// Elements of a sized array read through Dynamic.
	var bytes:Array<Int8> = [-1, 2], view:Array<Dynamic> = cast bytes;
	var element:Dynamic = view[0];
	if ('$element' != "-1" || element != (-1:Dynamic))
		return 8;
	// Every way to Dynamic boxes from the width: a cast, an anonymous object's field, an adapted function's result.
	var castBig:Dynamic = cast big, castMaybe:Dynamic = cast maybe, object:Dynamic = {x: big};
	var result:Int->UInt32 = unused -> big, adapted:Dynamic->Dynamic = cast result;
	if ('$castBig' != "4000000000" || '$castMaybe' != "4000000001" || '${object.x}' != "4000000000"
		|| '${adapted(0)}' != "4000000000")
		return 10;
	// A boxed byte stored through reflection stays an Int; a UInt32 no test has narrowed (`boxedBig` is an Int64 by now)
	// wraps read as a Null<Int>, as a cast to Int does.
	var target:Dynamic = {x: 1};
	Reflect.setField(target, "x", boxedSmall);
	var stored:Dynamic = Reflect.field(target, "x"), rawBig:Dynamic = big, wrapped:Null<Int> = rawBig;
	if (!(stored is Int) || stored != (-5:Dynamic) || wrapped != -294967296)
		return 11;
	// Bitwise operators take a boxed UInt32's low bits.
	var masked:Int = rawBig & 0xFFFF;
	if (masked != (4000000000 & 0xFFFF))
		return 12;
	// Every reader of a box reads its value: a typed read of a Dynamic object's field, and conversions to Int, Int64
	// and Float.
	var typedObject:{x:UInt32} = object, typedSmall:{x:Int} = target;
	var asInt:Int = boxedByte, asWide:haxe.Int64 = boxedBig, asNumber:Float = boxedSmall;
	if (typedObject.x != big || typedSmall.x != -5 || asInt != 250 || asWide != (4000000000:haxe.Int64)
		|| asNumber != -5.0)
		return 13;
	// A result called through Dynamic boxes at its width, as a direct call's value boxes, and keeps its sign.
	var smallResult:Dynamic = smallValue,
		byteResult:Dynamic = byteValue,
		shortResult:Dynamic = shortValue,
		wordResult:Dynamic = wordValue;
	var calledSmall:Dynamic = smallResult(),
		calledByte:Dynamic = byteResult(),
		calledShort:Dynamic = shortResult(),
		calledWord:Dynamic = wordResult();
	if (!widthTestsHold(boxedBig, calledSmall, calledShort, calledByte, calledWord)
		|| '${[calledSmall, calledByte, calledShort, calledWord]}' != "[-5,250,-300,65000]" || smallValue() != -5
		|| shortValue() + 1 != -299)
		return 14;
	return 42;
}

function smallValue():Int8
	return -5;

function byteValue():UInt8
	return 250;

function shortValue():Int16
	return -300;

function wordValue():UInt16
	return 65000;

/** The type tests of each width; the values are parameters, so a test's narrowing stays here. */
function widthTestsHold(big:Dynamic, small:Dynamic, short:Dynamic, byte:Dynamic, word:Dynamic):Bool {
	var five:Dynamic = 5;
	return (big is UInt32) && !(big is UInt16) && !(big is Float) && (small is Int8) && (small is Int16)
		&& !(small is UInt8) && (byte is UInt8) && (byte is Int16) && (byte is UInt32) && !(byte is Int8)
		&& (word is UInt16) && !(word is Int16) && !(five is Int16) && !(five is UInt32) && (five is haxe.Int64)
		&& (short is haxe.Int64);
}

/** The type tests of a Float32 box, beside a Float's and an Int's. */
function floatTestsHold(single:Dynamic, double:Dynamic, integer:Dynamic):Bool
	return (single is Float32) && (single is Float) && !(single is Int) && !(double is Float32)
		&& !(integer is Float32);

/** The type tests of a UInt64 box, beside narrower unsigned boxes and signed ones. */
function unsignedTestsHold(huge:Dynamic, big:Dynamic, byte:Dynamic, small:Dynamic, five:Dynamic):Bool
	return (huge is UInt64) && !(huge is haxe.Int64) && !(huge is Int) && !(huge is Float) && (big is UInt64)
		&& (byte is UInt64) && !(small is UInt64) && !(five is UInt64);

class Holder {
	public var value:UInt64;

	public function new(value:UInt64)
		this.value = value;
}
