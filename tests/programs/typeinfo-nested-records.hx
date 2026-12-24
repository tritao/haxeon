import std.bytes.Bytes;
import std.collections.ReadonlyArray;
import std.crypto.Sha256;
import std.text.StringBuilder;

// A descriptor describes the records inside a record again at each of their uses, and a program makes it from a table that has each
// once. Its hash was taken of the whole descriptor when the program was compiled, so digesting the value the program holds shows
// that each part came back as it was described: records used twice, inside different ones, and coming back to the record they are
// in. The exit code is the first check that failed.
struct Leaf {
	public final count:Int = 3;
	public final name:String = "leaf";
	public final enabled:Bool = true;
}

@:annotation struct Shown {
	public final label:String;
	public final order:Int;
}

struct Node {
	public final leaf:Leaf;
	@:Shown("Children", 2) public final children:Map<String, Node>;
	public final links:Map<String, Link>;
}

struct Link {
	public final sources:Map<String, Node>;
	public final targets:Map<String, Leaf>;
	public final back:Map<String, Tree>;
}

struct Pair<T> {
	public final first:T;
	public final second:T;
}

struct Tree {
	public final roots:Array<Node>;
	public final links:Array<Link>;
	public final leaves:Pair<Leaf>;
	public final visit:Leaf->Null<Leaf>;
	public final spare:Null<Leaf>;
}

struct Empty {}

interface Named {}

interface Counted<T> {}

/** Constants and texts the table has to keep apart from its own marks, and numbers it has to keep exact. */
@:Shown("a|b\\c\nd", -7) struct Constants implements Named implements Counted<Int> {
	public final empty:String = "";
	public final marks:String = "|\\p\n\\n|é漢😀\t";
	public final least:Int = -2147483648;
	public final tenth:Float = 0.1;
	public final small:Float = -1.5e-300;
	public final nothing:Null<Leaf> = null;
	public final off:Bool = false;
	@:Shown("", 2147483647) public final last:Int;
	public var spare:Array<Null<Pair<Leaf>>>;
}

struct Holder {
	public final empty:Empty;
	public final tree:Tree;
}

class Digest {
	final text = new StringBuilder();

	public function new() {}

	public function add(value:String):Void {
		text.append('${Bytes.ofString(value).length}');
		text.append(":");
		text.append(value);
	}

	public function flag(value:Bool):Void
		add(value ? "1" : "0");

	public function int(value:Null<Int>):Void
		add(value == null ? "-" : '$value');

	public function strings(values:ReadonlyArray<String>):Void {
		int(values.length);
		for (value in values)
			add(value);
	}

	public function hex():String
		return Sha256.digest(Bytes.ofString(text.toString())).toHex();
}

/** What a digest reads of a descriptor's node, whichever structure the compiler gives it. */
class Nodes {
	static function constant(digest:Digest, value:Dynamic):Void {
		if (value == null)
			digest.add("n");
		else if (value is Bool)
			digest.add(value == true ? "b1" : "b0");
		else if (value is Int)
			digest.add('i$value');
		else if (value is Float)
			digest.add('f$value');
		else
			digest.add('s$value');
	}

	public static function annotations(digest:Digest, values:Array<Dynamic>):Void {
		digest.int(values.length);
		for (annotation in values) {
			digest.add(cast annotation.name);
			final arguments:Array<Dynamic> = cast annotation.arguments;
			digest.int(arguments.length);
			for (argument in arguments) {
				digest.add(cast argument.name);
				digest.add(cast argument.type);
				constant(digest, argument.value);
			}
		}
	}

	public static function all(digest:Digest, nodes:Array<Dynamic>):Void {
		digest.int(nodes.length);
		for (node in nodes) {
			digest.add(cast node.name);
			digest.add(cast node.type);
			digest.flag(cast node.flat);
			digest.flag(cast node.portable);
			digest.int(cast node.size);
			digest.int(cast node.alignment);
			digest.int(cast node.offset);
			final value:Dynamic = node.defaultValue;
			digest.flag(value != null);
			if (value != null) {
				digest.add(cast value.type);
				constant(digest, value.value);
			}
			digest.strings(cast node.annotations);
			annotations(digest, cast node.annotationValues);
			all(digest, cast node.fields);
			all(digest, cast node.arguments);
			digest.flag(cast node.recursive);
		}
	}
}

@:generic function holds<T>():Bool {
	final info = typeInfo<T>(), digest = new Digest();
	digest.add(info.type);
	digest.int(info.version);
	digest.add(info.name);
	digest.add(info.type);
	digest.add(info.sourceKind);
	digest.strings(info.interfaces);
	digest.flag(info.flat);
	digest.flag(info.portable);
	digest.int(info.size);
	digest.int(info.alignment);
	digest.strings(info.annotations);
	Nodes.annotations(digest, cast info.annotationValues);
	Nodes.all(digest, cast info.fields);
	Nodes.all(digest, cast info.arguments);
	return digest.hex() == info.hash;
}

@:generic function same<T>()
	return typeInfo<T>();

function main():Int {
	if (!holds<Leaf>()) return 1;
	if (!holds<Node>()) return 2;
	if (!holds<Link>()) return 3;
	if (!holds<Tree>()) return 4;
	if (!holds<Holder>()) return 5;
	if (!holds<Constants>()) return 10;
	final constants = typeInfo<Constants>(), tenth = constants.fields[3].defaultValue;
	if (tenth == null || tenth.value != 0.1 || constants.interfaces.length != 2) return 11;
	final marks = constants.fields[1].defaultValue;
	if (marks == null || marks.value != "|\\p\n\\n|é漢😀\t") return 12;
	// Each call gives the descriptor made for the first, whichever code makes it.
	final first = typeInfo<Tree>(), second = typeInfo<Tree>();
	if (first != second || same<Tree>() != first || first.fields[0].name != "roots") return 6;
	final node = second.fields[0].arguments[0];
	if (node.recursive || node.fields.length != 3) return 7;
	final child = node.fields[1].arguments[1];
	if (!child.recursive || child.fields.length != 0) return 8;
	// The same record is described whole where nothing around it is it.
	final target = second.fields[1].arguments[0].fields[0].arguments[1];
	return !target.recursive && target.fields.length == 3 ? 42 : 9;
}
