package std;

/**
 * A class as a value: a class name written where a value goes (`var type = Child;`), Haxe's `Class<T>`. `T` is the class's
 * type, known only to the typer: every `Class<T>` of one declaration is its one runtime descriptor, whatever `T` is.
 */
abstract Class<T>(runtime.TypeDescriptor) {}
