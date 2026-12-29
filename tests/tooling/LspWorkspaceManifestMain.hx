import LspTestSupport.applyLspEdit;
import LspTestSupport.applySemanticEdits;
import LspTestSupport.definitionTargets;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.request;
import LspTestSupport.sameInts;
import LspTestSupport.selectionDepth;
import LspTestSupport.semanticTokenLength;
import LspTestSupport.watchedFileMessage;
import LspTestSupport.workspaceFolderChange;
import compiler.core.CancellationToken;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import std.fs.FileTree;
import workspace.FileUri;

private class CountingLanguageService extends LanguageService {
	public var analyses = 0;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		analyses++;
		return super.analyze(entryModule, token, roots);
	}
}

class LspWorkspaceManifestMain {
	static function main():Void {
		fileUris();
		pathsNormalization();
		haxeonManifestWorkspace();
		hxmlOutputDirectories();
		offlineManifestDependency();
		documentedManifestWorkspace();
		internalAcrossPackages();
		linkedManifestWorkspace();
		workspaceOfPackages();
		warmProjects();
		Sys.println("PASS: LSP file URIs, path normalization, and manifest workspaces");
	}

	static function fileUris():Void {
		if (Sys.systemName() == "Windows")
			return;
		for (check in [
			{uri: "file:///work/c++/Main.hx", path: "/work/c++/Main.hx"},
			{uri: "file:///work/c%2B%2B/My%20Main.hx", path: "/work/c++/My Main.hx"},
			{uri: "file://localhost/work/Main.hx", path: "/work/Main.hx"},
			{uri: "file:///work/caf%C3%A9/100%.hx", path: "/work/caf\u00e9/100%.hx"}
		])
			if (FileUri.toPath(check.uri) != check.path)
				throw 'file URI ${check.uri} read as ${FileUri.toPath(check.uri)}';
		var path = "/work/c++/My Main#1?.hx";
		if (FileUri.fromPath(path) != "file:///work/c%2B%2B/My%20Main%231%3F.hx"
			|| FileUri.toPath(FileUri.fromPath(path)) != path)
			throw 'path $path written as ${FileUri.fromPath(path)}';
		Sys.println("PASS: file URIs decode percent escapes only and round-trip paths");
	}

	/** `Paths.normalize` preserves UNC/device prefixes and collapses drive-relative dots; `keyContains` rejects empty roots. */
	static function pathsNormalization():Void {
		for (check in [
			{input: "\\\\server\\share\\src\\Main.hx", expected: "//server/share/src/Main.hx"},
			{input: "//server/share/src/Main.hx", expected: "//server/share/src/Main.hx"},
			{input: "\\\\server\\share\\a\\..\\b\\Main.hx", expected: "//server/share/b/Main.hx"},
			{
				input: "\\\\wsl.localhost\\Ubuntu\\home\\user\\Main.hx",
				expected: "//wsl.localhost/Ubuntu/home/user/Main.hx"
			},
			{input: "\\\\?\\C:\\work\\a\\..\\Main.hx", expected: "//?/C:/work/Main.hx"},
			{input: "\\\\.\\pipe\\haxeon", expected: "//./pipe/haxeon"},
			{input: "\\\\.\\C:\\a\\..\\b", expected: "//./C:/b"},
			{input: "///root/a//b/", expected: "/root/a/b"},
			{input: "C:./foo", expected: "C:foo"},
			{input: "C:.", expected: "C:"},
			{input: "C:a/../foo", expected: "C:foo"},
			{input: "C:a/./b", expected: "C:a/b"}
		])
			if (Paths.normalize(check.input) != check.expected)
				throw 'Paths.normalize(${check.input}) returned ${Paths.normalize(check.input)}, expected ${check.expected}';
		if (Paths.keyContains("", "/foo")
			|| Paths.keyContains("", "foo")
			|| !Paths.keyContains("", "")
			|| !Paths.keyContains("/", "/foo")
			|| !Paths.keyContains("//server/share", "//server/share/Main.hx")
			|| Paths.keyContains("//server/share", "//server/share2/Main.hx"))
			throw "Paths.keyContains failed boundary checks";
		Sys.println("PASS: Paths normalizes UNC/device and drive-relative paths and rejects empty roots in keyContains");
	}

