package build.native;

import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import compiler.core.Diagnostic.CompileError;
import compiler.core.HxonParser;
import compiler.core.HxonParser.HxonBlock;
import compiler.core.HxonParser.HxonField;
import compiler.core.HxonParser.HxonFile;
import compiler.core.HxonParser.HxonImport;
import compiler.core.HxonParser.HxonTerm;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import std.hxon.HxonDialect;
import std.process.Environment;
import std.regex.Regex;
import std.text.StringBuilder;
import std.text.TextCursor;

/** One resolved native target from a `native.hxon` build file, with active `when` overlays applied. */
typedef NativeHxonTarget = {
	final name:String;
	final id:Null<String>;
	final kind:String;
	final output:String;
	final cStd:Null<String>;
	final cxxStd:Null<String>;
	final visibility:String;
	final enabled:Bool;
	final sources:Array<String>;
	final includes:Array<String>;
	final publicIncludes:Array<String>;
	final defines:Array<String>;
	final publicDefines:Array<String>;
	final cflags:Array<String>;
	final cxxflags:Array<String>;
	final ldflags:Array<String>;
	final sysLibs:Array<String>;
	final pkgConfig:Array<String>;
	final deps:Array<String>;
	final packageDeps:Array<String>;
	final staticSymbols:Null<String>;
}

private enum EvalValue {
	VNumber(value:Float);
	VText(value:String);
	VBool(value:Bool);
	VNull;
	VList(items:Array<EvalValue>);
}

private class EvalScope {
	public final file:SourceFile;
	public final bindings:Map<String, HxonField> = [];
	public final outer:Null<EvalScope>;

	public function new(file:SourceFile, locals:Array<HxonField>, outer:Null<EvalScope>) {
		this.file = file;
		this.outer = outer;
		for (local in locals)
			bindings.set(local.name, local);
	}

	public function lookup(name:String):Null<{field:HxonField, scope:EvalScope}> {
		var found = bindings.get(name);
		if (found != null)
			return {field: found, scope: this};
		return outer == null ? null : outer.lookup(name);
	}
}

/**
 * Parsed and evaluated `native.hxon` build graph for one package directory.
 *
 * Uses `compiler.core.HxonParser` directly so `build.*` stays independent of optional packages (`std.document`/`std.schema`)
 * while adhering strictly to `schemas/native.schema.hxon`.
 */
class NativeHxonModel {
	static final VALID_KINDS = ["shared", "static", "executable", "stamp"];
	static final VALID_VISIBILITY = ["default", "hidden"];
	static final TARGET_FIELDS = [
		"kind", "output", "c_std", "cxx_std", "visibility", "sources", "includes", "public_includes", "defines",
		"public_defines", "cflags", "cxxflags", "ldflags", "sys_libs", "pkg_config", "deps", "package_deps",
		"static_symbols", "enabled"
	];
	static final WHEN_FIELDS = [
		"match", "kind", "sources", "remove_sources", "includes", "public_includes", "defines", "public_defines",
		"cflags", "cxxflags", "ldflags", "sys_libs", "pkg_config", "deps", "package_deps", "static_symbols"
	];

	public final file:String;
	public final sourceRoot:String;
	public final hxonFiles:Array<String>;
	public final targets:Array<NativeHxonTarget>;
	final byName:Map<String, NativeHxonTarget> = [];
	final byId:Map<String, NativeHxonTarget> = [];

	function new(file:String, sourceRoot:String, hxonFiles:Array<String>, targets:Array<NativeHxonTarget>) {
		this.file = file;
		this.sourceRoot = sourceRoot;
		this.hxonFiles = hxonFiles;
		this.targets = targets;
		for (target in targets) {
			byName.set(target.name, target);
			if (target.id != null)
				byId.set(target.id, target);
		}
	}

