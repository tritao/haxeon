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
	// Type tests: a byte or a short is an Int and a Float; a UInt32 an Int64, not an Int.
	if (!(boxedSmall is Int) || !(boxedShort is Float) || !(boxedByte is Int) || !(boxedWord is Int))
		return 5;
	if (boxedBig is Int || !(boxedBig is haxe.Int64))
		return 6;
	// A nullable UInt32 boxes the same way.
	var maybe:Null<UInt32> = 4000000001, boxedMaybe:Dynamic = maybe;
	if ('$boxedMaybe' != "4000000001" || !(boxedMaybe > zero))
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
	// A boxed byte stored through reflection stays an Int; a UInt32 read as a Null<Int> wraps, as a cast to Int does.
	var target:Dynamic = {x: 1};
	Reflect.setField(target, "x", boxedSmall);
	var stored:Dynamic = Reflect.field(target, "x"), wrapped:Null<Int> = boxedBig;
	if (!(stored is Int) || stored != (-5:Dynamic) || wrapped != -294967296)
		return 11;
	// Bitwise operators take a boxed UInt32's low bits.
	var masked:Int = boxedBig & 0xFFFF;
	if (masked != (4000000000 & 0xFFFF))
		return 12;
	// Every reader of a box reads its value: a typed read of a Dynamic object's field, and conversions to Int, Int64
	// and Float.
	var typedObject:{x:UInt32} = object, typedSmall:{x:Int} = target;
	var asInt:Int = boxedByte, asWide:haxe.Int64 = boxedBig, asNumber:Float = boxedSmall;
	if (typedObject.x != big || typedSmall.x != -5 || asInt != 250 || asWide != (4000000000:haxe.Int64)
		|| asNumber != -5.0)
		return 13;
	return 42;
}

/** The type tests of each width; the values are parameters, so a test's narrowing stays here. */
function widthTestsHold(big:Dynamic, small:Dynamic, short:Dynamic, byte:Dynamic, word:Dynamic):Bool {
	var five:Dynamic = 5;
	return (big is UInt32) && !(big is UInt16) && !(big is Float) && (small is Int8) && (small is Int16)
		&& !(small is UInt8) && (byte is UInt8) && (byte is Int16) && (byte is UInt32) && !(byte is Int8)
		&& (word is UInt16) && !(word is Int16) && !(five is Int16) && !(five is UInt32) && (five is haxe.Int64)
		&& (short is haxe.Int64);
}
