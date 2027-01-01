package project.sources;

import compiler.core.InternalError;
import runtime.DynamicAccess;
import std.json.JsonWriter;

/** Shared JSON representation for manifest and lockfile package sources. */
class PackageSourceCodec {
	/** The registry a dependency written as a bare version range (`ui = "^0.3"`) comes from. */
	public static inline final DEFAULT_REGISTRY = "haxeon";

	/** What a manifest may write for `{ workspace = true }`: no version range, so no release has it. */
	public static inline final WORKSPACE = "workspace";

	/** Writes `source` as the object `parse` reads, the fields of `encode` in its order. */
	public static function write(out:JsonWriter, source:PackageSource):Void {
		out.beginObject();
		switch source {
			case PackageSource.Path(path):
				out.name("path").string(path);
			case PackageSource.Workspace(path):
				out.name("workspace").string(path);
			case PackageSource.Git(url, rev):
				out.name("git").string(url).name("rev").string(rev);
			case PackageSource.Registry(registry, name, version):
				out.name("registry").string(registry).name("name").string(name).name("version").string(version);
			case PackageSource.Haxelib(name, version):
				out.name("haxelib").string(name).name("version").string(version);
		}
		out.endObject();
	}

	public static function encode(source:PackageSource):Dynamic
		return switch source {
			case PackageSource.Path(path): {path: path};
			case PackageSource.Workspace(path): {workspace: path};
			case PackageSource.Git(url, rev): {git: url, rev: rev};
			case PackageSource.Registry(registry, name, version): {registry: registry, name: name, version: version};
			case PackageSource.Haxelib(name, version): {haxelib: name, version: version};
		};

	/** True when `raw` declares `{ workspace = true }` or its short form `"workspace"`, inheriting its source from the enclosing workspace's `[dependencies]`. */
	public static function isWorkspaceInherited(raw:Dynamic, path:String):Bool {
		if (raw == WORKSPACE)
			return true;
		if (raw == null || (raw is String) || !DynamicAccess.isObject(raw) || (raw is Array))
			return false;
		var workspaceValue:Dynamic = DynamicAccess.field(raw, "workspace");
		if (!(workspaceValue is Bool))
			return false;
		if (!(cast workspaceValue:Bool))
			throw new InternalError('$path "workspace" must be true or a non-empty path string');
		var otherCount = (DynamicAccess.field(raw, "path") == null ? 0 : 1) + (DynamicAccess.field(raw, "git") == null
			? 0 : 1)
			+ (DynamicAccess.field(raw, "registry") == null ? 0 : 1)
			+ (DynamicAccess.field(raw, "haxelib") == null ? 0 : 1);
		if (otherCount > 0)
			throw new InternalError('$path must declare exactly one package source');
		return true;
	}

	public static function parse(raw:Dynamic, name:String, path:String):PackageSource {
		// `name = "^1.2"` is `name = { registry = "haxeon", version = "^1.2" }`.
		if (raw == WORKSPACE)
			throw new InternalError('$path "workspace" is only valid inside a package manifest inside a workspace');
		if (raw is String)
			return PackageSource.Registry(DEFAULT_REGISTRY, name, requiredString(raw, "version", path));
		if (raw == null || !DynamicAccess.isObject(raw) || (raw is Array))
			throw new InternalError('$path must be a version range or an object with a package source');
		var pathValue:Dynamic = DynamicAccess.field(raw, "path"),
			workspaceValue:Dynamic = DynamicAccess.field(raw, "workspace"),
			gitValue:Dynamic = DynamicAccess.field(raw, "git"),
			registryValue:Dynamic = DynamicAccess.field(raw, "registry"),
			haxelibValue:Dynamic = DynamicAccess.field(raw, "haxelib"),
			count = (pathValue == null ? 0 : 1) + (workspaceValue == null ? 0 : 1) + (gitValue == null ? 0 : 1)
				+ (registryValue == null ? 0 : 1)
				+ (haxelibValue == null ? 0 : 1);
		if (count != 1)
			throw new InternalError('$path must declare exactly one package source');
		if (pathValue != null)
			return PackageSource.Path(requiredString(pathValue, "path", path));
		if (workspaceValue != null) {
			if (workspaceValue is Bool)
				throw new InternalError('$path "workspace = true" is only valid inside a package manifest inside a workspace');
			return PackageSource.Workspace(requiredString(workspaceValue, "workspace", path));
		}
		if (gitValue != null)
			return PackageSource.Git(requiredString(gitValue, "git", path), requiredField(raw, "rev", path));
		if (registryValue != null)
			return PackageSource.Registry(requiredString(registryValue, "registry", path), name,
				requiredField(raw, "version", path));
		return PackageSource.Haxelib(requiredString(haxelibValue, "haxelib", path),
			requiredField(raw, "version", path));
	}

	public static function equal(left:PackageSource, right:PackageSource):Bool
		return switch [left, right] {
			case [PackageSource.Path(a), PackageSource.Path(b)]: a == b;
			case [PackageSource.Workspace(a), PackageSource.Workspace(b)]: a == b;
			case [PackageSource.Git(aUrl, aRev), PackageSource.Git(bUrl, bRev)]: aUrl == bUrl && aRev == bRev;
			case [
				PackageSource.Registry(aRegistry, aName, aVersion),
				PackageSource.Registry(bRegistry, bName, bVersion)
			]: aRegistry == bRegistry && aName == bName && aVersion == bVersion;
			case [PackageSource.Haxelib(aName, aVersion), PackageSource.Haxelib(bName, bVersion)]: aName == bName
				&& aVersion == bVersion;
			case _: false;
		};

	static function requiredField(raw:Dynamic, field:String, path:String):String
		return requiredString(DynamicAccess.field(raw, field), field, path);

	static function requiredString(value:Dynamic, field:String, path:String):String {
		if (!(value is String) || (cast value:String).isEmpty())
			throw new InternalError('$path requires a non-empty "$field" string');
		return cast value;
	}
}
