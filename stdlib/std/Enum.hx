package std;

/**
 * An enum as a value: an enum name written where a value goes, Haxe's `Enum<T>`. `T` is the enum's type, known only to the
 * typer: every `Enum<T>` of one declaration is its one runtime descriptor.
 */
abstract Enum<T>(runtime.TypeDescriptor) {}
