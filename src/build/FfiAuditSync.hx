package build;

import std.text.StringBuilder;
import build.WorkspaceManifest;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.TextDigest;
import haxe.crypto.Sha256;
import platform.ProcessRunner;
import project.FfiManifest.ResolvedFfiAudit;
import project.LogicalPath;
import project.MissingPath;
import project.PackageManifest;
import project.ResolvedProject;
import std.fs.Files;
import sys.FileSystem;
import sys.io.File;

typedef DiscoveredFfiPackage = {
	final name:String;
	final root:String;
	final manifestPath:String;
	final ffiInterfaces:Array<String>;
	final ffiAudits:Array<ResolvedFfiAudit>;
}

typedef PlannedFfiAudit = {
	final audit:ResolvedFfiAudit;
	final dependencyHxi:Array<String>;
}

typedef FfiSyncOptions = {
	final check:Bool;
	final force:Bool;
	final ?quiet:Bool;
	final ?displayPath:(String) -> String;
}

typedef FfiSyncEntryStatus = {
	final output:String;
	final status:String;
	final ?reason:String;
}

typedef FfiSyncResult = {
	final updated:Int;
	final upToDate:Int;
	final stale:Int;
	final entries:Array<FfiSyncEntryStatus>;
}

private typedef IncludeDirective = {
	final path:String;
	final quoted:Bool;
}

/**
 * Content-hashed `.hxi` sync engine for declarative `[[ffi.audit]]` entries in `haxeon.toml`.
 *
 * Computes a machine-independent SHA-256 over each entry's audit configuration, the recursive closure of local
 * `#include`d C headers, and its dependency `.hxi` bodies (~1-2 ms, zero `clang` cost). When the output `.hxi`
 * carries a matching `// @hxi-inputs-sha256: <hex>` stamp, regeneration is skipped immediately.
 *
 * The hash names files relative to the package, as the workspace spells them (`LogicalPath`): a dependency directory that is a
 * symlink hashes as the real directory does in another checkout. Only comparisons of two paths follow symlinks.
 */
class FfiAuditSync {
	public static inline final STAMP_PREFIX = "// @hxi-inputs-sha256: ";
	static inline final HASH_VERSION = "hxi-inputs-v1";

	@:processWide("whether clang is on PATH for this process, checked lazily only when an .hxi is stale")
	static var cachedClangAvailable:Null<Bool> = null;

	/** Reads a valid 64-hex `// @hxi-inputs-sha256:` stamp from the leading comment lines of an `.hxi` file. */
	public static function readStamp(content:String):Null<String> {
		var lines = content.split("\n"),
			limit = lines.length < 16 ? lines.length : 16;
		for (i in 0...limit) {
			var line = StringTools.trim(lines[i]);
			if (line.isEmpty())
				continue;
			if (StringTools.startsWith(line, STAMP_PREFIX)) {
				var hex = StringTools.trim(line.removePrefix(STAMP_PREFIX));
				return ~/^[0-9a-f]{64}$/.match(hex) ? hex : null;
			}
			if (!StringTools.startsWith(line, "//"))
				break;
		}
		return null;
	}

	/** Removes any `// @hxi-inputs-sha256:` stamp line from `.hxi` text so downstream hashes track ABI bodies. */
	public static function stripStamp(content:String):String {
		var output = new StringBuilder(),
			lines = content.split("\n");
		for (i in 0...lines.length) {
			var trimmed = StringTools.trim(lines[i]);
			if (StringTools.startsWith(trimmed, STAMP_PREFIX))
				continue;
			output.append(lines[i]);
			if (i + 1 < lines.length)
				output.append("\n");
		}
		return output.toString();
	}

