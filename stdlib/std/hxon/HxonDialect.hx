package std.hxon;

/** What `HxonReader` takes beyond blocks, fields, `let` bindings and expressions. */
enum HxonDialect {
	/** A document as `std.document` reads it: imports, `defaults` blocks and `#id.field` paths. */
	Document;

	/** A `.schema.hxon` contract: one file, so it takes no imports and no `let` bindings. */
	Schema;

	/**
	 * A document `Embed.hxon` reads: imports, and two forms only a constant needs, `condition ? a : b` beside
	 * `if (condition) a else b`, and a unit over a unit (`7850kg/m3`, `HxonReader.quantitySuffix`).
	 */
	Embedded;
}
