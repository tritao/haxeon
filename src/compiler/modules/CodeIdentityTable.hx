package compiler.modules;

import compiler.compilation.CompilationContext;
import compiler.core.DiskFiles;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.StdlibNames;
import compiler.core.TextDigest;
import runtime.ValueText;
import std.text.Format;
import std.text.StringBuilder;

/**
 * Code identities for the program being compiled, published to the running program through the stdlib module
 * `std.build.CodeIdentityTable`.
 *
 * The identity of a module is a hash of its own source, the identities of the modules it imports (so, transitively, of its
 * whole dependency closure) and the compiler salt. Import cycles are condensed first: every module of a cycle shares one
 * identity, made from all their sources. It is a function of sources alone, so clean and incremental builds agree.
 *
 * The table is one generated literal in one module, rewritten on every compile whose identities changed. That module is
 * the only thing the incremental compiler sees change; nothing that merely reads an identity needs retyping.
 */
class CodeIdentityTable {
	static inline final BEGIN = "/*IDENTITY-BEGIN*/";
	static inline final END = "/*IDENTITY-END*/";

	/** Refreshes the generated table if the program reaches it (a program that never reads identities pays nothing). */
	public static function refresh(context:CompilationContext, names:Array<String>,
			rollback:Map<String, ModuleState>):Void {
		if (names.indexOf(StdlibNames.CODE_IDENTITY_TABLE) < 0)
			return;
		var modules = context.state.modules;
		var state = modules.get(StdlibNames.CODE_IDENTITY_TABLE);
		if (state == null)
			return;
		var salt = context.identitySalt();
		var computed = identities(modules, names, salt);
		dumpGraph(modules, names, computed);
		var text = render(state.source.text, computed);
		if (text == state.source.text)
			return;
		state = context.state.writableState(StdlibNames.CODE_IDENTITY_TABLE, rollback);
		state.render(new SourceFile(state.source.path, text, state.source.isStandardLibrarySource,
			state.source.physicalPath));
		context.parse(state);
		context.moduleAnalyzer.addTypeDependencies(state);
	}

	/**
	 * Diagnostics for `haxeon identity-path`: when `HAXEON_IDENTITY_GRAPH` names a file, the import graph the identities were made
	 * from is written there, one module per line: `name`, a tab, then its imports separated by commas.
	 */
	static function dumpGraph(modules:Map<String, ModuleState>, names:Array<String>,
			computed:Map<String, String>):Void {
		var path = HostEnv.variable("HAXEON_IDENTITY_GRAPH");
		if (path == null || path == "")
			return;
		var lines:Array<String> = [];
		var members = [for (name in computed.keys()) name];
		std.Comparison.sort(members);
		for (name in members) {
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('Missing module "$name" while writing the identity graph');
			var imports = [for (dependency in state.dependencies) if (computed.exists(dependency)) dependency];
			std.Comparison.sort(imports);
			lines.push(name + "\t" + imports.join(","));
		}
		DiskFiles.writeText(path, lines.join("\n") + "\n");
	}

	/** `template` with the text between the markers replaced by the table literal. */
	public static function render(template:String, identities:Map<String, String>):String {
		var opened = template.splitOnce(BEGIN), begin = template.find(BEGIN), end = template.find(END);
		if (opened == null || begin == null || end == null || end.isBefore(begin))
			throw new InternalError('Module "${StdlibNames.CODE_IDENTITY_TABLE}" has no identity markers');
		var names = [for (name in identities.keys()) name];
		std.Comparison.sort(names);
		var lines = new StringBuilder();
		for (name in names) {
			lines.append(name);
			lines.append("\\t");
			lines.append(ValueText.of(identities.get(name)));
			lines.append("\\n");
		}
		return opened.before + BEGIN + '"' + lines.toString() + '"' + template.slice(end);
	}

	/**
	 * The identity of each source module in `names`. The generated table module itself is excluded, and edges to it are ignored.
	 * So is a module no file is behind (`ModuleState.isSourceFile`), which has no source to identify.
	 */
	public static function identities(modules:Map<String, ModuleState>, names:Array<String>,
			salt:String):Map<String, String> {
		var known:Map<String, Bool> = [], edges:Map<String, Array<String>> = [];
		var members = [for (name in names) {
			var state = modules.get(name);
			if (name != StdlibNames.CODE_IDENTITY_TABLE && state != null && state.isSourceFile())
				name;
		}];
		std.Comparison.sort(members);
		for (name in members)
			known.set(name, true);
		for (name in members) {
			var targets:Array<String> = [];
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('Missing module "$name" while building the identity graph');
			for (dependency in state.dependencies)
				if (known.exists(dependency) && targets.indexOf(dependency) < 0)
					targets.push(dependency);
			std.Comparison.sort(targets);
			edges.set(name, targets);
		}
		// Tarjan's strongly connected components, iteratively (a module graph can be thousands deep). A component completes
		// after every component it depends on, so its identity can be made the moment it completes.
		var index:Map<String, Int> = [],
			low:Map<String, Int> = [],
			onStack:Map<String, Bool> = [],
			stack:Array<String> = [];
		var componentOf:Map<String, String> = [], result:Map<String, String> = [];
		var counter = 0;
		for (root in members) {
			if (index.exists(root))
				continue;
			var frames:Array<String> = [root], cursors:Array<Int> = [0];
			index.set(root, counter);
			low.set(root, counter);
			counter++;
			stack.push(root);
			onStack.set(root, true);
			while (frames.length > 0) {
				var top = frames.length - 1, current = frames[top];
				var targets = edges.get(current);
				if (targets == null)
					throw new InternalError('Missing module edges for "$current"');
				if (cursors[top] < targets.length) {
					var next = targets[cursors[top]++];
					if (!index.exists(next)) {
						index.set(next, counter);
						low.set(next, counter);
						counter++;
						stack.push(next);
						onStack.set(next, true);
						frames.push(next);
						cursors.push(0);
					} else if (onStack.exists(next))
						low.set(current, Math.trunc(Math.min(requiredIndex(low, current), requiredIndex(index, next))));
				} else {
					if (requiredIndex(low, current) == requiredIndex(index, current)) {
						var component:Array<String> = [];
						while (true) {
							var member = stack.pop();
							if (member == null)
								throw new InternalError('Identity graph SCC stack underflow for "$current"');
							onStack.remove(member);
							component.push(member);
							if (member == current)
								break;
						}
						std.Comparison.sort(component);
						var identity = componentIdentity(modules, edges, component, componentOf, salt);
						for (member in component) {
							componentOf.set(member, identity);
							result.set(member, identity);
						}
					}
					frames.pop();
					cursors.pop();
					if (frames.length > 0) {
						var parent = frames[frames.length - 1];
						low.set(parent, Math.trunc(Math.min(requiredIndex(low, parent), requiredIndex(low, current))));
					}
				}
			}
		}
		return result;
	}