	/**
	 * Collects the root C header and every reachable local `#include`d header in deterministic DFS pre-order, each once, by the
	 * first `LogicalPath` that reaches it.
	 */
	public static function collectLocalHeaders(rootHeader:String, includes:Array<String>):Array<String> {
		if (!FileSystem.exists(rootHeader) || FileSystem.isDirectory(rootHeader))
			throw new InternalError(MissingPath.describe("FFI audit header", rootHeader));
		var resolvedIncludes:Array<String> = [];
		for (dir in includes)
			if (FileSystem.exists(dir) && FileSystem.isDirectory(dir))
				resolvedIncludes.push(LogicalPath.absolute(dir));
		var visited = new Map<String, Bool>(),
			ordered:Array<String> = [];
		function visit(filePath:String):Void {
			var identity = LogicalPath.identity(filePath);
			if (visited.exists(identity))
				return;
			visited.set(identity, true);
			ordered.push(filePath);
			var text = File.getContent(filePath),
				currentDir = Paths.directory(filePath);
			for (inc in extractIncludes(text)) {
				var resolved = resolveInclude(inc, currentDir, resolvedIncludes);
				if (resolved != null)
					visit(resolved);
			}
		}
		visit(LogicalPath.absolute(rootHeader));
		return ordered;
	}

	/**
	 * Computes the deterministic, machine-independent SHA-256 over an audit entry's configuration, its recursive
	 * local C header closure, and the stripped bodies of `resolvedDependencyHxi`.
	 */
	public static function computeInputHash(audit:ResolvedFfiAudit, resolvedDependencyHxi:Array<String>):String {
		var buf = new StringBuilder();
		buf.append(HASH_VERSION);
		buf.append("\nprofile=");
		buf.append(audit.config.profile);
		buf.append("\nlibrary=");
		buf.append(audit.config.library ?? "");
		buf.append("\ninterface=");
		buf.append(audit.config.interfaceName ?? "");
		buf.append("\nsourceLabel=");
		buf.append(normalizeSlashes(audit.sourceLabel));
		buf.append("\ntargets=");
		buf.append(audit.config.targets.join(","));
		buf.append("\ndepends=");
		buf.append(audit.config.depends.join(","));
		buf.append("\ndefines=");
		buf.append(audit.config.defines.join("\x1f"));
		var excludedKeys = [for (excluded in audit.excludeHeaders) relativeKey(audit.packageRoot, excluded)];
		excludedKeys.sort(Reflect.compare);
		buf.append("\nexcludeHeaders=");
		buf.append(excludedKeys.join(","));
		buf.append("\n");
		for (headerPath in collectLocalHeaders(audit.header, audit.includes)) {
			var bytes = File.getBytes(headerPath);
			buf.append("header:");
			buf.append(relativeKey(audit.packageRoot, headerPath));
			buf.append(":");
			buf.append('${bytes.length}');
			buf.append(":");
			buf.append(Sha256.make(bytes).toHex());
			buf.append("\n");
		}
		for (depPath in resolvedDependencyHxi) {
			if (!FileSystem.exists(depPath) || FileSystem.isDirectory(depPath))
				throw new InternalError(MissingPath.describe("FFI audit dependency HXI", depPath));
			var body = stripStamp(File.getContent(depPath));
			buf.append("dep:");
			buf.append(relativeKey(audit.packageRoot, depPath));
			buf.append(":");
			buf.append(TextDigest.sha256(body));
			buf.append("\n");
		}
		return TextDigest.sha256(buf.toString());
	}

	/** Discovers a project and all its transitive local path/workspace dependencies without requiring outputs to exist. */
	public static function discoverFromProject(manifestPath:String):Array<DiscoveredFfiPackage> {
		var visited = new Map<String, Bool>(),
			result:Array<DiscoveredFfiPackage> = [];
		collectManifestGraph(manifestPath, visited, result);
		return result;
	}

	/** Discovers all projects and members of a workspace file and their transitive local path/workspace dependencies. */
	public static function discoverFromWorkspace(workspacePath:String):Array<DiscoveredFfiPackage> {
		var workspace = WorkspaceManifest.load(workspacePath),
			visited = new Map<String, Bool>(),
			result:Array<DiscoveredFfiPackage> = [];
		for (manifestPath in workspace.manifestPaths())
			collectManifestGraph(manifestPath, visited, result);
		return result;
	}

	/** Builds a deduplicated, topologically sorted audit plan from already-resolved projects (fast build hook). */
	public static function planFromResolvedProjects(projects:Array<ResolvedProject>):Array<PlannedFfiAudit> {
		var seen = new Map<String, Bool>(),
			packages:Array<DiscoveredFfiPackage> = [];
		for (project in projects)
			for (pkg in project.packages.packages) {
				var key = LogicalPath.identity(pkg.manifestPath);
				if (seen.exists(key))
					continue;
				seen.set(key, true);
				var allInterfaces:Array<String> = [];
				if (pkg.manifest.ffi != null)
					for (entry in pkg.manifest.ffi.interfaces)
						allInterfaces.push(LogicalPath.resolve(pkg.logicalRoot, entry.path));
				packages.push({
					name: pkg.name,
					root: pkg.logicalRoot,
					manifestPath: pkg.manifestPath,
					ffiInterfaces: allInterfaces,
					ffiAudits: pkg.ffiAudits
				});
			}
		return plan(packages);
	}

