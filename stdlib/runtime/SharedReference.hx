package runtime;

/**
 * The argument a `@:generic` class's shared specialization takes for every reference argument of a parameter it shares
 * (`GenericSpecializationPolicy.sharesReference`): a class or interface instance, a String or an array, held as a Dynamic holds
 * it. Unlike `Dynamic`, which has a specialization of its own, it never holds a boxed number, so an array of it is an array of
 * references whatever its storage's element type, and a value read from it is its argument's own. It has an IR type of its own
 * (`IrType.SharedRef`), so HashLink reads, writes, grows and shrinks its arrays in place, as any array of references.
 */
abstract SharedReference(Dynamic) from Dynamic to Dynamic {}