	/** Loads, validates, and evaluates `hxonPath` for `environment` and `compilerKind`. */
	public static function load(hxonPath:String, environment:BuildEnvironment, compilerKind:String):NativeHxonModel {
		var normalizedPath = Paths.normalize(hxonPath),
			sourceRoot = Paths.directory(normalizedPath);
		if (!HostFiles.exists(normalizedPath))
			throw new UsageError('Native HXON file does not exist: $normalizedPath');
		return parseAndEvaluate(normalizedPath, sourceRoot, HostFiles.readText(normalizedPath), path -> {
			var full = Paths.normalize(Paths.join([sourceRoot, path]));
			if (!HostFiles.exists(full))
				throw new UsageError('$normalizedPath: imported file does not exist: $full');
			return {path: full, text: HostFiles.readText(full)};
		}, environment, compilerKind);
	}

	/** Parses and evaluates in-memory `sourceText` (useful for unit tests). */
	public static function parseText(hxonPath:String, sourceRoot:String, sourceText:String,
			environment:BuildEnvironment, compilerKind:String,
			?resolver:(relative:String) -> {path:String, text:String}):NativeHxonModel {
		return parseAndEvaluate(hxonPath, sourceRoot, sourceText, resolver ?? (relative -> {
			throw new UsageError('$hxonPath: cannot import "$relative"');
		}), environment, compilerKind);
	}

