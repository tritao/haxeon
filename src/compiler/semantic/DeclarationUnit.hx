package compiler.semantic;

/**
 * The name of the unit a class's declaration is typed in: `<Class>.__declaration`. What the typer makes of a class apart from
 * its bodies (its fields with their types, its dynamic methods, its base and interfaces, and the checks of them: the interfaces
 * it implements, its conformances, its overrides, its layout as a value) is a unit of its own, with a record of what it read:
 * a build after a declaration changed types again the classes whose records read a fact that changed, and keeps the others
 * as the last build typed them. Its field initializers are units of their own (`InitializerUnit`), which it reads.
 *
 * This is the one place that knows the format: build names with `of` and take them apart with `declared`.
 */
class DeclarationUnit {
	static inline final SUFFIX = ".__declaration";

	public static inline function of(className:String):String
		return className + SUFFIX;

	/** The class whose declaration `unit` types, or null when `unit` is no declaration unit. */
	public static function declared(unit:String):Null<String>
		return StringTools.endsWith(unit, SUFFIX) ? unit.substr(0, unit.length - SUFFIX.length) : null;
}
