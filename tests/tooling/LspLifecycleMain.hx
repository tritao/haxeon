import LspTestClient.handle;
import LspTestClient.request;
import compiler.core.DynamicJson;
import compiler.service.LanguageService;
import editor.lsp.LspProtocol;
import runtime.ValueText;

/** Initialization and its capabilities, the client registrations and refresh requests, cancellation, shutdown and exit. */
class LspLifecycleMain {
	static function main():Void {
		var service = new LanguageService("stdlib"),
			protocol = LspProtocol.over(service);
		service.compiler.enablePublicationTracking();
		var initialized = request(protocol,
			'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}');
		if (!initialized.result.capabilities.hoverProvider
			|| initialized.result.capabilities.signatureHelpProvider == null
			|| !initialized.result.capabilities.typeDefinitionProvider
			|| !initialized.result.capabilities.implementationProvider
			|| !initialized.result.capabilities.documentFormattingProvider
			|| !initialized.result.capabilities.documentRangeFormattingProvider
			|| !initialized.result.capabilities.typeHierarchyProvider
			|| initialized.result.capabilities.textDocumentSync.change != 2
			|| !initialized.result.capabilities.documentHighlightProvider
			|| initialized.result.capabilities.diagnosticProvider.identifier != "haxeon"
			|| !initialized.result.capabilities.diagnosticProvider.interFileDependencies
			|| !initialized.result.capabilities.diagnosticProvider.workspaceDiagnostics
			|| initialized.result.capabilities.semanticTokensProvider.legend.tokenTypes[12] != "function"
			|| !initialized.result.capabilities.semanticTokensProvider.full.delta
			|| !initialized.result.capabilities.semanticTokensProvider.range
			|| initialized.result.capabilities.codeActionProvider.codeActionKinds[0] != "quickfix"
			|| !initialized.result.capabilities.workspaceSymbolProvider.resolveProvider
			|| !initialized.result.capabilities.inlayHintProvider
			|| !initialized.result.capabilities.callHierarchyProvider
			|| !initialized.result.capabilities.foldingRangeProvider
			|| !initialized.result.capabilities.selectionRangeProvider
			|| initialized.result.capabilities.documentLinkProvider.resolveProvider)
			throw "LSP initialization capabilities are incomplete";
		var watcherRegistration = handle(protocol, '{"jsonrpc":"2.0","method":"initialized","params":{}}');
		if (watcherRegistration.length != 1
			|| DynamicJson.parse(watcherRegistration[0]).method != "client/registerCapability"
			|| DynamicJson.parse(watcherRegistration[0]).params.registrations[0].registerOptions.watchers.length != 11)
			throw "LSP did not register project and source file watchers";
		if (handle(protocol, '{"jsonrpc":"2.0","id":"haxeon/register-watchers","result":null}').length != 0)
			throw "LSP did not accept the client watcher-registration response";
		var refreshProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(refreshProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 11,
			method: "initialize",
			params: {
				capabilities: {
					workspace: {
						semanticTokens: {refreshSupport: true},
						diagnostics: {refreshSupport: true},
						inlayHint: {refreshSupport: true}
					}
				}
			}
		}));
		var refreshChange = DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeConfiguration",
			params: {settings: {}}
		}),
			firstRefreshes = handle(refreshProtocol, refreshChange),
			refreshMethods:Map<String, String> = [];
		for (message in firstRefreshes) {
			var parsed:Dynamic = DynamicJson.parse(message);
			refreshMethods.set(parsed.method, ValueText.of(parsed.id));
		}
		if (firstRefreshes.length != 3
			|| !refreshMethods.exists("workspace/semanticTokens/refresh")
			|| !refreshMethods.exists("workspace/diagnostic/refresh")
			|| !refreshMethods.exists("workspace/inlayHint/refresh"))
			throw "LSP did not emit supported workspace refresh requests";
		if (handle(refreshProtocol, refreshChange).length != 0)
			throw "LSP did not coalesce in-flight workspace refresh requests";
		for (method => refreshId in refreshMethods) {
			var repeated = handle(refreshProtocol,
				DynamicJson.stringify({jsonrpc: "2.0", id: refreshId, result: null}));
			if (repeated.length != 1 || DynamicJson.parse(repeated[0]).method != method
				|| ValueText.of(DynamicJson.parse(repeated[0]).id) == refreshId)
				throw "LSP did not replay a coalesced refresh after its response";
			if (handle(refreshProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: DynamicJson.parse(repeated[0]).id,
				result: null
			}))
				.length != 0)
				throw "LSP retained a completed refresh request";
		}
		var unsupportedRefreshProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(unsupportedRefreshProtocol,
			'{"jsonrpc":"2.0","id":12,"method":"initialize","params":{"capabilities":{}}}');
		if (handle(unsupportedRefreshProtocol, refreshChange).length != 0)
			throw "LSP sent refresh requests without client support";
		if (handle(protocol, '{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":999}}').length != 0)
			throw "LSP cancellation notification produced a response";
		var badMethod = handle(protocol, '{"jsonrpc":"2.0","id":1,"method":5}');
		if (badMethod.length != 1 || DynamicJson.parse(badMethod[0]).error.code != -32600
			|| DynamicJson.parse(badMethod[0]).id != 1)
			throw "LSP did not reject a method that is no string as an invalid request";
		if (handle(protocol, '{"jsonrpc":"2.0","method":5}').length != 0)
			throw "LSP answered a notification whose method is no string";
		var lifecycle = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			shutdown = handle(lifecycle, '{"jsonrpc":"2.0","id":20,"method":"shutdown"}');
		if (shutdown.length != 1 || DynamicJson.parse(shutdown[0]).result != null)
			throw "LSP shutdown did not return a null result";
		var afterShutdown = handle(lifecycle, '{"jsonrpc":"2.0","id":21,"method":"textDocument/hover","params":{}}');
		if (afterShutdown.length != 1 || DynamicJson.parse(afterShutdown[0]).error.code != -32600)
			throw "LSP accepted a request after shutdown";
		if (handle(lifecycle, '{"jsonrpc":"2.0","method":"exit"}').length != 0 || !lifecycle.shouldExit())
			throw "LSP exit lifecycle was not recorded";
		println("PASS: LSP initialization, client requests and shutdown follow the protocol");
	}
}
