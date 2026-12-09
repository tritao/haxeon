package std.code;

/** What can keep a loaded module from retiring. */
enum abstract RetirementFlag(Int) from Int to Int {
	/** Objects of the module's types are still alive. */
	var LiveManagedAllocations = 1;

	/** Native roots the module owns, which disposing it removes. */
	var OwnedNativeRoots = 2;

	/** Readers of the runtime's type registry may still use the module's metadata. */
	var RegistryReaders = 4;
}

/**
 * A snapshot of what the runtime knows holds a loaded module (`LoadedModule.retirementStatus`). Owned roots are removed by
 * disposal; live objects and registry readers borrow the module's metadata or code and delay its retirement.
 */
class RetirementStatus {
	/** How many objects of the module's types are alive. */
	public final liveManagedAllocations:Int;

	/** How many native roots the module owns. */
	public final ownedNativeRoots:Int;

	/** How many readers of the type registry may use the module's metadata. */
	public final registryReaders:Int;

	/** The `RetirementFlag`s that are set. */
	public final flags:Int;

	internal function new(liveManagedAllocations:Int, ownedNativeRoots:Int, registryReaders:Int, flags:Int) {
		this.liveManagedAllocations = liveManagedAllocations;
		this.ownedNativeRoots = ownedNativeRoots;
		this.registryReaders = registryReaders;
		this.flags = flags;
	}

	/** Whether `flag` is set. */
	public inline function has(flag:RetirementFlag):Bool
		return flags & (flag:Int) != 0;

	/** Whether anything borrows the module: live objects or registry readers. */
	public inline function hasKnownBorrowers():Bool
		return has(RetirementFlag.LiveManagedAllocations) || has(RetirementFlag.RegistryReaders);
}
