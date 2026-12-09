package std.code;

/** A snapshot of what a loaded module holds in the runtime (`LoadedModule.stats`), for finding what a module keeps alive. */
class ModuleStats {
	/** Executable code blocks the module holds: its compiled functions and those of the patches it took. */
	public final codeAllocations:Int;

	/** Code blocks of functions patches replaced, kept until nothing can still run them. */
	public final retiredCodeAllocations:Int;

	/** Functions compiled for patches. */
	public final patchJits:Int;

	/** Debug information regions: one for the module and one per patch. */
	public final debugRegions:Int;

	/** Types the module's metadata holds. */
	public final types:Int;

	/** How many types the module's metadata has room for. */
	public final typeCapacity:Int;

	/** Objects of the module's types that are alive. */
	public final liveAllocations:Int;

	/** Native roots the module owns. */
	public final nativeRoots:Int;

	internal function new(codeAllocations:Int, retiredCodeAllocations:Int, patchJits:Int, debugRegions:Int, types:Int,
			typeCapacity:Int, liveAllocations:Int, nativeRoots:Int) {
		this.codeAllocations = codeAllocations;
		this.retiredCodeAllocations = retiredCodeAllocations;
		this.patchJits = patchJits;
		this.debugRegions = debugRegions;
		this.types = types;
		this.typeCapacity = typeCapacity;
		this.liveAllocations = liveAllocations;
		this.nativeRoots = nativeRoots;
	}
}
