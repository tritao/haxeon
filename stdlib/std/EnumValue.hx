package std;

/**
 * A value of some enum. Every enum conforms without declaring it. As a bound, `T:EnumValue` takes the values of any enum, as
 * Haxe's `haxe.EnumValueTools` does, and a call specialized at an enum reads its case and arguments where they are, as
 * `Type.enumConstructor` does on a value of that enum. It is not yet a type a value can have: an enum converts to it only as
 * a bound.
 */
interface EnumValue {}
