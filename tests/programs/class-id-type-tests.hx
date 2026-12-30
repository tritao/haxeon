// Type tests through class ids (docs/design/INTERFACE_VALUES.md): a class test covers the class's subclasses, an interface test
// its implementors through a base or an extending interface, an exact test one class; values with no class id (null, numbers,
// strings, enums, closures, interface values, objects made by reflection of a class no code constructs) get the runtime's answer.
interface Shape {
	function area():Int;
}

interface Solid extends Shape {
	function volume():Int;
}

interface Unused {}

// Never constructed: only its subclasses are, so it numbers none of its own.
class Base {
	public function new() {}
}

class Square extends Base implements Shape {
	public function area():Int
		return 4;
}

class Cube extends Square implements Solid {
	public function volume():Int
		return 8;
}

class Plain extends Base {}

class Other {
	public function new() {}
}

class Reflected extends Base {}

class Failure {
	public function new() {}
}

class NotFound extends Failure {}

enum Colour {
	Red;
}

function check(cond:Bool, code:Int):Int
	return cond ? 0 : code;

function main():Int {
	var square:Dynamic = new Square(),
		cube:Dynamic = new Cube(),
		plain:Dynamic = new Plain(),
		other:Dynamic = new Other();
	var shape:Shape = new Cube(), viaInterface:Dynamic = shape;
	var reflected:Dynamic = runtime.ClassOf.createEmptyInstance(Reflected);
	var none:Dynamic = null, number:Dynamic = 3, text:Dynamic = "text", colour:Dynamic = Red, closure:Dynamic = check;
	var failures = 0;
	failures += check(square is Base && cube is Base && plain is Base && !(other is Base), 1);
	failures += check(cube is Square && !(plain is Square) && !(square is Cube), 2);
	failures += check(square is Shape && cube is Shape && cube is Solid && !(square is Solid) && !(plain is Shape), 3);
	failures += check(!(square is Unused) && !(other is Shape), 4);
	failures += check((viaInterface is Cube) && (viaInterface is Solid)
		&& (viaInterface is Base), 5);
	failures += check(reflected is Reflected && reflected is Base && !(reflected is Shape), 6);
	for (value in [none, number, text, colour, closure])
		failures += check(!(value is Base) && !(value is Shape) && !(value is Other), 7);
	var cubeClass = Cube, squareClass = Square;
	failures += check(cubeClass.isExactInstance(cube) && !squareClass.isExactInstance(cube), 8);
	var caught = 0;
	for (thrown in ([new NotFound(), new Failure(), new Other()]:Array<Dynamic>))
		try {
			throw thrown;
		} catch (e:NotFound) {
			caught += 1;
		} catch (e:Failure) {
			caught += 10;
		} catch (e:Dynamic) {
			caught += 100;
		}
	failures += check(caught == 111, 9);
	var downcast:Null<Square> = ((cube:Base) as? Square),
		notCast:Null<Square> = ((plain:Base) as? Square);
	failures += check(downcast != null && notCast == null, 10);
	// An object with a class id tested against a type no class is: the runtime's test, answered from its class id.
	for (value in [square, cube, plain, other])
		failures += check(!(value is String) && !(value is Int) && !(value is Colour) && !(value is Array), 11);
	return failures == 0 ? 42 : failures;
}