	/**
	 * A folder with a workspace file and no manifest of its own holds packages: opening it reads none of them, and a document
	 * opened in it brings its own project with that project's dependencies, and nothing else of the folder.
	 */
	static function workspaceOfPackages():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-packages-"
			+ Std.random(0x7fffffff);
		try {
			workspaceOfPackagesAt(base);
		} catch (failure:Dynamic) {
			_ = FileTree.removeAll(base);
			throw failure;
		}
		_ = FileTree.removeAll(base);
		Sys.println("PASS: a folder with a workspace file loads the project of each document opened in it, and no more");
	}

	/**
	 * In a workspace of packages, going back to a project types nothing again, though its documents were closed; an edit of
	 * a library reaches every project that is kept; and only the projects used last are.
	 */
	static function warmProjects():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-warm-" + Std.random(0x7fffffff);
		try {
			warmProjectsAt(base);
		} catch (failure:Dynamic) {
			_ = FileTree.removeAll(base);
			throw failure;
		}
		_ = FileTree.removeAll(base);
	}

	static function warmProjectsAt(base:String):Void {
		function write(relative:String, text:String):Void {
			sys.FileSystem.createDirectory(haxe.io.Path.directory(base + "/" + relative));
			sys.io.File.saveContent(base + "/" + relative, text);
		}
		final names = ["a", "b", "c", "d"],
			shared = "kits/shared/src/shared/Value.hx",
			number = "package shared; class Value { public static function answer():Int return 42; }",
			text = "package shared; class Value { public static function answer():String return \"no\"; }";
		function app(name:String):String
			return 'kits/$name/src/$name/App.hx';
		function source(name:String):String
			return 'package $name; class App { public static function run():Int return shared.Value.answer(); }';
		write("mono.workspace.toml", 'version = 1\nmembers = ["kits/*"]\n');
		write("kits/shared/haxeon.toml", 'version = 1\n\n[package]\nname = "shared"\n');
		write(shared, number);
		for (name in names) {
			write('kits/$name/haxeon.toml',
				'version = 1\n\n[package]\nname = "$name"\n\n[dependencies]\nshared = { workspace = true }\n');
			write(app(name), source(name));
		}
		var service = new CountingLanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service, false),
			sequence = 0;
		protocol.enableDeferredDiagnostics();
		function notify(method:String, parameters:Dynamic):Void
			for (raw in protocol.handle(Json.stringify({jsonrpc: "2.0", method: method, params: parameters})))
				if ((Json.parse(raw):Dynamic).error != null)
					throw '$method failed: $raw';
		function ask(method:String, relative:String, parameters:Dynamic):Dynamic {
			parameters.textDocument = {uri: FileUri.fromPath(base + "/" + relative)};
			return request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: ++sequence,
				method: method,
				params: parameters
			})).result;
		}
		function open(relative:String, source:String):Void
			notify("textDocument/didOpen", {
				textDocument: {
					uri: FileUri.fromPath(base + "/" + relative),
					version: 1,
					languageId: "haxeon",
					text: source
				}
			});
		function close(relative:String):Void
			notify("textDocument/didClose", {textDocument: {uri: FileUri.fromPath(base + "/" + relative)}});
		/** The compiler that says what `run` of project `name` is. */
		function hover(name:String):compiler.Compiler {
			var found = ask("textDocument/hover", app(name),
				{position: {line: 0, character: source(name).indexOf("run") + 1}});
			if (found == null || Std.string(found.contents.value).indexOf("Int") < 0)
				throw 'the function of $name is ${Json.stringify(found)}';
			return service.compiler;
		}
		/** Whether project `name` has an error, in the compiler `kept`. */
		function wrong(name:String, kept:compiler.Compiler):Bool {
			var items:Array<Dynamic> = ask("textDocument/diagnostic", app(name), {}).items;
			if (service.compiler != kept)
				throw 'project $name was typed again from nothing after an edit of a library';
			return items.exists(item -> item.severity == 1);
		}
		function expectWrong(expected:Bool, a:compiler.Compiler, b:compiler.Compiler, moment:String):Void {
			// The pass the dispatcher runs after a change: of the dependents too, in each compiler kept.
			while (protocol.hasPendingDiagnostics())
				_ = protocol.analyzePendingDiagnostics();
			if (wrong("a", a) != expected || wrong("b", b) != expected)
				throw 'the projects of a library ${expected ? "miss its error" : "keep an error"} after $moment';
		}
		_ = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: ++sequence,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base)}
		}));
		open(app("a"), source("a"));
		var a = hover("a");
		close(app("a"));
		open(app("b"), source("b"));
		var b = hover("b");
		if (a == b)
			throw "two projects share a compiler";
		var analyses = service.analyses, started = Sys.time();
		open(app("a"), source("a"));
		if (hover("a") != a || hover("b") != b || hover("a") != a)
			throw "going back to a project made another compiler";
		var elapsed = Sys.time() - started;
		if (service.analyses != analyses)
			throw 'going back to a project analysed ${service.analyses - analyses} times';
		// The library as the editor holds it, then as the disk does.
		open(shared, number);
		expectWrong(false, a, b, "opening it");
		notify("textDocument/didChange", {
			textDocument: {uri: FileUri.fromPath(base + "/" + shared), version: 2},
			contentChanges: [{text: text}]
		});
		expectWrong(true, a, b, "an edit");
		close(shared);
		expectWrong(false, a, b, "closing it unsaved");
		write(shared, text);
		protocol.handle(watchedFileMessage(FileUri.fromPath(base + "/" + shared), 2));
		expectWrong(true, a, b, "a change on disk");
		write(shared, number);
		protocol.handle(watchedFileMessage(FileUri.fromPath(base + "/" + shared), 2));
		expectWrong(false, a, b, "a change back");
		// `b` was used last, so `a` goes when a fourth project comes.
		for (name in ["c", "d"]) {
			open(app(name), source(name));
			_ = hover(name);
		}
		if (service.warmConfigurations().length != 3)
			throw '${service.warmConfigurations().length} projects are kept, not 3';
		if (hover("b") != b)
			throw "the project used longest ago was not the one let go of";
		if (hover("a") == a || service.warmConfigurations().length != 3)
			throw "a project past the limit was kept";
		// A heap past its budget lets go of one more project at each switch.
		service.configurationHeapBudget = 1;
		_ = hover("b");
		_ = hover("a");
		if (service.warmConfigurations().length != 1)
			throw '${service.warmConfigurations().length} projects are kept past the heap budget';
		Sys.println('PASS: a workspace keeps the projects used last warm (three switches in ${Math.round(elapsed * 10000) / 10} ms), a library edit reaches each, and the oldest goes');
	}

	static function workspaceOfPackagesAt(base:String):Void {
		var mainSource = "function main():Int return lib.Value.answer();";
		var files = [
			"mono.workspace.toml" => 'version = 1\nmembers = ["kits/*"]\n',
			"kits/app/haxeon.toml"
				=> 'version = 1\n\n[package]\nname = "app"\n\n[dependencies]\nlib = { workspace = true }\n',
			"kits/app/src/Main.hx" => mainSource,
			"kits/lib/haxeon.toml" => 'version = 1\n\n[package]\nname = "lib"\n',
			"kits/lib/src/lib/Value.hx"
				=> "package lib; class Value { public static function answer():Int return 42; }",
			"kits/other/haxeon.toml" => 'version = 1\n\n[package]\nname = "other"\n',
			"kits/other/src/other/Unread.hx" => "package other; class Unread {}",
			"kits/broken/haxeon.toml"
				=> 'version = 1\n\n[package]\nname = "broken"\n\n[dependencies]\nabsent = { path = "../absent" }\n',
			"kits/broken/src/Broken.hx" => "class Broken {}",
			"tools/scripts/Loose.hx" => "function loose():Int return Beside.answer();",
			"tools/scripts/Beside.hx" => "class Beside { public static function answer():Int return 7; }",
			"Top.hx" => "class Top {}"
		];
		for (relative => text in files) {
			var path = base + "/" + relative;
			sys.FileSystem.createDirectory(haxe.io.Path.directory(path));
			sys.io.File.saveContent(path, text);
		}
		// The folder itself, and one inside it that has no manifest either.
		for (opened in [base, base + "/kits"]) {
			var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
				project = protocol.project;
			function problems(messages:Array<String>):Array<String>
				return [for (raw in messages) {
					var message:Dynamic = Json.parse(raw);
					if (message.method == "window/showMessage")
						Std.string(message.params.message);
				}];
			function open(relative:String):Array<String>
				return protocol.handle(Json.stringify({
					jsonrpc: "2.0",
					method: "textDocument/didOpen",
					params: {
						textDocument: {
							uri: FileUri.fromPath(base + "/" + relative),
							version: 1,
							languageId: "haxeon",
							text: files.get(relative)
						}
					}
				}));
			function held():Array<String>
				return [
					for (relative in files.keys())
						if (StringTools.endsWith(relative, ".hx") && project.hasDiskSource(base + "/" + relative))
						relative
				];
			function expectHeld(expected:Array<String>, moment:String):Void {
				var found = held();
				found.sort(Reflect.compare);
				expected.sort(Reflect.compare);
				if (found.join(" ") != expected.join(" "))
					throw 'the server holds $found $moment of $opened, not $expected';
			}
			var started = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				id: 891,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(opened)}
			}));
			if (started.length != 1 || project.configurations.length != 0 || project.implicitConfiguration != null)
				throw 'opening $opened configured a project or reported ${problems(started)}';
			expectHeld([], "after the start");
			var appSources = ["kits/app/src/Main.hx", "kits/lib/src/lib/Value.hx"],
				shown = problems(open("kits/app/src/Main.hx"));
			if (shown.length != 0 || project.configurations.length != 1)
				throw 'opening a document of $opened reported $shown';
			expectHeld(appSources, "after a document of one package");
			var definition = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 892,
				method: "textDocument/definition",
				params: {
					textDocument: {uri: FileUri.fromPath(base + "/kits/app/src/Main.hx")},
					position: {line: 0, character: mainSource.indexOf("answer") + 1}
				}
			}));
			if (definition.result == null
				|| definition.result.uri != FileUri.fromPath(base + "/kits/lib/src/lib/Value.hx"))
				throw 'a dependency of the workspace resolved to ${Json.stringify(definition.result)}';
			// The workspace file changes what its packages are: the open documents' projects are read again, and only those.
			protocol.handle(watchedFileMessage(FileUri.fromPath(base + "/mono.workspace.toml"), 2));
			expectHeld(appSources, "after its workspace file changed");
			var broken = problems(open("kits/broken/src/Broken.hx"));
			if (broken.length != 1 || broken[0].indexOf("absent") < 0)
				throw 'a document whose project does not resolve reported $broken';
			if (opened != base)
				continue;
			open("tools/scripts/Loose.hx");
			open("Top.hx");
			expectHeld(appSources.concat([
				"kits/broken/src/Broken.hx",
				"tools/scripts/Loose.hx",
				"tools/scripts/Beside.hx"
			]),
				"after documents of no package");
		}
	}

	/** Package discovery resolves symbolic links; a workspace opened through a link must still own its manifest sources. */
	static function linkedManifestWorkspace():Void {
		if (Sys.systemName() == "Windows")
			return;
		var target = sys.FileSystem.absolutePath("out/lsp-linked-workspace-target"),
			base = sys.FileSystem.absolutePath("out/lsp-linked-workspace");
		if (Sys.command("rm", ["-f", base]) != 0)
			throw "could not remove the previous workspace link";
		FileTree.removeAll(target).unwrap();
		for (directory in [
			target,
			target + "/app",
			target + "/app/src",
			target + "/app/src/app",
			target + "/lib",
			target + "/lib/code"
		])
			sys.FileSystem.createDirectory(directory);
		if (Sys.command("ln", ["-s", target, base]) != 0)
			throw "could not link the workspace";
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "demo"\n\n[dependencies]\nhelper = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["code"]\n\n[package]\nname = "helper"\n');
		sys.io.File.saveContent(base + "/lib/code/Value.hx",
			"class Value { public static function answer():Int return 42; }");
		var mainPath = base + "/app/src/app/Main.hx",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(mainPath,
			"package app; class Main { public static function main():Int return Value.answer(); }");
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 851,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app"}
		}));
		if (protocol.project.configurations.length != 1
			|| protocol.project.compilerPath(mainPath) != "app/Main.hx"
			|| !protocol.project.hasDiskSource(mainPath)
			|| !protocol.project.hasDiskSource(base + "/lib/code/Value.hx"))
			throw "a manifest workspace opened through a symbolic link lost its sources";
		// A dependency's root is scoped to its package (scopeSourceRoots, on by default), as the build passes it, and its files are
		// the modules their package declarations name: `Value.hx` declares none, so it is `Value`, as the build names it.
		if (protocol.project.compilerPath(base + "/lib/code/Value.hx") != "Value.hx")
			throw 'a dependency module is named ${protocol.project.compilerPath(base + "/lib/code/Value.hx")}, not Value.hx';
		Sys.println("PASS: a manifest workspace opened through a symbolic link keeps its sources and dependencies");
	}

	/** The editor reports a use of another package's `internal` declaration as `haxeon check` does (E1031). */
	static function internalAcrossPackages():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-internal-" + Std.random(0x7fffffff);
		sys.FileSystem.createDirectory(base + "/app/src");
		sys.FileSystem.createDirectory(base + "/lib/src/lib");
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\nlib = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "lib"\n');
		sys.io.File.saveContent(base + "/lib/src/lib/Cache.hx",
			"package lib; internal class Cache { public static function size():Int return 1; }");
		var mainPath = base + "/app/src/Main.hx",
			uri = FileUri.fromPath(mainPath),
			source = "class Main { public static function main():Int return lib.Cache.size(); }",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			codes:Array<String> = [];
		sys.io.File.saveContent(mainPath, source);
		try {
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 881,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base + "/app")}
			}));
			for (raw in protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: uri, version: 1, languageId: "haxe", text: source}}
			}))) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					var diagnostics:Array<Dynamic> = message.params.diagnostics;
					codes = [for (diagnostic in diagnostics) Std.string(diagnostic.code)];
				}
			}
		} catch (error:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
		if (codes.indexOf("E1031") < 0)
			throw 'a use of another package\'s internal class was not reported: $codes';
		Sys.println("PASS: the language server reports a use of another package's internal declaration");
	}

	/**
	 * A project that requires its documentation (`package.documentation`) has the editor report each undocumented public
	 * declaration of an open file as `haxeon check` does (E1032), and nothing once it is documented.
	 */
	static function documentedManifestWorkspace():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-documented-" + Std.random(0x7fffffff);
		sys.FileSystem.createDirectory(base + "/src");
		sys.io.File.saveContent(base + "/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\ndocumentation = "required"\n');
		var main =
			"/** The program. */ class Main { /** Runs it. */ public static function main():Int return Tool.answer(); }",
			undocumented = "/** A tool. */ class Tool { public static function answer():Int return 42; }",
			documented =
				"/** A tool. */ class Tool { /** The answer. */ public static function answer():Int return 42; }",
			toolPath = base + "/src/Tool.hx",
			uri = FileUri.fromPath(toolPath),
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(base + "/src/Main.hx", main);
		sys.io.File.saveContent(toolPath, undocumented);
		function codes(messages:Array<String>):Null<Array<String>> {
			var found:Null<Array<String>> = null;
			for (raw in messages) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					var diagnostics:Array<Dynamic> = message.params.diagnostics;
					found = [for (diagnostic in diagnostics) Std.string(diagnostic.code)];
				}
			}
			return found;
		}
		try {
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 871,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base)}
			}));
			var opened = codes(protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: uri, version: 1, languageId: "haxe", text: undocumented}}
			})));
			if (opened == null || opened.join(",") != "E1032")
				throw 'an undocumented method of a project that requires documentation was not reported: $opened';
			var changed = codes(protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didChange",
				params: {textDocument: {uri: uri, version: 2}, contentChanges: [{text: documented}]}
			})));
			if (changed == null || changed.length != 0)
				throw 'a documented file still reports: $changed';
		} catch (error:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
		Sys.println("PASS: the language server reports an undocumented declaration of a project that requires documentation");
	}

	/**
	 * The editor resolves a project offline: a Git dependency that is not in the source cache is reported on the workspace, as
	 * something to install, and nothing is fetched.
	 */
	static function offlineManifestDependency():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-offline-" + Std.random(0x7fffffff),
			previousCache = Sys.getEnv("HAXEON_SOURCE_CACHE");
		sys.FileSystem.createDirectory(base + "/src");
		sys.io.File.saveContent(base + "/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\ndep = { git = "https://example.invalid/dep.git", rev = "0123456789012345678901234567890123456789" }\n');
		sys.io.File.saveContent(base + "/src/Main.hx", "class Main { public static function main():Int return 0; }");
		Sys.putEnv("HAXEON_SOURCE_CACHE", base + "/cache");
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			messages:Array<String> = [];
		try {
			messages = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				id: 861,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base)}
			}));
		} catch (error:Dynamic) {
			Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
		var reported = false;
		for (raw in messages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method != "window/showMessage")
				continue;
			var text:String = message.params.message;
			if (text.indexOf("not in the source cache") >= 0 && text.indexOf("haxeon install") >= 0)
				reported = true;
		}
		FileTree.removeAll(base).unwrap();
		if (!reported || sys.FileSystem.exists(base + "/cache/git"))
			throw 'an uncached Git dependency was not reported offline: $messages';
		Sys.println("PASS: the language server resolves a project offline and reports a dependency to install");
	}

	/**
	 * Without a haxeon.toml, `build` and `out` are presumed to be outputs only in a project's own directory: here a class path
	 * that is the HXML's directory (an unconfigured workspace root is one too). Below a class path such as `-cp src` they are packages
	 * (this repository's src/build), and the outputs there are the targets the HXML names.
	 */
	static function hxmlOutputDirectories():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-hxml-outputs-"
			+ Std.random(0x7fffffff);
		try {
			hxmlOutputDirectoriesAt(base);
		} catch (failure:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw failure;
		}
		FileTree.removeAll(base).unwrap();
	}

	static function hxmlOutputDirectoriesAt(base:String):Void {
		var files = [
			// A class path below the HXML: its build and out directories are packages, and the named target is skipped.
			"nested/build.hxml" => "-cp src\n-main app.Main\n-js src/www/app.js\n",
			"nested/src/app/Main.hx" => "package app; class Main { public static function main() {} }",
			"nested/src/build/Tool.hx" => "package build; class Tool {}",
			"nested/src/out/Writer.hx" => "package out; class Writer {}",
			"nested/src/www/Generated.hx" => "generated output",
			"nested/build/Stale.hx" => "outside the class path",
			// The HXML's own directory as class path: build and out are presumed outputs, and the named target is one too.
			"flat/flat.hxml" => "-cp .\n-main Flat\n-hl bin/app.hl\n",
			"flat/Flat.hx" => "class Flat { public static function main() {} }",
			"flat/build/Generated.hx" => "generated output",
			"flat/out/Generated.hx" => "generated output",
			"flat/bin/Generated.hx" => "generated output"
		];
		for (relative => text in files) {
			var path = base + "/" + relative;
			sys.FileSystem.createDirectory(haxe.io.Path.directory(path));
			sys.io.File.saveContent(path, text);
		}
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 811,
			method: "initialize",
			params: {workspaceFolders: [for (root in ["nested", "flat"]) {
				uri: FileUri.fromPath(base + "/" + root), name: root
			}]}
		}));
		var loaded = [
			"nested/src/app/Main.hx",
			"nested/src/build/Tool.hx",
			"nested/src/out/Writer.hx",
			"flat/Flat.hx"
		],
			skipped = [
				"nested/src/www/Generated.hx",
				"nested/build/Stale.hx",
				"flat/build/Generated.hx",
				"flat/out/Generated.hx",
				"flat/bin/Generated.hx"
			];
		for (relative in loaded)
			if (!protocol.project.hasDiskSource(base + "/" + relative))
				throw 'the workspace did not load the source $relative';
		for (relative in skipped)
			if (protocol.project.hasDiskSource(base + "/" + relative))
				throw 'the workspace loaded the output $relative';
		if (protocol.project.compilerPath(base + "/nested/src/build/Tool.hx") != "build/Tool.hx")
			throw "a build package below a class path is not a module of that class path";
		Sys.println("PASS: build and out are outputs only in a project's own directory, or where an HXML names its target");
	}

	static function haxeonManifestWorkspace():Void {
		// The `+` checks that workspace URIs are percent-decoded, not form-decoded (which reads it as a space).
		// Normalized: the server reports paths with forward slashes, and Windows gives fullPath with back ones.
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out"))
			+ "/lsp-haxeon-workspace+"
			+ Std.int(Date.now().getTime() / 1000)
			+ "-"
			+ Std.random(0x7fffffff);
		try {
			haxeonManifestWorkspaceAt(base);
		} catch (failure:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw failure;
		}
		FileTree.removeAll(base).unwrap();
	}

	static function haxeonManifestWorkspaceAt(base:String):Void {
		for (directory in [
			base,
			base + "/app",
			base + "/app/src",
			base + "/app/src/app",
			base + "/app/src/build",
			base + "/app/src/generated",
			base + "/lib",
			base + "/lib/code",
			base + "/lib/code/dep",
			base + "/lib/code/build"
		])
			sys.FileSystem.createDirectory(directory);
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\noutputDir = "src/generated"\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n\n[dependencies]\nhelper = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["code"]\nsources = ["code/dep/Value.hx"]\nscopeSourceRoots = false\n\n[package]\nname = "helper"\n');
		// A package directory named build is source when the manifest names its output elsewhere, even beside listed sources.
		sys.io.File.saveContent(base + "/lib/code/build/Digest.hx", "package build; class Digest {} ");
		sys.io.File.saveContent(base + "/lib/code/dep/Value.hx",
			"package dep; class Value { public static function answer():Int return 42; }");
		sys.io.File.saveContent(base + "/app/src/build/BuildDiagnostic.hx", "package build; class BuildDiagnostic {} ");
		sys.io.File.saveContent(base + "/app/src/generated/Artifact.hx", "invalid generated output");
		var mainPath = base + "/app/src/app/Main.hx",
			uri = FileUri.fromPath(mainPath),
			source =
				"package app; import dep.Value; class Main { public static function main():Int { var answer = Value.answer(); return answer; } }",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(mainPath, source);
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 801,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app"}
		}));
		if (protocol.project.configurations.length != 1
			|| protocol.project.compilerPath(mainPath) != "app/Main.hx"
			|| !protocol.project.hasDiskSource(base + "/lib/code/dep/Value.hx")
			|| !protocol.project.hasDiskSource(base + "/app/src/build/BuildDiagnostic.hx")
			|| !protocol.project.hasDiskSource(base + "/lib/code/build/Digest.hx")
			|| protocol.project.hasDiskSource(base + "/app/src/generated/Artifact.hx"))
			throw "haxeon.toml source roots and local package dependencies were not discovered";
		var broken = StringTools.replace(source, "var answer = Value.answer()", 'var answer:Int = "wrong"'),
			messages = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {
					textDocument: {
						uri: uri,
						version: 1,
						languageId: "haxe",
						text: broken
					}
				}
			})),
			foundDiagnostic = false;
		for (raw in messages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method == "textDocument/publishDiagnostics") {
				if (!StringTools.startsWith(FileUri.toPath(message.params.uri), base + "/"))
					throw "LSP published diagnostics for a file outside the workspace";
				if (message.params.uri == uri && message.params.diagnostics.length > 0)
					foundDiagnostic = true;
			}
		}
		if (!foundDiagnostic)
			throw "manifest-backed document did not diagnose a type error";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: source}]
			}
		}));
		var symbols = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 802,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: uri}}
		}));
		if (symbols.error != null || symbols.result.length == 0)
			throw "manifest-backed symbols did not recover after a fix";
		for (roots in [
			[base + "/app/src/app"],
			[base + "/app", base + "/app/src", base + "/app/src/app"],
			[base]
		]) {
			var nested = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
			request(nested, Json.stringify({
				jsonrpc: "2.0",
				id: 803,
				method: "initialize",
				params: {workspaceFolders: [for (root in roots) {
					uri: FileUri.fromPath(root), name: root
				}]}
			}));
			var published = nested.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {
					textDocument: {
						uri: uri,
						version: 1,
						languageId: "haxe",
						text: source
					}
				}
			}));
			if (nested.project.compilerPath(mainPath) != "app/Main.hx"
				|| !nested.project.hasDiskSource(base + "/lib/code/dep/Value.hx"))
				throw "source-folder or nested workspace lost owning manifest dependencies";
			var clean = false;
			for (raw in published) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					if (message.params.diagnostics.length > 0)
						throw "nested workspace published false import diagnostics: " + raw;
					clean = true;
				}
			}
			if (!clean)
				throw "nested workspace did not publish document diagnostics";
			if (roots.length == 3 && nested.project.configurations.length != 1)
				throw "overlapping source folders duplicated the manifest configuration";
			if (!nested.project.isConfiguration(base + "/app/haxeon.toml"))
				throw "manifest edits are not watched";
		}
		var deferred = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			dependencyPath = base + "/lib/code/dep/Value.hx",
			deferredSource = StringTools.replace(source, "var answer =",
				'var expression = std.regex.Regex.compile("x"); var answer =');
		deferred.enableDeferredDiagnostics();
		request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 809,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base)}
		}));
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					version: 1,
					languageId: "haxe",
					text: deferredSource
				}
			}
		}));
		deferred.analyzePendingDiagnostics();
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: FileUri.fromPath(dependencyPath),
					version: 1,
					languageId: "haxe",
					text: sys.io.File.getContent(dependencyPath)
				}
			}
		}));
		deferred.analyzePendingDiagnostics();
		var returnedDefinition = request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 810,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: deferredSource.lastIndexOf("answer") + 1}
			}
		}));
		if (returnedDefinition.result == null || returnedDefinition.result.uri != uri)
			throw "definition failed after switching configurations with drained diagnostics: "
				+ Json.stringify(returnedDefinition);
		var editedSource = StringTools.replace(StringTools.replace(deferredSource, "var answer =",
			"var newAnswerValue ="), "return answer;",
			"return newAnswerValue;");
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: editedSource}]
			}
		}));
		deferred.analyzePendingDiagnostics();
		request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 811,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: FileUri.fromPath(dependencyPath)}}
		}));
		var editedDefinition = request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 812,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: editedSource.lastIndexOf("newAnswerValue") + 1}
			}
		}));
		if (editedDefinition.result == null
			|| editedDefinition.result.uri != uri
			|| editedDefinition.result.range.start.character != editedSource.indexOf("newAnswerValue"))
			throw "configuration cache lost unsaved edits or returned a stale definition";
		Sys.println("PASS: foreground definition reanalyzes its document after configuration switches");
		Sys.println("PASS: ancestor manifests, overlapping source folders and lazy nested project dependencies");
		// Project FFI metadata supplies virtual Haxe modules, without native builds.
		sys.io.File.saveContent(base + "/app/fixture.hxi",
			'interface fixture @target("portable-abi64") @library("fixture") { const VALUE = 17; }');
		sys.io.File.saveContent(base + "/app/fixture.hxmap",
			'{"interface":"fixture","package":"projected","modules":{"functions":"Fixture","types":"FixtureTypes","constants":"FixtureConstants"}}');
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n\n[ffi]\ninterfaces = ["fixture.hxi"]\nprojections = ["fixture.hxmap"]\n');
		var ffiProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			ffiSource =
				"package app; import projected.FixtureConstants; class Main { public static function main():Int { var value = FixtureConstants.VALUE; return value; } }";
		request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 804,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app/src"}
		}));
		var ffiMessages = ffiProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					version: 1,
					languageId: "haxe",
					text: ffiSource
				}
			}
		}));
		for (raw in ffiMessages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri
				&& message.params.diagnostics.length > 0)
				throw "manifest FFI projection did not resolve: " + raw;
		}
		var ffiHover = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 805,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.lastIndexOf("value") + 1}
			}
		}));
		if (ffiHover.result == null)
			throw "FFI projection did not produce a current semantic snapshot";
		var ffiDefinition = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 813,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.indexOf(".VALUE") + 2}
			}
		}));
		if (ffiDefinition.result == null || FileUri.toPath(ffiDefinition.result.uri) != base + "/app/fixture.hxi")
			throw "projected FFI constant definition did not reach its ABI declaration: "
				+ Json.stringify(ffiDefinition);
		var oldConfiguration = ffiProtocol.project.configurations[0].id;
		sys.io.File.saveContent(base + "/app/fixture.hxi",
			'// Updated ABI\ninterface fixture @target("portable-abi64") @library("fixture") { const VALUE = 19; }');
		ffiProtocol.handle(watchedFileMessage(FileUri.fromPath(base) + "/app/fixture.hxi", 2));
		if (ffiProtocol.project.configurations[0].id == oldConfiguration)
			throw "FFI edits did not invalidate project configuration";
		var afterFfiEdit = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 806,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: uri}}
		}));
		if (afterFfiEdit.result.length == 0)
			throw "FFI reconfiguration lost the unsaved document overlay";
		var afterFfiHover = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 807,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.lastIndexOf("value") + 1}
			}
		}));
		if (afterFfiHover.result == null)
			throw "FFI edit did not restore semantic analysis";
		var reloadedDefinition = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 814,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.indexOf(".VALUE") + 2}
			}
		}));
		if (reloadedDefinition.result == null
			|| FileUri.toPath(reloadedDefinition.result.uri) != base + "/app/fixture.hxi"
			|| reloadedDefinition.result.range.start.line != 1)
			throw "FFI reload reused stale declaration provenance: " + Json.stringify(reloadedDefinition);

		Sys.println("PASS: manifest FFI interfaces, projections and reload preserve unsaved overlays");

		// Call hierarchy on a stdlib function loaded by ModuleSourceLoader must normalize Windows separators and resolve incoming calls.
		var stdlibProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			stdlibCallerUri = "file:///workspace/StdlibCaller.hx",
			stdlibCallerSource =
				"import std.StackTrace;\nclass StdlibCaller {\n  public static function main():Int {\n    var stack = StackTrace.callStack();\n    return stack.length;\n  }\n}\n",
			stdlibCallerDoc = new LspDocument(stdlibCallerUri, "/workspace/StdlibCaller.hx", 1, stdlibCallerSource);
		request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 901,
			method: "initialize",
			params: {}
		}));
		stdlibProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: stdlibCallerUri,
					version: 1,
					languageId: "haxe",
					text: stdlibCallerSource
				}
			}
		}));
		var preparedStdlib = request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 902,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: stdlibCallerUri},
				position: stdlibCallerDoc.position(ByteOffset.of(stdlibCallerSource.indexOf("callStack") + 2))
			}
		}));
		if (preparedStdlib.result == null || preparedStdlib.result.length != 1)
			throw "LSP did not prepare call hierarchy item for stdlib std.StackTrace.callStack";
		var stdlibItemUri:String = preparedStdlib.result[0].uri;
		if (stdlibItemUri.indexOf("\\") >= 0 || stdlibItemUri.indexOf("%5C") >= 0 || stdlibItemUri.indexOf("%5c") >= 0)
			throw "stdlib call hierarchy URI contained unnormalized backslashes: " + stdlibItemUri;
		var stdlibIncoming = request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 903,
			method: "callHierarchy/incomingCalls",
			params: {item: preparedStdlib.result[0]}
		}));
		var foundStdlibCaller = false;
		for (entry in cast(stdlibIncoming.result, Array<Dynamic>))
			if (entry.from.uri == stdlibCallerUri && entry.from.name == "main")
				foundStdlibCaller = true;
		if (!foundStdlibCaller)
			throw "callHierarchy/incomingCalls on stdlib item did not return StdlibCaller.main: "
				+ Json.stringify(stdlibIncoming.result);
		Sys.println("PASS: stdlib call hierarchy normalizes Windows paths and resolves incoming calls");
	}

}