	static function parseAndEvaluate(hxonPath:String, sourceRoot:String, mainText:String,
			@:escaping resolver:(relative:String) -> {path:String, text:String}, environment:BuildEnvironment,
			compilerKind:String):NativeHxonModel {
		var loadedFiles:Array<String> = [hxonPath],
			loading:Array<String> = [hxonPath],
			ids:Map<String, HxonBlock> = [],
			blockScopes:Map<HxonBlock, EvalScope> = [];

		function parseSource(path:String, text:String):HxonFile {
			try {
				return new HxonParser(new SourceFile(path, text), Embedded).parseFile();
			} catch (err:CompileError) {
				var loc = err.diagnostic.span.file.lineColumnAt(err.diagnostic.span.start);
				throw new UsageError('$path:${loc.line}:${loc.column}: ${err.diagnostic.message}');
			}
		}

		var mergeBlocks:(blocks:Array<HxonBlock>, imports:Array<HxonImport>, fromFile:String,
			scope:Null<EvalScope>) -> Array<HxonBlock> = (_, _, _, _) -> [];

		function expand(block:HxonBlock, fromFile:String, outer:Null<EvalScope>):Void {
			if (block.id != null) {
				if (ids.exists(block.id))
					throw new UsageError('$hxonPath: duplicate block ID "#${block.id}"');
				ids.set(block.id, block);
			}
			var scope = block.locals.length == 0 ? outer : new EvalScope(block.file, block.locals, outer);
			if (scope != null)
				blockScopes.set(block, scope);
			var mergedChildren = mergeBlocks(block.children, block.imports, fromFile, scope);
			block.children.truncate(0);
			for (child in mergedChildren)
				block.children.push(child);
		}

		function includeDirective(directive:HxonImport, fromFile:String, outer:Null<EvalScope>,
				into:Array<HxonBlock>):Void {
			var rel = directive.target;
			if (rel == "" || rel.startsWith("/") || rel.contains("\\") || rel.contains(":"))
				throw new UsageError('$fromFile: invalid import path "$rel"');
			var fromDir = Paths.directory(fromFile),
				relativeFromRoot = fromDir == sourceRoot ? rel : Paths.normalize(Paths.join([
					fromDir.startsWith(sourceRoot + "/") ? fromDir.removePrefix(sourceRoot + "/") : "",
					rel
				]));
			var resolved = resolver(relativeFromRoot);
			if (loading.indexOf(resolved.path) >= 0)
				throw new UsageError('$fromFile: import cycle involving "${resolved.path}"');
			if (loadedFiles.indexOf(resolved.path) < 0)
				loadedFiles.push(resolved.path);
			loading.push(resolved.path);
			var parsed = parseSource(resolved.path, resolved.text);
			var fileScope = parsed.locals.length == 0 ? outer : new EvalScope(parsed.source, parsed.locals, outer);
			for (block in mergeBlocks(parsed.roots, parsed.imports, resolved.path, fileScope))
				into.push(block);
			loading.pop();
		}

		mergeBlocks = function(blocks:Array<HxonBlock>, imports:Array<HxonImport>, fromFile:String,
				scope:Null<EvalScope>):Array<HxonBlock> {
					var into:Array<HxonBlock> = [], next = 0;
					for (i in 0...blocks.length + 1) {
						while (next < imports.length && imports[next].before == i)
							includeDirective(imports[next++], fromFile, scope, into);
						if (i < blocks.length) {
							expand(blocks[i], fromFile, scope);
							into.push(blocks[i]);
						}
					}
					return into;
				};

		var mainParsed = parseSource(hxonPath, mainText),
			mainScope = mainParsed.locals.length == 0 ? null : new EvalScope(mainParsed.source, mainParsed.locals,
				null);
		if (mainParsed.roots.length != 1 || mainParsed.roots[0].kind != "native")
			throw new UsageError('$hxonPath: expected a single root "native { ... }" block');
		var root = mainParsed.roots[0],
			rootScope = root.locals.length == 0 ? mainScope : new EvalScope(root.file, root.locals, mainScope),
			importedRoots:Array<HxonBlock> = [];
		for (directive in mainParsed.imports)
			includeDirective(directive, hxonPath, rootScope, importedRoots);
		expand(root, hxonPath, mainScope);
		var combined = importedRoots.concat(root.children);
		root.children.truncate(0);
		for (child in combined)
			root.children.push(child);

		var variables = hostVariables(environment, compilerKind),
			localValues = new Map<HxonField, EvalValue>(),
			activeLocals = new Map<HxonField, Bool>();

		function evalError(file:SourceFile, start:Int, message:String):UsageError {
			var loc = file.lineColumnAt(start);
			return new UsageError('${file.path}:${loc.line}:${loc.column}: $message');
		}

		var evalTerm:(term:HxonTerm, file:SourceFile, scope:Null<EvalScope>) -> EvalValue = (_, _, _) -> VNull;

		function resolveLocal(field:HxonField, scope:EvalScope, useFile:SourceFile, useStart:Int):EvalValue {
			var cached = localValues.get(field);
			if (cached != null)
				return cached;
			if (activeLocals.exists(field))
				throw evalError(useFile, useStart, 'Cyclic reference to let "${field.name}"');
			activeLocals.set(field, true);
			var value = try evalTerm(field.value, scope.file, scope) catch (error:Exception) {
				activeLocals.remove(field);
				throw error;
			};
			activeLocals.remove(field);
			localValues.set(field, value);
			return value;
		}

		evalTerm = function(term:HxonTerm, file:SourceFile, scope:Null<EvalScope>):EvalValue {
			return switch term.expression {
				case Decimal(spelling, ""): VNumber(Float.parse(spelling).unwrapOr(0.0));
				case Decimal(_, suffix): throw evalError(file, term.start, 'Unknown unit "$suffix" in native.hxon');
				case Text(text): VText(text);
				case Boolean(flag): VBool(flag);
				case Nil: VNull;
				case Reference(id):
					var block = ids.get(id);
					if (block == null)
						throw evalError(file, term.start, 'No target has the ID #$id');
					if (block.kind != "target")
						throw evalError(file, term.start, '#$id is a "${block.kind}", expected "target"');
					VText(id);
				case Path(parts):
					if (parts.length == 1) {
						if (scope != null) {
							var found = scope.lookup(parts[0]);
							if (found != null)
								return resolveLocal(found.field, found.scope, file, term.start);
						}
						var host = variables.get(parts[0]);
						if (host != null)
							return host;
					}
					throw evalError(file, term.start, 'Unknown identifier "${parts.join(".")}"');
				case Items(values):
					VList([for (item in values) evalTerm(item, file, scope)]);
				case Record(_):
					throw evalError(file, term.start, "Record values are not supported in native.hxon");
				case Call(name, args):
					var evaluated = [for (arg in args) evalTerm(arg, file, scope)];
					callBuiltin(name, evaluated, sourceRoot, file, term.start);
				case Negative(operand):
					switch evalTerm(operand, file, scope) {
						case VNumber(n): VNumber(-n);
						default: throw evalError(file, term.start, "Expected a number for unary -");
					}
				case Not(operand):
					VBool(!expectBool(evalTerm(operand, file, scope), "!", file, operand.start));
				case Binary(op, left, right) if (op == "&&" || op == "||"):
					var a = expectBool(evalTerm(left, file, scope), op, file, left.start);
					VBool(a == (op == "||") ? a : expectBool(evalTerm(right, file, scope), op, file, right.start));
				case Conditional(cond, then, otherwise):
					var flag = expectBool(evalTerm(cond, file, scope), "if", file, cond.start);
					evalTerm(flag ? then : otherwise, file, scope);
				case Binary(op, left, right):
					var a = evalTerm(left, file, scope), b = evalTerm(right, file, scope);
					evalBinary(op, a, b, file, term.start);
			};
		};

		for (field in root.fields)
			if (field.name != "name")
				throw evalError(root.file, field.start, 'Unknown field "${field.name}" in native block');

		var targets:Array<NativeHxonTarget> = [],
			seenNames = new Map<String, Bool>();
		for (child in root.children) {
			if (child.kind != "target")
				throw evalError(child.file, child.start,
					'Unexpected block "${child.kind}" inside native (expected "target")');
			if (child.labels.length != 1)
				throw evalError(child.file, child.start,
					'Block "target" requires 1 label, found ${child.labels.length}');
			var targetName = child.labels[0];
			if (seenNames.exists(targetName))
				throw evalError(child.file, child.start, 'Duplicate target "$targetName"');
			seenNames.set(targetName, true);
			targets.push(resolveTarget(child, blockScopes, evalTerm, evalError));
		}
		return new NativeHxonModel(hxonPath, sourceRoot, loadedFiles, targets);
	}

