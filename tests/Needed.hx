/** Values a test cannot go on without: a missing one fails the test, naming what it needed. */
class Needed {
	public static function present<T>(value:Null<T>, what:String):T {
		if (value == null)
			throw 'missing $what';
		return value;
	}
}
