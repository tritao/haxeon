package std;

/**
 * Declares that a value type's values are ordered, consistently with its equality: `Comparison.compare` answers how two
 * compare, and sorting and ordered collections use it. The compiler writes the order of a struct (its fields, in the order
 * they are declared) and of an enum (its cases, in the order they are declared, then their payloads), or a type writes its
 * own `compare(other):Int`. Classes cannot conform.
 */
interface Comparable extends Equatable {}