	static function resolveTarget(block:HxonBlock, blockScopes:Map<HxonBlock, EvalScope>,
			evalTerm:(HxonTerm, SourceFile, Null<EvalScope>) -> EvalValue,
			evalError:(SourceFile, Int, String) -> UsageError):NativeHxonTarget {
		var scope = blockScopes.get(block),
			name = block.labels[0],
			kind = "shared",
			output = name,
			cStd:Null<String> = null,
			cxxStd:Null<String> = null,
			visibility = "default",
			enabled = true,
			sources:Array<String> = [],
			includes:Array<String> = [],
			publicIncludes:Array<String> = [],
			defines:Array<String> = [],
			publicDefines:Array<String> = [],
			cflags:Array<String> = [],
			cxxflags:Array<String> = [],
			ldflags:Array<String> = [],
			sysLibs:Array<String> = [],
			pkgConfig:Array<String> = [],
			deps:Array<String> = [],
			packageDeps:Array<String> = [],
			staticSymbols:Null<String> = null;

		for (field in block.fields) {
			if (TARGET_FIELDS.indexOf(field.name) < 0)
				throw evalError(block.file, field.start, 'Unknown field "${field.name}" in target "$name"');
			var value = evalTerm(field.value, block.file, scope);
			switch field.name {
				case "kind":
					kind = expectChoice(value, VALID_KINDS, "kind", block.file, field.value.start);
				case "output":
					output = expectText(value, "output", block.file, field.value.start);
				case "c_std":
					cStd = expectText(value, "c_std", block.file, field.value.start);
				case "cxx_std":
					cxxStd = expectText(value, "cxx_std", block.file, field.value.start);
				case "visibility":
					visibility = expectChoice(value, VALID_VISIBILITY, "visibility", block.file, field.value.start);
				case "enabled":
					enabled = expectBool(value, "enabled", block.file, field.value.start);
				case "sources":
					sources = expectTextList(value, "sources", block.file, field.value.start);
				case "includes":
					includes = expectTextList(value, "includes", block.file, field.value.start);
				case "public_includes":
					publicIncludes = expectTextList(value, "public_includes", block.file, field.value.start);
				case "defines":
					defines = expectTextList(value, "defines", block.file, field.value.start);
				case "public_defines":
					publicDefines = expectTextList(value, "public_defines", block.file, field.value.start);
				case "cflags":
					cflags = expectTextList(value, "cflags", block.file, field.value.start);
				case "cxxflags":
					cxxflags = expectTextList(value, "cxxflags", block.file, field.value.start);
				case "ldflags":
					ldflags = expectTextList(value, "ldflags", block.file, field.value.start);
				case "sys_libs":
					sysLibs = expectTextList(value, "sys_libs", block.file, field.value.start);
				case "pkg_config":
					pkgConfig = expectTextList(value, "pkg_config", block.file, field.value.start);
				case "deps":
					deps = expectTextList(value, "deps", block.file, field.value.start);
				case "package_deps":
					packageDeps = expectTextList(value, "package_deps", block.file, field.value.start);
				case "static_symbols":
					staticSymbols = expectText(value, "static_symbols", block.file, field.value.start);
				default:
			}
		}

		for (child in block.children) {
			if (child.kind != "when")
				throw evalError(child.file, child.start,
					'Unexpected block "${child.kind}" in target "$name" (expected "when")');
			var whenScope = blockScopes.get(child) ?? scope,
				matchField:Null<HxonField> = null;
			for (field in child.fields) {
				if (WHEN_FIELDS.indexOf(field.name) < 0)
					throw evalError(child.file, field.start, 'Unknown field "${field.name}" in when block');
				if (field.name == "match")
					matchField = field;
			}
			if (matchField == null)
				throw evalError(child.file, child.start, 'Missing required "match" field in when block');
			if (!expectBool(evalTerm(matchField.value, child.file, whenScope), "match", child.file,
				matchField.value.start))
				continue;
			for (field in child.fields) {
				if (field.name == "match")
					continue;
				var value = evalTerm(field.value, child.file, whenScope);
				switch field.name {
					case "kind":
						kind = expectChoice(value, VALID_KINDS, "kind", child.file, field.value.start);
					case "sources":
						sources = sources.concat(expectTextList(value, "sources", child.file, field.value.start));
					case "remove_sources":
						var removed = expectTextList(value, "remove_sources", child.file, field.value.start),
							excluded = [for (item in removed) Paths.normalize(item) => true];
						sources = [for (item in sources) if (!excluded.exists(Paths.normalize(item))) item];
					case "includes":
						includes = includes.concat(expectTextList(value, "includes", child.file, field.value.start));
					case "public_includes":
						publicIncludes = publicIncludes.concat(expectTextList(value, "public_includes", child.file,
							field.value.start));
					case "defines":
						defines = defines.concat(expectTextList(value, "defines", child.file, field.value.start));
					case "public_defines":
						publicDefines = publicDefines.concat(expectTextList(value, "public_defines", child.file,
							field.value.start));
					case "cflags":
						cflags = cflags.concat(expectTextList(value, "cflags", child.file, field.value.start));
					case "cxxflags":
						cxxflags = cxxflags.concat(expectTextList(value, "cxxflags", child.file, field.value.start));
					case "ldflags":
						ldflags = ldflags.concat(expectTextList(value, "ldflags", child.file, field.value.start));
					case "sys_libs":
						sysLibs = sysLibs.concat(expectTextList(value, "sys_libs", child.file, field.value.start));
					case "pkg_config":
						pkgConfig = pkgConfig.concat(expectTextList(value, "pkg_config", child.file,
							field.value.start));
					case "deps":
						deps = deps.concat(expectTextList(value, "deps", child.file, field.value.start));
					case "package_deps":
						packageDeps = packageDeps.concat(expectTextList(value, "package_deps", child.file,
							field.value.start));
					case "static_symbols":
						staticSymbols = expectText(value, "static_symbols", child.file, field.value.start);
					default:
				}
			}
		}

		return {
			name: name,
			id: block.id,
			kind: kind,
			output: output,
			cStd: cStd,
			cxxStd: cxxStd,
			visibility: visibility,
			enabled: enabled,
			sources: sources,
			includes: includes,
			publicIncludes: publicIncludes,
			defines: defines,
			publicDefines: publicDefines,
			cflags: cflags,
			cxxflags: cxxflags,
			ldflags: ldflags,
			sysLibs: sysLibs,
			pkgConfig: pkgConfig,
			deps: deps,
			packageDeps: packageDeps,
			staticSymbols: staticSymbols
		};
	}

