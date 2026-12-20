package build;

import compiler.core.InternalError;
import project.ResolvedProject;

/** Validates native provider capabilities before any compiler or linker runs. */
class NativeTargetSupport {
	public static function validate(project:ResolvedProject, target:Target, nativesFromHost:Bool = false):Void {
		for (resolvedPackage in project.packages.packages) {
			if (resolvedPackage.ffiImports.length > 0 && !target.isNative())
				throw new InternalError('Package ${resolvedPackage.name} declares FFI imports, but target "${target.toString()}" is not a native target');
			for (ffi in resolvedPackage.ffiImports)
				if (ffi.config.cxxThunks
					&& (resolvedPackage.manifest.native == null
					|| (resolvedPackage.manifest.native.cmake == null && resolvedPackage.manifest.native.cargo == null
					&& resolvedPackage.nativeSources.length == 0)))
					throw new InternalError('Package ${resolvedPackage.name} FFI import "${ffi.config.name}" enables cxxThunks, but generated C++ thunks require native.sources, native.cmake, or native.cargo');
			var native = resolvedPackage.manifest.native;
			if (native == null || nativesFromHost)
				continue;
			var supported = false;
			for (supportedTarget in native.supportedTargets)
				try {
					if (Target.parse(supportedTarget).equals(target))
						supported = true;
				} catch (_:haxe.Exception) {
					// PackageManifest validates these values; keep this check defensive.
				}
			if (!supported)
				throw new InternalError('Package ${resolvedPackage.name} cannot be built for ${target.toString()}:\n'
					+ '  ${resolvedPackage.name} -> native dependency ${resolvedPackage.name}\n'
					+ '  no ${target.toString()} provider is available');
		}
	}
}
