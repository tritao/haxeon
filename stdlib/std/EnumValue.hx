package std;

/**
 * A value of some enum, whose enum is known only at run time (Haxe's `EnumValue`). Every enum value converts to it, boxed as for
 * `Dynamic`, so `Type.getEnum`, `Type.enumConstructor` and `haxe.EnumValueTools` read its enum, case and arguments at run time;
 * it converts to `Dynamic`, `Dynamic` converts to it unchecked, and a cast takes it back to its enum, checked. As a bound,
 * `T:EnumValue` takes the values of any enum, and a call specialized at an enum reads its case and arguments where they are.
 * Every enum is one without declaring it, and nothing else can declare it. It is the type of every enum's values, not a
 * runtime type of its own: `Type.getEnum(value) != null` tests for an enum value.
 */
interface EnumValue {}
