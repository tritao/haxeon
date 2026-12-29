package project.sources;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import project.MissingPath;
import project.PackageId;

/**
 * Resolves package sources already present in the local filesystem. A path names the package's directory, whose default
 * manifest describes it, or a manifest file, for a directory that holds several.
 */
class PathSourceAcquirer implements SourceAcquirer {
	public function new() {}

	public function acquire(source:PackageSource, ownerRoot:String, packageId:PackageId):AcquiredSource
		return switch source {
			case PackageSource.Path(path) | PackageSource.Workspace(path):
				var named = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([ownerRoot, path]));
				if (!HostFiles.exists(named))
					throw new InternalError(MissingPath.describe('Package "$packageId" path source', named));
				if (HostFiles.isDirectory(named))
					new AcquiredSource(HostFiles.fullPath(named), source);
				else {
					var manifestFile = HostFiles.fullPath(named);
					new AcquiredSource(Paths.directory(manifestFile), source, null, null, null, null, false,
						manifestFile);
				}
			case _:
				throw new InternalError('Package "$packageId" source ${PackageSourceTools.describe(source)} is not supported by the path acquirer');
		};
}
