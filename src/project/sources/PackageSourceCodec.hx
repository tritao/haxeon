package project.sources;

import compiler.core.InternalError;
import compiler.core.JsonValues;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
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

	/** `source` as the value `write` writes. */
	public static function encode(source:PackageSource):JsonValue {
		var fields = switch source {
			case PackageSource.Path(path): ["path" => path];
			case PackageSource.Workspace(path): ["workspace" => path];
			case PackageSource.Git(url, rev): ["git" => url, "rev" => rev];
			case PackageSource.Registry(registry, name, version): [
				"registry" => registry,
				"name" => name,
				"version" => version
			];
			case PackageSource.Haxelib(name, version): ["haxelib" => name, "version" => version];
		}
		return JsonValue.Object(JsonObject.of([
			for (name => value in fields)
				new JsonField(name, JsonValue.Text(value))
		]));
	}

	/** True when `raw` declares `{ workspace = true }` or its short form `"workspace"`, inheriting its source from the enclosing workspace's `[dependencies]`. */
	public static function isWorkspaceInherited(raw:Null<JsonValue>, path:String):Bool {
		if (raw?.asText() == WORKSPACE)
			return true;
		var table = JsonValues.table(raw);
		if (table == null)
			return false;
		var workspaceValue = table.bool("workspace");
		if (workspaceValue == null)
			return false;
		if (!workspaceValue)
			throw new InternalError('$path "workspace" must be true or a non-empty path string');
		var otherCount = (JsonValues.get(table, "path") == null ? 0 : 1) + (JsonValues.get(table, "git") == null
			? 0 : 1)
			+ (JsonValues.get(table, "registry") == null ? 0 : 1)
			+ (JsonValues.get(table, "haxelib") == null ? 0 : 1);
		if (otherCount > 0)
			throw new InternalError('$path must declare exactly one package source');
		return true;
	}

	public static function parse(raw:Null<JsonValue>, name:String, path:String):PackageSource {
		// `name = "^1.2"` is `name = { registry = "haxeon", version = "^1.2" }`.
		var range = raw?.asText();
		if (range == WORKSPACE)
			throw new InternalError('$path "workspace" is only valid inside a package manifest inside a workspace');
		if (range != null)
			return PackageSource.Registry(DEFAULT_REGISTRY, name, requiredString(raw, "version", path));
		var table = JsonValues.table(raw);
		if (table == null)
			throw new InternalError('$path must be a version range or an object with a package source');
		var pathValue = JsonValues.get(table, "path"),
			workspaceValue = JsonValues.get(table, "workspace"),
			gitValue = JsonValues.get(table, "git"),
			registryValue = JsonValues.get(table, "registry"),
			haxelibValue = JsonValues.get(table, "haxelib"),
			count = (pathValue == null ? 0 : 1) + (workspaceValue == null ? 0 : 1) + (gitValue == null ? 0 : 1)
				+ (registryValue == null ? 0 : 1)
				+ (haxelibValue == null ? 0 : 1);
		if (count != 1)
			throw new InternalError('$path must declare exactly one package source');
		if (pathValue != null)
			return PackageSource.Path(requiredString(pathValue, "path", path));
		if (workspaceValue != null) {
			if (workspaceValue.asBool() != null)
				throw new InternalError('$path "workspace = true" is only valid inside a package manifest inside a workspace');
			return PackageSource.Workspace(requiredString(workspaceValue, "workspace", path));
		}
		if (gitValue != null)
			return PackageSource.Git(requiredString(gitValue, "git", path), requiredField(table, "rev", path));
		if (registryValue != null)
			return PackageSource.Registry(requiredString(registryValue, "registry", path), name,
				requiredField(table, "version", path));
		return PackageSource.Haxelib(requiredString(haxelibValue, "haxelib", path),
			requiredField(table, "version", path));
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

	static function requiredField(table:JsonObject, field:String, path:String):String
		return requiredString(JsonValues.get(table, field), field, path);

	static function requiredString(value:Null<JsonValue>, field:String, path:String):String {
		var text = value?.asText();
		if (text == null || text.isEmpty())
			throw new InternalError('$path requires a non-empty "$field" string');
		return text;
	}
}
