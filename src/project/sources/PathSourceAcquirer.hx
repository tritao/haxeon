package project.sources;

import compiler.core.InternalError;
import haxe.io.Path;
import project.MissingPath;
import project.PackageId;
import sys.FileSystem;

/**
 * Resolves package sources already present in the local filesystem. A path names the package's directory, whose default
 * manifest describes it, or a manifest file, for a directory that holds several.
 */
class PathSourceAcquirer implements SourceAcquirer {
	public function new() {}

	public function acquire(source:PackageSource, ownerRoot:String, packageId:PackageId):AcquiredSource
		return switch source {
			case PackageSource.Path(path) | PackageSource.Workspace(path):
				var named = Path.normalize(Path.isAbsolute(path) ? path : Path.join([ownerRoot, path]));
				if (!FileSystem.exists(named))
					throw new InternalError(MissingPath.describe('Package "$packageId" path source', named));
				if (FileSystem.isDirectory(named))
					new AcquiredSource(FileSystem.fullPath(named), source);
				else {
					var manifestFile = FileSystem.fullPath(named);
					new AcquiredSource(Path.directory(manifestFile), source, null, null, null, null, false,
						manifestFile);
				}
			case _:
				throw new InternalError('Package "$packageId" source ${PackageSourceTools.describe(source)} is not supported by the path acquirer');
		};
}