	/** Resolves auto-discovered `dependencyHxi` paths and topologically orders all `[[ffi.audit]]` entries. */
	public static function plan(packages:Array<DiscoveredFfiPackage>):Array<PlannedFfiAudit> {
		var audits:Array<ResolvedFfiAudit> = [],
			seenOutputs = new Map<String, Bool>(),
			interfaceToHxi = new Map<String, String>(),
			hxiToDepends = new Map<String, Array<String>>();

		for (pkg in packages) {
			for (audit in pkg.ffiAudits) {
				var outKey = LogicalPath.identity(audit.output);
				if (seenOutputs.exists(outKey))
					continue;
				seenOutputs.set(outKey, true);
				audits.push(audit);
				interfaceToHxi.set(audit.interfaceName(), audit.output);
				hxiToDepends.set(outKey, audit.config.depends.copy());
			}
		}
		if (audits.length == 0)
			return [];

		// Also index static `.hxi` interfaces declared via `[ffi] interfaces` so `depends` can auto-discover them.
		for (pkg in packages)
			for (ifacePath in pkg.ffiInterfaces) {
				var key = LogicalPath.identity(ifacePath);
				if (hxiToDepends.exists(key) || !FileSystem.exists(ifacePath) || FileSystem.isDirectory(ifacePath))
					continue;
				var info = readHxiHeaderInfo(File.getContent(ifacePath));
				if (info != null) {
					if (!interfaceToHxi.exists(info.name))
						interfaceToHxi.set(info.name, ifacePath);
					hxiToDepends.set(key, info.depends);
				}
			}

		// Resolve explicit + auto-discovered dependency `.hxi` files for each audit entry.
		var rawPlanned:Array<PlannedFfiAudit> = [];
		for (audit in audits) {
			var resolvedDeps:Array<String> = [],
				seenDep = new Map<String, Bool>(),
				selfOut = LogicalPath.identity(audit.output);
			function addDep(path:String):Void {
				var k = LogicalPath.identity(path);
				if (k == selfOut || seenDep.exists(k))
					return;
				seenDep.set(k, true);
				resolvedDeps.push(path);
			}
			for (explicitDep in audit.dependencyHxi)
				addDep(explicitDep);

			if (audit.config.depends.length > 0) {
				var visitedIface = new Map<String, Bool>();
				function addByInterface(ifaceName:String):Void {
					if (visitedIface.exists(ifaceName))
						return;
					visitedIface.set(ifaceName, true);
					var hxiPath = interfaceToHxi.get(ifaceName);
					if (hxiPath == null)
						return;
					var transitive = hxiToDepends.get(LogicalPath.identity(hxiPath));
					if (transitive != null)
						for (parent in transitive)
							addByInterface(parent);
					addDep(hxiPath);
				}
				for (depName in audit.config.depends)
					addByInterface(depName);
			}
			rawPlanned.push({audit: audit, dependencyHxi: resolvedDeps});
		}

		// Topologically sort entries so upstream `.hxi` outputs are synced before downstream dependents.
		var count = rawPlanned.length,
			outputToIndex = new Map<String, Int>(),
			ifaceToIndex = new Map<String, Int>();
		for (i in 0...count) {
			outputToIndex.set(LogicalPath.identity(rawPlanned[i].audit.output), i);
			ifaceToIndex.set(rawPlanned[i].audit.interfaceName(), i);
		}
		var dependents:Array<Array<Int>> = [for (_ in 0...count) []],
			inDegree:Array<Int> = [for (_ in 0...count) 0];
		for (i in 0...count) {
			var addedEdge = new Map<Int, Bool>();
			function addPrereq(prereq:Null<Int>):Void {
				if (prereq == null || prereq == i || addedEdge.exists(prereq))
					return;
				addedEdge.set(prereq, true);
				dependents[prereq].push(i);
				inDegree[i]++;
			}
			for (depPath in rawPlanned[i].dependencyHxi)
				addPrereq(outputToIndex.get(LogicalPath.identity(depPath)));
			for (depIface in rawPlanned[i].audit.config.depends)
				addPrereq(ifaceToIndex.get(depIface));
		}

		var ready:Array<Int> = [for (i in 0...count) if (inDegree[i] == 0) i];
		function comparePlanned(a:Int, b:Int):Int {
			var pkgCmp = Reflect.compare(rawPlanned[a].audit.packageName, rawPlanned[b].audit.packageName);
			return pkgCmp != 0 ? pkgCmp : Reflect.compare(rawPlanned[a].audit.output, rawPlanned[b].audit.output);
		}
		var sorted:Array<PlannedFfiAudit> = [];
		while (ready.length > 0) {
			ready.sort(comparePlanned);
			var next = ready.shift();
			if (next == null)
				break;
			sorted.push(rawPlanned[next]);
			for (dep in dependents[next]) {
				inDegree[dep]--;
				if (inDegree[dep] == 0)
					ready.push(dep);
			}
		}
		if (sorted.length != count)
			throw new InternalError("Cyclic [[ffi.audit]] dependencies detected across packages");
		return sorted;
	}