	/** Finds a target by its declared name (or `#id`). */
	public function target(name:String):Null<NativeHxonTarget>
		return byName.get(name) ?? byId.get(name);

	/** Returns `targetName` and all its transitive `deps` in topological order (dependencies first). */
	public function orderedClosure(targetName:String):Array<NativeHxonTarget> {
		var root = target(targetName);
		if (root == null)
			throw new UsageError('$file has no target "$targetName"');
		var ordered:Array<NativeHxonTarget> = [],
			visited = new Map<String, Bool>(),
			visiting = new Map<String, Bool>();
		function visit(node:NativeHxonTarget):Void {
			if (visited.exists(node.name))
				return;
			if (visiting.exists(node.name))
				throw new UsageError('$file: cyclic target dependency involving "${node.name}"');
			visiting.set(node.name, true);
			for (depId in node.deps) {
				var dep = byId.get(depId) ?? byName.get(depId);
				if (dep == null)
					throw new UsageError('$file: target "${node.name}" depends on unknown target "#$depId"');
				if (dep.enabled)
					visit(dep);
			}
			visiting.remove(node.name);
			visited.set(node.name, true);
			ordered.push(node);
		}
		visit(root);
		return ordered;
	}

	/** Resolves transitive `public_includes` inherited from `target.deps`. */
	public function effectiveIncludes(node:NativeHxonTarget):Array<String> {
		var result:Array<String> = [];
		function addUnique(items:Array<String>):Void
			for (item in items)
				if (result.indexOf(item) < 0)
					result.push(item);
		addUnique(node.publicIncludes);
		addUnique(node.includes);
		for (dep in orderedClosure(node.name))
			if (dep.name != node.name)
				addUnique(dep.publicIncludes);
		return result;
	}