	static function componentIdentity(modules:Map<String, ModuleState>, edges:Map<String, Array<String>>,
			component:Array<String>,
			done:Map<String, String>, salt:String):String {
		var inside:Map<String, Bool> = [];
		for (member in component)
			inside.set(member, true);
		var text = new StringBuilder(), outside:Map<String, Bool> = [];
		text.append(salt);
		for (member in component) {
			text.append("\nmodule " + member + " " + requiredState(modules, member).source.strongHash());
			for (target in requiredEdges(edges, member))
				if (!inside.exists(target))
					outside.set(requiredIdentity(done, target), true);
		}
		var dependencies = [for (identity in outside.keys()) identity];
		std.Comparison.sort(dependencies);
		for (identity in dependencies)
			text.append("\nneeds " + identity);
		return TextDigest.sha256(text.toString()).utf8Bytes().slice(0, 32);
	}

	static function requiredState(source:Map<String, ModuleState>, name:String):ModuleState {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Identity graph is missing module "$name"');
		return value;
	}

	static function requiredEdges(source:Map<String, Array<String>>, name:String):Array<String> {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Identity graph is missing edges for "$name"');
		return value;
	}

	static function requiredIdentity(source:Map<String, String>, name:String):String {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Identity graph is missing completed dependency "$name"');
		return value;
	}

	static function requiredIndex(source:Map<String, Int>, name:String):Int {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Identity graph is missing an index for "$name"');
		return value;
	}

	@:processWide("the compiler's own version, which does not change while the process runs")
	static var cachedVersion:Null<String>;

	/**
	 * A fingerprint of the running compiler: the build id linked into one built ahead of time, else the identity recorded beside
	 * its program (`TextDigest.PROGRAM_IDENTITY_SUFFIX`), else its program file, or its source tree when it runs from source (`haxe --run`).
	 * Computed once per process.
	 */
	public static function compilerVersion():String {
		var known = cachedVersion;
		if (known != null)
			return known;
		#if hl
		// An executable is tens of megabytes, too much to read at every start only to know it.
		var linked = std.process.ProgramIdentity.linked();
		if (linked != null) {
			var version:String = linked;
			if (version.byteLength() > 32)
				version = version.utf8Bytes().slice(0, 32);
			known = version;
			cachedVersion = version;
			return version;
		}
		#end
		var program = HostEnv.programPath(), hashes = [];
		try {
			if (DiskFiles.exists(program + TextDigest.PROGRAM_IDENTITY_SUFFIX))
				hashes.push("identity:" + DiskFiles.readText(program + TextDigest.PROGRAM_IDENTITY_SUFFIX));
			else if (program.endsWith(".hx")) {
				var root = Paths.directory(program);
				while (root.byteLength() > 1 && Paths.withoutDirectory(root) != "compiler")
					root = Paths.directory(root);
				hashTree(root, hashes);
			} else {
				// A module is megabytes, which a hash in Haxe would read at every start: the runtime's checksum reads it in pieces.
				var sum = compiler.query.QueryStore.SegmentChecksum.ofFile(program);
				hashes.push(sum == null ? "unreadable:" + program : DiskFiles.size(program) + ":"
					+ Format.hex(sum.first, 8).toUpperCase() + Format.hex(sum.second, 8).toUpperCase());
			}
		} catch (_:Exception) {
			hashes.push("unreadable:" + program);
		}
		known = TextDigest.sha256(hashes.join("\n")).utf8Bytes().slice(0, 32);
		cachedVersion = known;
		return known;
	}

	static function hashTree(directory:String, into:Array<String>):Void {
		var entries = DiskFiles.readDirectory(directory);
		std.Comparison.sort(entries);
		for (entry in entries) {
			var path = directory + "/" + entry;
			if (DiskFiles.isDirectory(path))
				hashTree(path, into);
			else if (entry.endsWith(".hx"))
				into.push(entry + " " + SourceFile.hashBytes(DiskFiles.readBytes(path)));
		}
	}
}
