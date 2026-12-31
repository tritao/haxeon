package build;

import compiler.core.InternalError;
import platform.Target;
import project.PackageManifest.NativeManifest;
import project.ResolvedProject;

/** Validates native provider capabilities before any compiler or linker runs. */
class NativeTargetSupport {
	/**
	 * Whether a `[native]` block does not declare support for the Wasm `target` and is therefore skipped during a
	 * standalone Wasm build or check that builds no native host.
	 */
	public static function isSkippedForWasm(native:Null<NativeManifest>, target:Target):Bool
		return native != null && target.isWasm() && !native.supportsTarget(target);

	public static function validate(project:ResolvedProject, target:Target, nativesFromHost:Bool = false,
			skipUnsupportedWasmNative:Bool = false):Void {
		for (resolvedPackage in project.packages.packages) {
			if (resolvedPackage.ffiImports.length > 0 && !target.isNative())
				throw new InternalError('Package ${resolvedPackage.name} declares FFI imports, but target "${target.toString()}" is not a native target');
			for (ffi in resolvedPackage.ffiImports)
				if (ffi.config.cxxThunks
					&& (resolvedPackage.manifest.native == null
					|| (resolvedPackage.manifest.native.cmake == null && resolvedPackage.manifest.native.cargo == null
					&& resolvedPackage.manifest.native.hxon == null
					&& resolvedPackage.nativeSources.length == 0)))
					throw new InternalError('Package ${resolvedPackage.name} FFI import "${ffi.config.name}" enables cxxThunks, but generated C++ thunks require native.sources, native.cmake, native.cargo, or native.hxon');
			var native = resolvedPackage.manifest.native;
			if (native == null || nativesFromHost || (skipUnsupportedWasmNative && isSkippedForWasm(native, target)))
				continue;
			if (!native.supportsTarget(target))
				throw new InternalError('Package ${resolvedPackage.name} cannot be built for ${target.toString()}:\n'
					+ '  ${resolvedPackage.name} -> native dependency ${resolvedPackage.name}\n'
					+ '  no ${target.toString()} provider is available');
		}
	}
}
