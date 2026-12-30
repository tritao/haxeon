import compiler.core.DynamicJson;
import compiler.core.Paths;
import driver.TestDriver;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import std.regex.Regex;

@:access(driver.TestDriver)
class DriverTemporaryDirectoryMain {
	static function main():Void {
		var first = TestDriver.createTemporaryDirectory();
		var second = TestDriver.createTemporaryDirectory();
		if (first == second)
			throw "Concurrent driver runs share a temporary directory";
		if (!Regex.compile("^haxeon-test-[0-9]+-[0-9]+$").unwrap().isMatch(Paths.withoutDirectory(first)))
			throw "Driver directory name must be safe in a file URI";
		var project = Paths.join([first, "project"]);
		HostFiles.createDirectory(project);
		HostFiles.writeText(Paths.join([project, "haxe.json"]), '{"classPath":["src"],"main":"Main"}');
		HostFiles.createDirectory(Paths.join([project, "src"]));
		HostFiles.writeText(Paths.join([project, "src", "Main.hx"]), 'function main():Int return 42;');
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib"));
		var messages = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: "file://" + project}
		}));
		if (messages.length != 1 || protocol.project.errors.length != 0)
			throw "LSP initialization rejected the driver directory: " + DynamicJson.stringify(protocol.project.errors);
		if (HostSystem.systemName() != "Windows") {
			HostFiles.writeText(second + "/keep", "intact");
			if (ProcessStatus.run("ln", ["-s", second, first + "/link"]) != 0)
				throw "Cannot create temporary directory symlink";
		}
		TestDriver.removeTemporaryDirectory(first);
		if (HostFiles.exists(first))
			throw "Driver temporary directory was not removed";
		if (HostSystem.systemName() != "Windows" && HostFiles.readText(second + "/keep") != "intact")
			throw "Cleanup followed a symlink outside the temporary directory";
		TestDriver.removeTemporaryDirectory(second);
	}
}