	/** Builds the `haxeon ffi audit` arguments for one planned entry with its content-hash stamp. */
	public static function auditArguments(planned:PlannedFfiAudit, inputsSha256:String):Array<String> {
		var audit = planned.audit,
			config = audit.config,
			args:Array<String> = [];
		for (target in config.targets)
			args.push('--target=$target');
		args.push('--profile=${config.profile}');
		if (config.library != null)
			args.push('--library=${config.library}');
		if (config.interfaceName != null)
			args.push('--interface=${config.interfaceName}');
		for (dep in config.depends)
			args.push('--depends=$dep');
		for (depHxi in planned.dependencyHxi)
			args.push('--dependency-hxi=$depHxi');
		for (inc in audit.includes)
			args.push('--include=$inc');
		for (excluded in audit.excludeHeaders)
			args.push('--exclude-header=$excluded');
		for (define in config.defines)
			args.push('--define=$define');
		args.push('--source-label=${audit.sourceLabel}');
		args.push('--inputs-sha256=$inputsSha256');
		// The auditor replaces the file by a rename: the one a symlink names, not the link.
		args.push('--output=${LogicalPath.identity(audit.output)}');
		args.push(audit.header);
		return args;
	}

	/**
	 * Executes `sync` (or `--check`) over a topologically sorted plan.
	 * Only invokes `runAudit` for entries whose `.hxi` is missing, unstamped, or has a mismatched input hash
	 * (or all entries when `options.force` is true).
	 */
	public static function sync(planned:Array<PlannedFfiAudit>, options:FfiSyncOptions,
			runAudit:(Array<String>) -> Int):FfiSyncResult {
		var updated = 0,
			upToDate = 0,
			stale = 0,
			entries:Array<FfiSyncEntryStatus> = [],
			display = options.displayPath ?? (p -> p),
			quiet = options.quiet == true;

		for (item in planned) {
			var audit = item.audit,
				outputPath = audit.output,
				shown = display(outputPath),
				expectedHash:Null<String> = null,
				missingDepReason:Null<String> = null;
			try {
				expectedHash = computeInputHash(audit, item.dependencyHxi);
			} catch (error:InternalError) {
				if (options.check)
					missingDepReason = error.message;
				else
					throw error;
			}
			var reason:Null<String> = null;
			if (missingDepReason != null) {
				reason = missingDepReason;
			} else if (!FileSystem.exists(outputPath)) {
				reason = "missing";
			} else if (!options.force) {
				var existingStamp = readStamp(File.getContent(outputPath));
				if (existingStamp == null)
					reason = "missing @hxi-inputs-sha256 stamp";
				else if (existingStamp != expectedHash)
					reason = "inputs changed";
			} else {
				reason = "forced";
			}

			if (reason == null) {
				upToDate++;
				entries.push({output: outputPath, status: "up-to-date"});
				continue;
			}

			if (options.check) {
				stale++;
				entries.push({output: outputPath, status: "stale", reason: reason});
				if (!quiet)
					Sys.stderr().writeString('stale: $shown ($reason; run "haxeon ffi sync" to update)\n');
				continue;
			}

			if (expectedHash == null)
				throw new InternalError(missingDepReason ?? 'Failed to compute input digest for $shown');
			Files.createDirectory(Paths.directory(outputPath)).unwrap();
			var status = runAudit(auditArguments(item, expectedHash));
			if (status != 0)
				throw new InternalError('FFI audit failed for ${display(audit.header)} -> $shown (exit $status)');
			updated++;
			entries.push({output: outputPath, status: "updated", reason: reason});
		}
		return {
			updated: updated,
			upToDate: upToDate,
			stale: stale,
			entries: entries
		};
	}

