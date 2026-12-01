package std;

/**
 * Objects with identity (ADR 0013). Every class conforms without declaring it; an interface may extend it, and then only
 * classes implement that interface; a struct, enum or abstract may not, having no identity. As a bound, `T:Reference`
 * makes `==` on two `T` values identity. It is not yet a type a value can have: a class converts to it only as a bound.
 */
interface Reference {}