	/** Resolves transitive `public_defines` inherited from `target.deps`. */
	public function effectiveDefines(node:NativeHxonTarget):Array<String> {
		var result:Array<String> = [];
		function addUnique(items:Array<String>):Void
			for (item in items)
				if (result.indexOf(item) < 0)
					result.push(item);
		addUnique(node.publicDefines);
		addUnique(node.defines);
		for (dep in orderedClosure(node.name))
			if (dep.name != node.name)
				addUnique(dep.publicDefines);
		return result;
	}

	/** Detects the normalized compiler identifier (`msvc`, `clang`, `gcc`, `zig`, `emcc`). */
	public static function detectCompilerKind(environment:BuildEnvironment, zigActive:Bool):String {
		if (environment.target.isWasm())
			return "emcc";
		if (zigActive)
			return "zig";
		if (environment.target.os == TargetOs.Windows && environment.target.abi == TargetAbi.Msvc)
			return "msvc";
		if (environment.toolchain.clang)
			return "clang";
		return "gcc";
	}

	static function hostVariables(environment:BuildEnvironment, compilerKind:String):Map<String, EvalValue> {
		var target = environment.target,
			osName = switch target.os {
				case TargetOs.Linux: "linux";
				case TargetOs.MacOS: "macos";
				case TargetOs.Windows: "windows";
				case TargetOs.Android: "android";
				case TargetOs.Wasm: "wasm";
				case TargetOs.Other(name): name;
			},
				archName = switch target.arch {
			case TargetArch.X64: "x64";
			case TargetArch.Arm64: "arm64";
			case TargetArch.X86: "x86";
			case TargetArch.Wasm32: "wasm32";
			case TargetArch.Other(name): name;
		},
			abiName = switch target.abi {
			case TargetAbi.Gnu: "gnu";
			case TargetAbi.Msvc: "msvc";
			case TargetAbi.Darwin: "darwin";
			case TargetAbi.Android: "android";
			case TargetAbi.Wasm: "wasm";
			case TargetAbi.WasmGc: "wasm-gc";
			case TargetAbi.System: "system";
		},
			isDebug = environment.profile == BuildProfile.Debug;
		return [
			"os" => VText(osName),
			"arch" => VText(archName),
			"abi" => VText(abiName),
			"compiler" => VText(compilerKind),
			"profile" => VText(isDebug ? "debug" : "release"),
			"debug" => VBool(isDebug),
			"release" => VBool(!isDebug)
		];
	}