	/** Whether `clang` is available on PATH (checked lazily and cached per process). */
	public static function isClangAvailable():Bool {
		if (cachedClangAvailable != null)
			return cachedClangAvailable;
		var available = try {
			ProcessRunner.capture("clang", ["--version"]).status == 0;
		} catch (_:Exception) false;
		cachedClangAvailable = available;
		return available;
	}

	static function collectManifestGraph(manifestPath:String, visited:Map<String, Bool>,
			result:Array<DiscoveredFfiPackage>):Void {
		var resolvedManifest = LogicalPath.absolute(manifestPath);
		if (!FileSystem.exists(resolvedManifest) || FileSystem.isDirectory(resolvedManifest))
			throw new InternalError('Project file not found: $manifestPath');
		var identity = LogicalPath.identity(resolvedManifest);
		if (visited.exists(identity))
			return;
		visited.set(identity, true);

		var root = LogicalPath.naming(Paths.directory(identity), Paths.directory(resolvedManifest)),
			manifest = PackageManifest.parse(resolvedManifest, File.getContent(resolvedManifest)),
			ffiInterfaces:Array<String> = [],
			ffiAudits:Array<ResolvedFfiAudit> = [];
		if (manifest.ffi != null) {
			for (entry in manifest.ffi.interfaces)
				ffiInterfaces.push(LogicalPath.resolve(root, entry.path));
			for (auditConfig in manifest.ffi.audits)
				ffiAudits.push(ResolvedFfiAudit.resolve(manifest.packageName, root, resolvedManifest, auditConfig));
		}
		result.push({
			name: manifest.packageName,
			root: root,
			manifestPath: resolvedManifest,
			ffiInterfaces: ffiInterfaces,
			ffiAudits: ffiAudits
		});

		// Follow workspace members declared inside haxeon.toml.
		var workspaceMembers = new Map<String, String>();
		for (workspacePath in manifest.workspace) {
			var memberRoot = LogicalPath.resolve(root, workspacePath),
				memberManifest = PackageManifest.find(memberRoot);
			if (memberManifest != null && FileSystem.exists(memberManifest)) {
				var parsedMember = PackageManifest.parse(memberManifest, File.getContent(memberManifest));
				workspaceMembers.set(parsedMember.packageName, memberManifest);
				collectManifestGraph(memberManifest, visited, result);
			}
		}

		// Follow local path and workspace dependencies.
		var depNames = [for (name in manifest.dependencies.keys()) name];
		depNames.sort(Reflect.compare);
		for (depName in depNames) {
			var dep = manifest.dependencies.get(depName);
			if (dep == null)
				continue;
			switch dep.source {
				case project.sources.PackageSource.Path(relPath) | project.sources.PackageSource.Workspace(relPath):
					var target = LogicalPath.resolve(root, relPath),
						depManifest = FileSystem.exists(target) && FileSystem.isDirectory(target)
							? PackageManifest.find(target) : target;
					if (depManifest != null && FileSystem.exists(depManifest) && !FileSystem.isDirectory(depManifest))
						collectManifestGraph(depManifest, visited, result);
				case _:
					var memberManifest = workspaceMembers.get(dep.id.name);
					if (memberManifest != null)
						collectManifestGraph(memberManifest, visited, result);
			}
		}
	}

