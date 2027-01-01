import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import editor.LanguageServiceProtocol;
import std.json.JsonValue;
import std.thread.Semaphore;
import std.thread.Thread;

class CheckpointCancellationToken extends CancellationToken {
	final entered:Semaphore;
	final resume:Semaphore;
	var first = true;

	public function new(entered:Semaphore, resume:Semaphore) {
		super();
		this.entered = entered;
		this.resume = resume;
	}

	public override function check():Void {
		if (first) {
			first = false;
			entered.release();
			resume.acquire();
		}
		super.check();
	}
}

class ProtocolMain {
	static function main():Void {
		var protocol = new LanguageServiceProtocol(new compiler.service.BuildingLanguageService("stdlib"));
		assertOk(protocol.handle('{"id":1,"method":"update","path":"Main.hx","source":"class Editor { public var active:Int = 0; public function new() { } } function main():Int { std.time.Clock.unixTime(); var editor = new Editor(); editor.active; return 42; }"}'));
		var compiled:Dynamic = DynamicJson.parse(protocol.handle('{"id":2,"method":"compile","entry":"Main"}'));
		if (!compiled.ok
			|| compiled.result.revision != 1
			|| compiled.result.requiresReload
			|| compiled.result.compatibility.schemaVersion != 1
			|| compiled.result.compatibility.decision != "initial_load"
			|| compiled.result.compatibility.baseRevision != 0
			|| compiled.result.compatibility.targetRevision != 1
			|| compiled.result.compatibility.artifactKind != "module"
			|| compiled.result.compatibility.domainIdentity == null
			|| compiled.result.compatibility.reasons.length != 0
			|| compiled.result.moduleBase64 == null
			|| (compiled.result.moduleBase64:String).isEmpty()
			|| compiled.result.runtimeIdentityBase64 == null
			|| (compiled.result.runtimeIdentityBase64:String).isEmpty()
			|| compiled.result.metrics == null
			|| compiled.result.patchBase64 != null)
			throw "protocol compile response was incomplete";
		var pendingReconnect:Dynamic = DynamicJson.parse(protocol.handle(DynamicJson.stringify({
			id: 21,
			method: "reconnect",
			domainIdentity: compiled.result.compatibility.domainIdentity,
			revision: 1
		})));
		if (!pendingReconnect.ok
			|| pendingReconnect.result.decision != "reload_domain"
			|| pendingReconnect.result.reason.code != "publication_pending")
			throw "protocol reconnect ignored a pending publication";
		var acknowledged:Dynamic = DynamicJson.parse(protocol.handle('{"id":22,"method":"acknowledge","revision":1}'));
		if (!acknowledged.ok || acknowledged.result.acknowledgedRevision != 1 || acknowledged.result.hasPendingRevision)
			throw "protocol did not acknowledge initial publication";
		var connected:Dynamic = DynamicJson.parse(protocol.handle(DynamicJson.stringify({
			id: 23,
			method: "reconnect",
			domainIdentity: compiled.result.compatibility.domainIdentity,
			revision: 1
		})));
		if (!connected.ok || connected.result.decision != "continue_patching" || connected.result.reason != null)
			throw "protocol rejected the acknowledged runtime baseline";
		var source =
			"class Editor { public var active:Int = 0; public function new() { } } function main():Int { std.time.Clock.unixTime(); var editor = new Editor(); editor.active; return 42; }",
			completion:Dynamic =
				DynamicJson.parse(protocol.handle('{"id":3,"method":"complete","path":"Main.hx","position":'
				+ (source.utf8Bytes().indexOf("editor.active") + "editor.".byteLength())
				+ '}'));
		var hasActive = false;
		if (completion.ok) {
			var completionItems:Array<Dynamic> = cast completion.result;
			for (item in completionItems)
				if (item.label == "active" && item.detail == "active:Int")
					hasActive = true;
		}
		if (!hasActive)
			throw "protocol completion response was incomplete";
		var validation:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":4,"method":"validate","path":"Main.hx","entry":"Main","source":'
			+ DynamicJson.stringify(source)
			+ '}'));
		if (!validation.ok || !validation.result.valid || validation.result.diagnostic != null)
			throw "protocol validation did not accept a valid snapshot";
		var invalidValidation:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":5,"method":"validate","path":"Main.hx","entry":"Main","source":'
			+ DynamicJson.stringify("function main(:Int { return 0; }")
			+ '}'));
		if (!invalidValidation.ok || invalidValidation.result.valid || invalidValidation.result.diagnostic == null)
			throw "protocol validation did not return an edit diagnostic";
		var diagnostics:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":6,"method":"diagnostics","path":"Main.hx"}'));
		if (!diagnostics.ok || diagnostics.result.length != 0)
			throw "protocol diagnostics response was not empty";
		var editedSource = source.replace("return 42", "return 41");
		assertOk(protocol.handle('{"id":7,"method":"update","path":"Main.hx","source":'
			+ DynamicJson.stringify(editedSource)
			+ '}'));
		var patched:Dynamic = DynamicJson.parse(protocol.handle('{"id":8,"method":"compile","entry":"Main"}'));
		if (!patched.ok
			|| patched.result.requiresReload
			|| !patched.result.patchAvailable
			|| patched.result.patchBase64 == null
			|| (patched.result.patchBase64:String).isEmpty()
			|| patched.result.compatibility.decision != "patch"
			|| patched.result.compatibility.baseRevision != 1
			|| patched.result.compatibility.targetRevision != 2
			|| patched.result.compatibility.artifactKind != "patch")
			throw "protocol compile did not transport a compatible patch";
		// The body-only edit changes exactly the module-level entry, by its module-qualified name, at the next revision.
		var changedFunctions:Array<Dynamic> = patched.result.changedFunctions;
		if (patched.result.revision != 2 || changedFunctions.length != 1 || changedFunctions[0] != "Main.main")
			throw 'protocol patch changed ${DynamicJson.stringify(changedFunctions)} at revision ${patched.result.revision}, not [Main.main] at 2';
		var rejected:Dynamic = DynamicJson.parse(protocol.handle('{"id":83,"method":"reject","revision":2}'));
		if (!rejected.ok || rejected.result.acknowledgedRevision != 1 || rejected.result.hasPendingRevision)
			throw "protocol did not restore the acknowledged baseline after rejection";
		var retried:Dynamic = DynamicJson.parse(protocol.handle('{"id":831,"method":"compile","entry":"Main"}'));
		if (!retried.ok || retried.result.revision != 2 || retried.result.patchBase64 != patched.result.patchBase64)
			throw "protocol retry disagreed with the rejected patch";
		assertOk(protocol.handle('{"id":832,"method":"acknowledge","revision":2}'));
		var mismatched:Dynamic = DynamicJson.parse(protocol.handle(DynamicJson.stringify({
			id: 833,
			method: "reconnect",
			domainIdentity: compiled.result.compatibility.domainIdentity,
			revision: 9
		})));
		if (!mismatched.ok
			|| mismatched.result.decision != "reload_domain"
			|| mismatched.result.reason.code != "runtime_revision_mismatch"
			|| mismatched.result.reason.acknowledgedRevision != 2)
			throw "protocol reconnect accepted a stale runtime revision";
		// An added field patches into a reserved slot; a field whose type changes cannot reuse its slot.
		var structuralSource = editedSource.replace("public var active:Int = 0;", "public var active:Float = 0.0;");
		assertOk(protocol.handle('{"id":81,"method":"update","path":"Main.hx","source":'
			+ DynamicJson.stringify(structuralSource) + '}'));
		var reload:Dynamic = DynamicJson.parse(protocol.handle('{"id":82,"method":"compile","entry":"Main"}'));
		if (
			!reload.ok
				|| reload.result.compatibility.decision != "reload_domain"
				|| reload.result.compatibility.baseRevision
				!= 0 // A fresh layout keeps numbering the module's revisions after the acknowledged revision 2.
				|| reload.result.compatibility.targetRevision != 3
				|| reload.result.compatibility.artifactKind != "module"
				|| reload.result.compatibility.reasons.length == 0
				|| reload.result.compatibility.reasons[0].code != "object_field_type_changed"
				|| reload.result.compatibility.reasons[0].entityKind != "object_field"
				|| reload.result.compatibility.reasons[0].entityId != "Editor.active"
		)
			throw "protocol compile did not return a structured reload decision";
		assertOk(protocol.handle('{"id":84,"method":"acknowledge","revision":3}'));
		var invalid:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":9,"method":"update","path":"Main.hx","source":"function main(:Int { return 0; }"}'));
		if (!invalid.ok)
			throw "protocol update should acknowledge unsaved edits";
		var failed:Dynamic = DynamicJson.parse(protocol.handle('{"id":10,"method":"compile","entry":"Main"}'));
		if (failed.ok || failed.error.code == null || failed.error.message == null)
			throw "protocol compile did not return a structured diagnostic";
		var malformed:Dynamic = DynamicJson.parse(protocol.handle("not-json"));
		if (malformed.ok || malformed.error.code != "E0000")
			throw "protocol malformed request was not rejected";
		for (method in ["5", "true", "[]", "{}"]) {
			var badMethod:Dynamic = DynamicJson.parse(protocol.handle('{"id":101,"method":$method}'));
			if (badMethod.ok || badMethod.id != 101 || badMethod.error.code != "E0000")
				throw 'protocol non-string method $method was not rejected';
		}
		var cancelledToken = new CancellationToken();
		cancelledToken.cancel();
		var cancelled:Dynamic =
			DynamicJson.parse(protocol.handleWithToken('{"id":11,"method":"symbols","path":"Main.hx"}',
			cancelledToken));
		if (cancelled.ok || cancelled.error.code != "E_CANCELLED")
			throw "protocol cancellation token was not propagated";
		var unknownCancel:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":12,"method":"cancel","requestId":"missing"}'));
		if (!unknownCancel.ok || unknownCancel.result.cancelled)
			throw "protocol cancelled an unknown request";
		testConcurrentCancellation();
		println("PASS: language-service JSON protocol is transactional");
	}

	static function testConcurrentCancellation():Void {
		var protocol = new LanguageServiceProtocol(new compiler.service.BuildingLanguageService("stdlib")),
			source = "";
		for (index in 0...4000)
			source += 'function value$index():Int { return $index; } ';
		source += "function main():Int { return value3999(); }";
		assertOk(protocol.handle(DynamicJson.stringify({
			id: 90,
			method: "update",
			path: "Large.hx",
			source: source
		})));
		var entered = new Semaphore(),
			resume = new Semaphore(),
			done = new Semaphore(),
			response = "",
			token = new CheckpointCancellationToken(entered, resume);
		Thread.spawn("test", () -> {
			response = protocol.handleWithToken('{"id":99,"method":"compile","entry":"Large"}', token);
			done.release();
		});
		entered.acquire();
		var duplicate:Dynamic =
			DynamicJson.parse(protocol.handle('{"id":99,"method":"diagnostics","path":"Large.hx"}'));
		if (duplicate == null || duplicate.ok || duplicate.error.code != "E_DUPLICATE_REQUEST")
			throw "protocol did not reject a duplicate active request id";
		if (protocol.cancel(JsonValue.Text("99")))
			throw "protocol conflated string and numeric request ids";
		if (!protocol.cancel(JsonValue.Integer(99)))
			throw "protocol did not cancel an active request safely";
		resume.release();
		if (!done.tryAcquire(5.0))
			throw "cancelled protocol request did not unwind safely";
		var cancelled:Dynamic = DynamicJson.parse(response);
		if (cancelled.ok || cancelled.error.code != "E_CANCELLED")
			throw "concurrent compile did not return cancellation";
	}

	static function assertOk(response:String):Void {
		var parsed:Dynamic = DynamicJson.parse(response);
		if (!parsed.ok)
			throw 'protocol request failed: ${parsed.error.message}';
	}
}
