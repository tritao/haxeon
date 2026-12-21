/** Native C bindings for {{package}}. */
class NativeLib {
	/** Adds `a` and `b` in C. */
	public static function add(a:Int, b:Int):Int
		return NativeBindings.{
			{
				c_name
			}
		}
	_add(a, b);
}
