// A sized scalar is an enum payload: it is matched, compared and printed as its value, and a payload read by reflection
// boxes the value its bits hold (ADR 0024).

enum Sample {
	Byte(value:Int8);
	Unsigned(value:UInt8, word:UInt16);
	Short(value:Int16);
	Word(value:UInt32);
	Wide(value:UInt64);
	Single(value:Float32);
	Maybe(value:Null<UInt32>);
}

// A small enum the compiler may keep as an inline value.
enum Small {
	A(value:UInt8);
	B(value:UInt32, offset:Int16);
	C;
}

// One case, kept inline: its payload is held in its compute type.
enum Lone {
	Only(value:Int8);
}

function pick(index:Int):Small
	return index == 0 ? A(200) : index == 1 ? B(4000000001, -3) : C;

function score(small:Small):Int64
	return switch small {
		case A(value): value;
		case B(value, offset): (value:Int64) + offset;
		case C: 0;
	};

function describe(sample:Sample):String
	return switch sample {
		case Byte(value): 'byte $value';
		case Unsigned(value, word): 'unsigned $value $word';
		case Short(value) if (value < 0): 'negative short $value';
		case Short(value): 'short $value';
		case Word(value): 'word ${value + 1}';
		case Wide(value): 'wide $value';
		case Single(value): 'single ${value * 2}';
		case Maybe(value): 'maybe $value';
	};

function main():Int {
	var big:UInt32 = 4000000003, wide:UInt64 = 4000000003;
	wide = wide * wide;
	var samples = [
		Byte(-5), Unsigned(250, 65000), Short(-300), Short(300), Word(big), Wide(wide), Single(1.5), Maybe(null),
		Maybe(big)
	];
	if ([for (sample in samples) describe(sample)].join("|")
		!= "byte -5|unsigned 250 65000|negative short -300|short 300|word 4000000004|wide 16000000024000000009|single 3|maybe null|maybe 4000000003")
		return 1;
	if ('${Word(big)} ${Wide(wide)} ${Byte(-5)} ${Unsigned(250, 65000)}'
		!= "Word(4000000003) Wide(16000000024000000009) Byte(-5) Unsigned(250,65000)")
		return 2;
	var parameters = runtime.EnumOf.enumParameters(Word(big));
	if (!(parameters[0] is UInt32) || parameters[0] is Int || '${parameters[0]}' != "4000000003")
		return 3;
	if (!runtime.EnumOf.enumEq(Word(big), Word(big)) || runtime.EnumOf.enumEq(Word(big), Word(3))
		|| !runtime.EnumOf.enumEq(Wide(wide), Wide(wide)))
		return 4;
	var make:Int16->Sample = Short;
	if (describe(make(-7)) != "negative short -7")
		return 5;
	var total:Int64 = 0;
	for (index in 0...3)
		total += score(pick(index));
	var kept = [pick(0), pick(1)];
	if (total != 4000000198 || '${kept[1]}' != "B(4000000001,-3)" || !runtime.EnumOf.enumEq(pick(1), pick(1)))
		return 6;
	var lone = Only(-5);
	var loneValue = switch lone {
		case Only(value): value;
	};
	if (loneValue != -5 || '${runtime.EnumOf.enumParameters(lone)[0]}' != "-5")
		return 7;
	return 42;
}