	static function callBuiltin(name:String, args:Array<EvalValue>, sourceRoot:String, file:SourceFile,
			start:Int):EvalValue {
		function fail(message:String):UsageError {
			var loc = file.lineColumnAt(start);
			return new UsageError('${file.path}:${loc.line}:${loc.column}: $message');
		}
		return switch name {
			case "join":
				var parts:Array<String> = [];
				for (arg in args)
					switch arg {
						case VText(text): parts.push(text);
						default: throw fail("join expects text arguments");
					}
				VText(Paths.normalize(Paths.join(parts)));
			case "prefix":
				if (args.length != 2)
					throw fail("prefix expects (dir, list)");
				switch [args[0], args[1]] {
					case [VText(dir), VList(items)]:
						VList([for (item in items)
							switch item {
								case VText(path): VText(Paths.normalize(Paths.join([dir, path])));
								default: throw fail("prefix list elements must be text");
							}]);
					default: throw fail("prefix expects (text, list)");
				}
			case "exists":
				if (args.length != 1)
					throw fail("exists expects one path argument");
				switch args[0] {
					case VText(relative):
						VBool(HostFiles.exists(Paths.normalize(Paths.join([sourceRoot, relative]))));
					default: throw fail("exists expects a text path");
				}
			case "env":
				if (args.length < 1 || args.length > 2)
					throw fail("env expects (name) or (name, default)");
				var fallback = "";
				if (args.length == 2)
					switch args[1] {
						case VText(text): fallback = text;
						default: throw fail("env default must be text");
					}
				switch args[0] {
					case VText(varName):
						var value = Environment.variable(varName);
						VText(value == null || value == "" ? fallback : value);
					default: throw fail("env name must be text");
				}
			case "glob":
				if (args.length != 1)
					throw fail("glob expects one pattern argument");
				switch args[0] {
					case VText(pattern):
						VList([for (path in expandGlob(sourceRoot, pattern)) VText(path)]);
					default: throw fail("glob expects a text pattern");
				}
			default:
				throw fail('Unknown function "$name" in native.hxon');
		};
	}

	static function valuesEqual(left:EvalValue, right:EvalValue):Null<Bool> {
		return switch [left, right] {
			case [VBool(a), VBool(b)]: a == b;
			case [VNull, VNull]: true;
			case [VNull, _] | [_, VNull]: false;
			case [VNumber(a), VNumber(b)]: a == b;
			case [VText(a), VText(b)]: a == b;
			default: null;
		};
	}

	static function evalBinary(op:String, left:EvalValue, right:EvalValue, file:SourceFile, start:Int):EvalValue {
		function fail(message:String):UsageError {
			var loc = file.lineColumnAt(start);
			return new UsageError('${file.path}:${loc.line}:${loc.column}: $message');
		}
		if (op == "in") {
			return switch right {
				case VList(items):
					var found = false;
					for (item in items) {
						var matched = valuesEqual(left, item);
						if (matched == null)
							throw fail('Cannot compare values for in');
						if (matched)
							found = true;
					}
					VBool(found);
				default: throw fail("Expected a list for in");
			};
		}
		if (op == "==" || op == "!=") {
			var eq = valuesEqual(left, right);
			if (eq == null)
				throw fail('Cannot compare values for $op');
			return VBool(eq == (op == "=="));
		}
		if (op == "<" || op == "<=" || op == ">" || op == ">=") {
			var cmp = switch [left, right] {
				case [VNumber(a), VNumber(b)]: a == b ? 0 : a < b ? -1 : 1;
				case [VText(a), VText(b)]: a == b ? 0 : a < b ? -1 : 1;
				default: throw fail('Cannot compare values for $op');
			};
			return VBool(switch op {
				case "<": cmp < 0;
				case "<=": cmp <= 0;
				case ">": cmp > 0;
				default: cmp >= 0;
			});
		}
		return switch [left, right] {
			case [VList(a), VList(b)] if (op == "+"): VList(a.concat(b));
			case [VList(a), VList(b)] if (op == "-"):
				var kept:Array<EvalValue> = [];
				for (item in a) {
					var excluded = false;
					for (other in b) {
						var matched = valuesEqual(item, other);
						if (matched == null)
							throw fail("Cannot compare list elements for -");
						if (matched)
							excluded = true;
					}
					if (!excluded)
						kept.push(item);
				}
				VList(kept);
			case [VNumber(a), VNumber(b)]:
				switch op {
					case "+": VNumber(a + b);
					case "-": VNumber(a - b);
					case "*": VNumber(a * b);
					case "/":
						if (b == 0)
							throw fail("Division by zero");
						VNumber(a / b);
					default: throw fail('Unsupported operator "$op"');
				}
			default:
				throw fail('Cannot apply "$op" to these operands');
		};
	}

