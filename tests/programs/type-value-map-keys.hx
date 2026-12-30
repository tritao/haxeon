// Type values as keys (TypeValue<Dynamic>, Class<T>): equal when they are one declaration, hashed alike, and found in a Map and
// a HashMap, so a map from types to values needs no strings for keys.
import std.Hashing;
import std.collections.HashMap;

class Audio {
	public final volume:Int;

	public function new(volume:Int)
		this.volume = volume;
}

class Physics {
	public function new() {}
}

class Box<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;
}

interface Shape {}

enum Color {
	Red;
	Green(level:Int);
}

struct Point {
	public final x:Int;
}

// A type value conforms where a key's parts must.
struct Slot implements Hashable {
	public final index:Int;
	public final type:TypeValue<Dynamic>;
}

class Extensions {
	final values = new Map<TypeValue<Dynamic>, Dynamic>();

	public function new() {}

	public function set<T>(type:Class<T>, value:T):Void
		values.set(type, value);

	public function get<T>(type:Class<T>):Null<T>
		return type.downcast(values.get(type));
}

function hashOf(type:TypeValue<Dynamic>):Int
	return Hashing.hash(type);

function same<T:Equatable>(left:T, right:T):Bool
	return left == right;

function classOf(value:Dynamic):Null<Class<Dynamic>>
	return cast runtime.ClassOf.classOf(value);

function main():Int {
	final audio:TypeValue<Dynamic> = Audio,
		again:TypeValue<Dynamic> = Audio,
		physics:TypeValue<Dynamic> = Physics,
		integer:TypeValue<Dynamic> = Int;
	if (audio != again || audio == physics || audio == integer || !same(audio, again) || same(audio, physics))
		return 1;
	if (hashOf(Audio) != hashOf(Audio) || hashOf(Box) != hashOf(Box) || hashOf(Int) != hashOf(Int))
		return 2;

	final types:Array<TypeValue<Dynamic>> = [Audio, Physics, Box, Shape, Color, Point, Int, Float, Bool, String];
	final names = new Map<TypeValue<Dynamic>, String>(), numbers = new HashMap<TypeValue<Dynamic>, Int>();
	for (index => type in types) {
		if (names.exists(type) || numbers.exists(type))
			return 3;
		names.set(type, type.name);
		numbers.set(type, index);
	}
	if (names.size() != types.length || numbers.size() != types.length)
		return 4;
	for (index => type in types)
		if (names.get(type) != type.name || numbers.get(type) != index)
			return 5;
	if (names.get(Audio) != "Audio" || names.get(Box) != "Box" || names.get(Shape) != "Shape"
		|| names.get(Color) != "Color"
		|| names.get(Point) != "Point" || names.get(Int) != "Int" || names.get(Extensions) != null)
		return 6;

	// Every Box<T> has the one descriptor of Box.
	final made:Dynamic = new Box("text"), held = classOf(made);
	if (held == null || names.get(held) != "Box")
		return 7;

	numbers.set(Audio, 100);
	if (numbers.size() != types.length || numbers.get(Audio) != 100)
		return 8;
	if (!names.remove(Audio) || names.exists(Audio) || !names.exists(Physics))
		return 9;

	final slots:Map<Slot, String> = [new Slot(1, Audio) => "audio"];
	if (slots.get(new Slot(1, Audio)) != "audio" || slots.exists(new Slot(1, Physics))
		|| slots.exists(new Slot(2, Audio)))
		return 10;

	final extensions = new Extensions();
	extensions.set(Audio, new Audio(7));
	if (extensions.get(Audio)?.volume != 7 || extensions.get(Physics) != null)
		return 11;
	return 42;
}
