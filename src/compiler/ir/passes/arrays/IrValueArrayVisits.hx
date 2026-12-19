package compiler.ir.passes.arrays;

/**
 * What a value-array rewrite (`IrValueArrayProgramRewrite.rewriteAll`) visited of the program's functions, summed over its element
 * shapes: a structural account of its selection, which stays the same however the process allocates.
 */
class IrValueArrayVisits {
	/**
	 * The functions handed to an element's rewrite (`ValueArrayFunctionIndex.select`), and those whose dynamic views a cold rewrite
	 * rewrote first, apart (`ValueArrayFunctionIndex.dynamicOnlyIndices`).
	 */
	public var selected = 0;

	/** The functions whose bodies a rewrite copied to rewrite: they name arrays of the element, or have dynamic views left. */
	public var copied = 0;

	/** Of `copied`, those copied only for their dynamic views (`Array<Dynamic>` reads, writes and calls): no array of the element. */
	public var dynamicViews = 0;

	public function new() {}
}
