/**
 * A value seen as a structure is the object itself, as in Haxe (docs/design/STRUCTURE_VALUES.md, slice 4): a wider structure, a
 * class or interface instance, or `Dynamic` stands for a structure without a copy, so writes through the view reach the object,
 * `==` compares the object and reflection sees its fields. Covers width (var and final fields), depth (final covariance), optional
 * and required fields, `Array` and function variance, the common fields of array literals and conditionals, and classes and
 * interfaces through their public fields, inherited fields, methods and `(default, null)` fields.
 */
import runtime.DynamicAccess;

typedef Wide = {a:Int, b:Int};

typedef Narrow = {a:Int};

typedef FinalWide = {
	final a:Int;
	final b:String;
};

typedef FinalFloat = {
	final a:Float;
};

typedef Holder = {
	final pet:Animal;
};

typedef PetHolder = {
	final pet:Pet;
};

typedef Measured = {
	final name:String;
	function area():Int;
};

typedef ReadOnlyA = {
	var a(default, null):Int;
};

typedef Positioned = {
	var x:Int;
	var y(default, null):Int;
};

typedef Counter = {
	var count:Int;
	function next():Int;
};

class Animal {
	public function new() {}

	public function sound():String
		return "...";
}

class Pet extends Animal {
	public function new()
		super();

	override public function sound():String
		return "woof";
}

class Point {
	public var x:Int;
	public var y(default, null):Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

class Point3 extends Point {
	public var z:Int = 3;

	public function new(x:Int, y:Int)
		super(x, y);
}

class Rectangle {
	public final name = "rectangle";
	final width:Int;
	final height:Int;

	public function new(width:Int, height:Int) {
		this.width = width;
		this.height = height;
	}

	public function area():Int
		return width * height;
}

interface Countable {
	var count:Int;
	function next():Int;
}

class Clicks implements Countable {
	public var count:Int = 0;

	public function new() {}

	public function next():Int
		return ++count;
}

class Main {
	static function narrowA(value:Narrow):Int
		return value.a;

	static function sumAll(values:Array<Narrow>):Int {
		var total = 0;
		for (value in values)
			total += value.a;
		return total;
	}

	static function makeWide():Wide
		return {a: 7, b: 8};

	static function main():Int {
		// Width, var fields: a view of the same object.
		var wide:Wide = {a: 1, b: 2};
		var narrow:Narrow = wide;
		narrow.a = 5;
		if (wide.a != 5 || narrowA(wide) != 5)
			return 1;
		if (narrow != wide || !DynamicAccess.hasField(narrow, "b") || DynamicAccess.fields(narrow).length != 2)
			return 2;
		var copied:Narrow = {a: 5};
		if (copied == narrow)
			return 3;
		// A view whose field sits elsewhere in the object than in the view's own record.
		var onlyB:{b:Int} = wide;
		onlyB.b = 4;
		if (onlyB.b != 4 || wide.b != 4)
			return 20;

		// Width, final fields, and final covariance: Int to Float, Pet to Animal.
		var finalWide:FinalWide = {a: 3, b: "b"};
		var finalFloat:FinalFloat = finalWide;
		if (finalFloat.a != 3.0 || finalFloat != finalWide)
			return 4;
		var holder:PetHolder = {pet: new Pet()};
		var animals:Holder = holder;
		if (animals.pet.sound() != "woof" || animals.pet != holder.pet)
			return 5;

		// Optional and required fields stand for each other; a missing optional field reads as the default.
		var optional:{?a:Int} = wide;
		if (optional.a != 5)
			return 6;
		@:nullSafety(Off) {
			var required:{a:Int} = ({}:{?a:Int});
			if (required.a != 0)
				return 7;
		}

		// A read-only view of a var field aliases it.
		var readOnly:ReadOnlyA = wide;
		wide.a = 6;
		if (readOnly.a != 6)
			return 8;

		// Arrays of a wider structure as arrays of a narrower one, and function variance.
		var wides:Array<Wide> = [{a: 1, b: 10}, {a: 2, b: 20}];
		if (sumAll(wides) != 3)
			return 9;
		var takesNarrow:Narrow->Int = narrowA;
		var takesWide:Wide->Int = takesNarrow;
		if (takesWide(wide) != 6)
			return 10;
		var producesNarrow:() -> Narrow = makeWide;
		if (producesNarrow().a != 7)
			return 11;

		// The common fields of array literals and conditionals, in either order.
		var mixed = [{a: 1}, {a: 2, b: 3}];
		var mixedBack = [{a: 4, b: 5}, {a: 6}];
		if (mixed[1].a != 2 || mixedBack[0].a != 4 || mixed.length + mixedBack.length != 4)
			return 12;
		var flag = mixed.length > 5;
		var gained = {name: "g"};
		var withY:{name:String, ?y:Int} = gained;
		var withX:{name:String, ?x:Int} = gained;
		withX.x = 1;
		if (withY.name != "g" || withY.y != null || (withX.x ?? 0) != 1)
			return 21;
		var first = flag ? {a: 1} : {a: 2, b: 3};
		var second = flag ? {a: 4, b: 5} : {a: 6};
		if (first.a + second.a != 8 || !DynamicAccess.hasField(first, "b"))
			return 13;

		// A class instance through its public fields, inherited ones and methods; `(default, null)` read through the view.
		var point = new Point3(1, 2);
		var positioned:Positioned = point;
		positioned.x = 7;
		if (point.x != 7 || positioned.y != 2 || positioned != point || !(positioned is Point3))
			return 14;
		var flat:{x:Int, z:Int} = point;
		flat.z = 9;
		var onlyZ:{z:Int} = point;
		if (point.z != 9 || flat.x != 7 || onlyZ.z != 9)
			return 15;
		var measured:Measured = new Rectangle(3, 4);
		if (measured.name != "rectangle" || measured.area() != 12)
			return 16;
		var measuredArea = measured.area;
		if (measuredArea() != 12)
			return 17;

		// An interface value through its variables and methods.
		var clicks = new Clicks();
		var countable:Countable = clicks;
		var counter:Counter = countable;
		counter.next();
		counter.next();
		counter.count += 10;
		if (clicks.count != 12 || counter.count != 12 || counter != clicks)
			return 18;

		// Dynamic to a structure is a retype: writes alias, a missing field reads as its default.
		var dynamic:Dynamic = {a: 1, c: "c"};
		var fromDynamic:Wide = dynamic;
		fromDynamic.a = 3;
		if (dynamic.a != 3 || fromDynamic.b != 0 || fromDynamic != dynamic)
			return 19;
		return 42;
	}
}
