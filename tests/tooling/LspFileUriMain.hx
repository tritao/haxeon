import compiler.core.DynamicJson;
import compiler.core.Paths;
import editor.lsp.DocumentStore;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import workspace.ProjectWorkspace;

class LspFileUriMain {
	static function main():Void {
		var parent = Environment.variable("TMPDIR");
		if (parent == null || parent == "")
			throw "TMPDIR is required";
		var root = Paths.join([parent, "lsp-C++ café-" + SystemRandom.next(1000000000)]);
		HostFiles.createDirectory(Paths.join([root, "src"]));
		HostFiles.writeText(Paths.join([root, "haxe.json"]), '{"classPath":["src"],"main":"Main"}');
		var source = Paths.join([root, "src", "Main.hx"]);
		HostFiles.writeText(source, 'function main():Int return 42;');
		var uriRoot = "file://" + root.replace(" ", "%20").replace("é", "%C3%A9");
		var uri = uriRoot + "/src/Main.hx";
		if (new DocumentStore().open(uri, 1, "").path != source)
			throw "Document file URI decoded incorrectly";
		if (new DocumentStore().open(uri.replace("+", "%2B"), 1, "").path != source)
			throw "Percent-encoded plus decoded incorrectly";
		if (ProjectWorkspace.pathFromUri(uri) != HostFiles.absolutePath(source).replace("\\", "/"))
			throw "Workspace file URI decoded incorrectly";
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib"));
		var messages = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: uriRoot}
		}));
		if (messages.length != 1 || protocol.project.errors.length != 0 || protocol.project.configurations.length != 1)
			throw "Workspace initialization failed for encoded file URI: "
				+ DynamicJson.stringify(protocol.project.errors);
		HostFiles.deleteFile(source);
		HostFiles.deleteDirectory(Paths.join([root, "src"]));
		HostFiles.deleteFile(Paths.join([root, "haxe.json"]));
		HostFiles.deleteDirectory(root);
	}
}