	static function expectBool(value:EvalValue, label:String, file:SourceFile, start:Int):Bool {
		return switch value {
			case VBool(flag): flag;
			default:
				var loc = file.lineColumnAt(start);
				throw new UsageError('${file.path}:${loc.line}:${loc.column}: Expected boolean for "$label"');
		};
	}

	static function expectText(value:EvalValue, label:String, file:SourceFile, start:Int):String {
		return switch value {
			case VText(text): text;
			default:
				var loc = file.lineColumnAt(start);
				throw new UsageError('${file.path}:${loc.line}:${loc.column}: Expected text for "$label"');
		};
	}

	static function expectChoice(value:EvalValue, allowed:Array<String>, label:String, file:SourceFile,
			start:Int):String {
		var text = expectText(value, label, file, start);
		if (allowed.indexOf(text) < 0) {
			var loc = file.lineColumnAt(start);
			throw new UsageError('${file.path}:${loc.line}:${loc.column}: Invalid value "$text" for "$label" (expected ${allowed.join(", ")})');
		}
		return text;
	}

	static function expectTextList(value:EvalValue, label:String, file:SourceFile, start:Int):Array<String> {
		return switch value {
			case VList(items):
				[for (item in items)
					switch item {
						case VText(text): text;
						default:
							var loc = file.lineColumnAt(start);
							throw new UsageError('${file.path}:${loc.line}:${loc.column}: Expected list of text for "$label"');
					}];
			default:
				var loc = file.lineColumnAt(start);
				throw new UsageError('${file.path}:${loc.line}:${loc.column}: Expected list of text for "$label"');
		};
	}

	static function expandGlob(root:String, pattern:String):Array<String> {
		var normalized = Paths.normalize(pattern),
			regex = globRegex(normalized),
			matches:Array<String> = [];
		function walk(relative:String):Void {
			var directory = relative == "" ? root : Paths.join([root, relative]);
			if (!HostFiles.exists(directory) || !HostFiles.isDirectory(directory))
				return;
			var entries = HostFiles.readDirectory(directory);
			std.Comparison.sort(entries);
			for (entry in entries) {
				var next = relative == "" ? entry : '$relative/$entry',
					full = Paths.join([root, next]);
				if (HostFiles.isDirectory(full))
					walk(next);
				else if (regex.isMatch(next))
					matches.push(next);
			}
		}
		walk("");
		return matches;
	}

	static function globRegex(pattern:String):Regex {
		var out = new StringBuilder(), cursor = new TextCursor(pattern);
		while (!cursor.atEnd()) {
			if (cursor.skipText("**")) {
				out.append(cursor.skip("/".code) ? "(.*/)?" : ".*");
				continue;
			}
			var start = cursor.index();
			cursor.advance();
			var c = cursor.sliceFrom(start);
			out.append(switch c {
				case "*": "[^/]*";
				case "?": "[^/]";
				case _ if ("\\^$.|+()[]{}".contains(c)): "\\" + c;
				case _: c;
			});
		}
		return Regex.compile("^" + out.toString() + "$").unwrap();
	}
}
