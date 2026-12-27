package std;

/**
	Synthesizes closed, immutable integer-set operations from explicit enum-abstract bits: `empty`, `fromRaw`, `rawValue`,
	`isEmpty`, `isSingle`, `contains`, `insert`, `remove`, `toString`, `|` and `&`. The abstract keeps its bits in an `Int`
	or, for 64 of them, an `Int64`; `rawValue` is that integer.
 **/
interface Flags {}
