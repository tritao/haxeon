package project.sources;

import project.PackageId;

/** Acquires an immutable package root for a declared source. */
interface SourceAcquirer {
	function acquire(source:PackageSource, ownerRoot:String, packageId:PackageId):AcquiredSource;
}