	/** Extracts all `#include "..."` and `#include <...>` directives while skipping C line and block comments. */
	static function extractIncludes(source:String):Array<IncludeDirective> {
		var result:Array<IncludeDirective> = [], inBlockComment = false;
		for (line in source.split("\n")) {
			var cleaned = stripLineComments(line, inBlockComment);
			inBlockComment = cleaned.inBlockComment;
			var trimmed = StringTools.trim(cleaned.text);
			if (StringTools.startsWith(trimmed, "#")) {
				var rest = StringTools.trim(trimmed.removePrefix("#"));
				if (StringTools.startsWith(rest, "include")) {
					var after = rest.removePrefix("include");
					if (after.isEmpty() || isIncludeBoundary(after.codePointAt(after.startIndex()))) {
						var arg = StringTools.trim(after),
							quoted = StringTools.startsWith(arg, "\"");
						if (quoted || StringTools.startsWith(arg, "<")) {
							var close = arg.removePrefix(quoted ? "\"" : "<").splitOnce(quoted ? "\"" : ">");
							if (close != null && !close.before.isEmpty())
								result.push({path: close.before, quoted: quoted});
						}
					}
				}
			}
		}
		return result;
	}

	static function isIncludeBoundary(code:Null<Int>):Bool
		return code == " ".code || code == "\t".code || code == "\"".code || code == "<".code;

	static function stripLineComments(line:String, inBlockComment:Bool):{text:String, inBlockComment:Bool} {
		var out = new StringBuilder(), rest = line, inBlock = inBlockComment;
		while (!rest.isEmpty()) {
			if (inBlock) {
				var close = rest.splitOnce("*/");
				if (close == null)
					return {text: out.toString(), inBlockComment: true};
				inBlock = false;
				rest = close.after;
				out.append(" ");
				continue;
			}
			var lineComment = rest.find("//"), block = rest.find("/*");
			if (block != null && (lineComment == null || block.isBefore(lineComment))) {
				out.append(rest.slice(rest.startIndex(), block));
				inBlock = true;
				rest = rest.slice(rest.indexAfter(rest.indexAfter(block)));
				continue;
			}
			out.append(lineComment == null ? rest : rest.slice(rest.startIndex(), lineComment));
			break;
		}
		return {text: out.toString(), inBlockComment: inBlock};
	}

	static function resolveInclude(directive:IncludeDirective, currentDir:String,
			includes:Array<String>):Null<String> {
		if (directive.quoted) {
			var local = LogicalPath.resolve(currentDir, directive.path);
			if (FileSystem.exists(local) && !FileSystem.isDirectory(local))
				return local;
		}
		for (dir in includes) {
			var candidate = LogicalPath.resolve(dir, directive.path);
			if (FileSystem.exists(candidate) && !FileSystem.isDirectory(candidate))
				return candidate;
		}
		return null;
	}

	/** Lightweight reader of `interface Name ... @depends("A", "B") {` from an existing `.hxi` file. */
	static function readHxiHeaderInfo(content:String):Null<{name:String, depends:Array<String>}> {
		var brace = content.splitOnce("{");
		var header = brace != null && !brace.before.isEmpty() ? brace.before : content;
		var nameMatch = ~/\binterface\s+([A-Za-z_][A-Za-z0-9_]*)/;
		if (!nameMatch.match(header))
			return null;
		var name = nameMatch.matched(1),
			depends:Array<String> = [],
			depMatch = ~/@depends\s*\(([^)]*)\)/;
		if (depMatch.match(header)) {
			var raw = depMatch.matched(1),
				strRegex = ~/"([^"]+)"/g,
				cursor = raw;
			while (strRegex.match(cursor)) {
				depends.push(strRegex.matched(1));
				cursor = strRegex.matchedRight();
			}
		}
		return {name: name, depends: depends};
	}

	static function normalizeSlashes(path:String):String
		return StringTools.replace(Paths.normalize(path), "\\", "/");

	/** Machine-independent forward-slash relative path from `baseDir` to `targetPath`, by their text: symlinks are not followed. */
	public static function relativeKey(baseDir:String, targetPath:String):String {
		var from = normalizeSlashes(baseDir).split("/").filter(s -> !s.isEmpty()),
			to = normalizeSlashes(targetPath).split("/").filter(s -> !s.isEmpty()),
			common = 0;
		while (common < from.length && common < to.length && from[common] == to[common])
			common++;
		var parts:Array<String> = [];
		for (_ in common...from.length)
			parts.push("..");
		for (i in common...to.length)
			parts.push(to[i]);
		return parts.length == 0 ? "." : parts.join("/");
	}
}
