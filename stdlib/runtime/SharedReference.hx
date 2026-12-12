package runtime;

/**
 * The argument a `@:generic` class's shared specialization takes for every reference argument of a parameter it shares
 * (`GenericSpecializationPolicy.sharesReference`): a class or interface instance, a String or an array, held as a Dynamic holds
 * it. Unlike `Dynamic`, which has a specialization of its own, an array of it is never a view of an array of numbers, so it is
 * an array of references whatever its storage's element type, and a value read from it is its argument's own. A built-in `Map`
 * stores every value that is not a scalar or a value class as one (`RuntimeType.mapStoredValue`), a `Dynamic`, an enum or a
 * nullable scalar boxed: the map's arrays are its own, so a box there is a reference like any other. It has an IR type of its
 * own (`IrType.SharedRef`), so HashLink reads, writes, grows and shrinks its arrays in place, as any array of references.
 */
abstract SharedReference(Dynamic) from Dynamic to Dynamic {}
