package othernames;

/** A class the typedef in `othernames.Figure` gives another name. */
class Shape {
	public static var made = 0;

	public final sides:Int;

	public function new(sides:Int) {
		this.sides = sides;
		made++;
	}

	public static function square():Shape
		return new Shape(4);
}
