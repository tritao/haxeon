package editor;

import compiler.abi.AbiChangeSchema;
import compiler.compilation.BackendArtifacts;
import compiler.compilation.CompilerPublication.ReconnectDecision;
import compiler.compilation.CompilerPublication.ReconnectReason;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.service.BuildingLanguageService;
import compiler.service.BuildingLanguageService.DocumentSymbol;
import compiler.service.BuildingLanguageService.SymbolLocation;
import std.encoding.Base64;
import std.json.JsonValue;
import std.json.JsonWriter;
import std.thread.Mutex;

/** JSON-lines adapter for the persistent compiler service.

	The compiler remains the owner of parsing, typing, diagnostics, and symbols;
	this class only translates editor messages to the existing service API.

	Editors depend on the bytes of a response, the order of its fields included. Responses are written field by field
	with `JsonText.writer`. Requests and ids are `JsonValues`', which take a repeated field name; the records passed on whole
	(metrics, completion items) are written by `DynamicJson`, which leaves out an unset optional field.
 */
class LanguageServiceProtocol {
	final service:BuildingLanguageService;
	final activeRequests:Map<String, CancellationToken> = [];
	final activeRequestsMutex = new Mutex();
	final serviceMutex = new Mutex();

	/**
	 * The protocol delivers the runtime a patch for each edit, which addresses the running module by its slots, so the service's
	 * compiler is a live session (`Compiler.livePatching`, off by default): a plain compile assembles a fresh module every build,
	 * which no patch can name, and reports no changed function.
	 */
	public function new(service:BuildingLanguageService) {
		this.service = service;
		this.service.compiler.livePatching = true;
		this.service.compiler.enablePublicationTracking();
	}

	public function handle(line:String):String
		return handleWithToken(line, new CancellationToken());

	/** Handle a request with a caller-owned token, suitable for a worker thread. */
	public function handleWithToken(line:String, token:CancellationToken):String {
		var request:JsonValue;
		try {
			request = JsonValues.parse(line);
		} catch (_:Exception)
			return failure(null, DiagnosticCode.EDITOR_REQUEST, "Invalid JSON request");
		var id = JsonValues.present(request.field("id")),
			rawMethod = JsonValues.present(request.field("method"));
		if (rawMethod == null)
			return failure(id, DiagnosticCode.EDITOR_REQUEST, "Request method is required");
		var name = rawMethod.asText();
		if (name == null)
			return failure(id, DiagnosticCode.EDITOR_REQUEST, "Request method must be a string");
		var method:String = name;
		if (method == "cancel") {
			var target = JsonValues.present(request.field("requestId")),
				cancelled = JsonText.writer().beginObject().name("cancelled").bool(cancel(target)).endObject();
			return success(id, cancelled);
		}
		var requestKey = key(id);
		activeRequestsMutex.acquire();
		if (activeRequests.exists(requestKey)) {
			activeRequestsMutex.release();
			return failure(id, "E_DUPLICATE_REQUEST", "Request id is already active");
		}
		activeRequests.set(requestKey, token);
		activeRequestsMutex.release();
		serviceMutex.acquire();
		var result = JsonText.writer();
		try {
			token.check();
			switch method {
				case "update":
					service.update(requiredString(request, "path"), requiredString(request, "source"));
					result.beginObject().name("updated").bool(true).endObject();
				case "compile":
					var build = service.compile(requiredString(request, "entry"), token),
						hashLink = BackendArtifacts.hashLink(build.artifact),
						patch = hashLink.patchBytes;
					var initialLoad = build.revision == 1 && !build.requiresReload && patch == null,
						artifactKind = patch != null ? "patch" : (build.requiresReload || initialLoad)
							? "module" : "none";
					result.beginObject();
					result.name("changedFunctions").strings(build.changedFunctions);
					result.name("compatibility").beginObject();
					result.name("artifactKind").string(artifactKind);
					result.name("baseRevision").int(artifactKind == "patch" ? build.baseRevision : 0);
					result.name("decision").string(build.requiresReload ? "reload_domain" : initialLoad
						? "initial_load" : "patch");
					result.name("domainIdentity").string(Base64.encode(hashLink.runtimeIdentity.sub(4, 16)));
					result.name("reasons").beginArray();
					for (reason in build.reloadReasons) {
						var record = AbiChangeSchema.encode(reason);
						result.beginObject();
						result.name("code").string(record.code);
						result.name("entityId").string(record.entityId);
						result.name("entityKind").string(record.entityKind);
						result.endObject();
					}
					result.endArray();
					result.name("schemaVersion").int(AbiChangeSchema.VERSION);
					result.name("targetRevision").int(build.revision);
					result.endObject();
					result.name("metrics");
					DynamicJson.write(result, build.metrics);
					result.name("moduleBase64")
						.string(Base64.encode(BackendArtifacts.hashLinkBytes(hashLink).toBytes()));
					result.name("patchAvailable").bool(patch != null);
					result.name("patchBase64").string(patch == null ? null : Base64.encode(patch));
					result.name("regenerated").strings(build.regenerated);
					result.name("requiresReload").bool(build.requiresReload);
					result.name("retyped").strings(build.retyped);
					result.name("revision").int(build.revision);
					result.name("runtimeIdentityBase64").string(Base64.encode(hashLink.runtimeIdentity));
					result.endObject();
				case "acknowledge":
					service.compiler.acknowledgePublication(requiredInt(request, "revision"));
					writePublication(result);
				case "reject":
					service.compiler.rejectPublication(requiredInt(request, "revision"));
					writePublication(result);
				case "reconnect":
					var identity = std.encoding.Base64.decode(requiredString(request, "domainIdentity")).unwrap();
					writeReconnect(result,
						service.compiler.reconcileRuntime(identity, requiredInt(request, "revision")));
				case "validate":
					var validation = service.validate(requiredString(request, "path"),
						requiredString(request, "source"), requiredString(request, "entry"),
						token),
						diagnostic = validation.diagnostic;
					result.beginObject().name("diagnostic");
					if (diagnostic == null)
						result.nil();
					else
						writeDiagnostic(result, diagnostic);
					result.name("valid").bool(validation.valid).endObject();
				case "diagnostics":
					var diagnostics = service.diagnostics(requiredString(request, "path"));
					result.beginArray();
					for (diagnostic in diagnostics)
						writeDiagnostic(result, diagnostic);
					result.endArray();
				case "symbols":
					var symbols = service.documentSymbols(requiredString(request, "path"));
					result.beginArray();
					for (symbol in symbols)
						writeSymbol(result, symbol);
					result.endArray();
				case "complete":
					var items = service.complete(requiredString(request, "path"), requiredInt(request, "position"),
						token);
					result.beginArray();
					for (item in items)
						DynamicJson.write(result, item);
					result.endArray();
				case "hover":
					result.string(service.hover(requiredString(request, "path"), requiredInt(request, "position")));
				case "definition":
					writeLocation(result,
						service.definition(requiredString(request, "path"), requiredInt(request, "position")));
				case "references":
					var locations = service.references(requiredString(request, "path"),
						requiredInt(request, "position"), token);
					result.beginArray();
					for (location in locations)
						writeLocation(result, location);
					result.endArray();
				case "rename":
					var edits = service.rename(requiredString(request, "path"), requiredInt(request, "position"),
						requiredString(request, "replacement"));
					result.beginArray();
					for (edit in edits) {
						result.beginObject();
						result.name("end").int(edit.span.end);
						result.name("replacement").string(edit.replacement);
						result.name("start").int(edit.span.start);
						result.name("text").string(edit.path);
						result.endObject();
					}
					result.endArray();
				default:
					throw new InternalError('Unknown language-service method "$method"');
			}
			token.check();
		} catch (_:CancellationError) {
			finishRequest(requestKey);
			return failure(id, "E_CANCELLED", "Request cancelled");
		} catch (error:CompileError) {
			finishRequest(requestKey);
			return failureDiagnostic(id, error.diagnostic);
		} catch (error:Exception) {
			finishRequest(requestKey);
			return failure(id, DiagnosticCode.EDITOR_REQUEST, '$error');
		}
		finishRequest(requestKey);
		return success(id, result);
	}

	function finishRequest(requestKey:String):Void {
		serviceMutex.release();
		activeRequestsMutex.acquire();
		activeRequests.remove(requestKey);
		activeRequestsMutex.release();
	}

	/** Cancel a currently running request by its JSON id. */
	public function cancel(requestId:Null<JsonValue>):Bool {
		activeRequestsMutex.acquire();
		var request = activeRequests.get(key(requestId));
		if (request == null) {
			activeRequestsMutex.release();
			return false;
		}
		request.cancel();
		activeRequestsMutex.release();
		return true;
	}

	static function key(value:Null<JsonValue>):String {
		if (value == null)
			return "null";
		var text = value.asText();
		if (text != null)
			return "string:" + text;
		var out = JsonText.writer();
		JsonValues.write(out, value);
		return "value:" + out.toString();
	}

	static function requiredString(request:JsonValue, name:String):String {
		var value = JsonText.textOf(request.field(name));
		if (value == null)
			throw new InternalError('Request field "$name" must be a string');
		return value;
	}

	static function requiredInt(request:JsonValue, name:String):Int {
		var value = JsonText.intOf(request.field(name));
		if (value == null)
			throw new InternalError('Request field "$name" must be an integer');
		return value;
	}

	static function writeDiagnostic(out:JsonWriter, diagnostic:compiler.core.Diagnostic):Void {
		out.beginObject();
		out.name("code").string(diagnostic.code);
		out.name("message").string(diagnostic.message);
		out.name("severity").string('${diagnostic.severity}');
		out.name("path").string(diagnostic.span.file.path);
		out.name("start").int(diagnostic.span.start);
		out.name("end").int(diagnostic.span.end);
		out.endObject();
	}

	static function writeSymbol(out:JsonWriter, symbol:DocumentSymbol):Void {
		out.beginObject();
		out.name("name").string(symbol.name);
		out.name("kind").string(symbol.kind);
		out.name("detail").string(symbol.detail);
		out.name("path").string(symbol.span.file.path);
		out.name("start").int(symbol.span.start);
		out.name("end").int(symbol.span.end);
		out.endObject();
	}

	static function writeLocation(out:JsonWriter, location:Null<SymbolLocation>):Void {
		if (location == null) {
			out.nil();
			return;
		}
		out.beginObject();
		out.name("path").string(location.path);
		out.name("start").int(location.span.start);
		out.name("end").int(location.span.end);
		out.endObject();
	}

	function writePublication(out:JsonWriter):Void {
		var status = service.compiler.publicationStatus();
		out.beginObject();
		out.name("acknowledgedRevision").int(status.acknowledgedRevision);
		out.name("hasPendingRevision").bool(status.hasPendingRevision);
		out.name("pendingRevision").int(status.pendingRevision);
		out.endObject();
	}

	static function writeReconnect(out:JsonWriter, decision:ReconnectDecision):Void {
		out.beginObject().name("decision");
		switch decision {
			case ContinuePatching:
				out.string("continue_patching").name("reason").nil();
			case ReloadDomain(reason):
				out.string("reload_domain").name("reason");
				writeReconnectReason(out, reason);
		}
		out.endObject();
	}

	static function writeReconnectReason(out:JsonWriter, reason:ReconnectReason):Void {
		out.beginObject().name("code");
		switch reason {
			case PublicationTrackingDisabled:
				out.string("publication_tracking_disabled");
			case PublicationPending(revision):
				out.string("publication_pending").name("revision").int(revision);
			case RuntimeRevisionMismatch(runtimeRevision, acknowledgedRevision):
				out.string("runtime_revision_mismatch");
				out.name("runtimeRevision").int(runtimeRevision);
				out.name("acknowledgedRevision").int(acknowledgedRevision);
			case BackendBaselineUnavailable:
				out.string("backend_baseline_unavailable");
			case ModuleIdentityMismatch:
				out.string("module_identity_mismatch");
		}
		out.endObject();
	}

	/** The envelope of a response that succeeded; `result` holds its one value. */
	static function success(id:Null<JsonValue>, result:JsonWriter):String {
		var out = envelope(id, true);
		out.name("result").raw(result.toString());
		return out.endObject().toString();
	}

	static function failureDiagnostic(id:Null<JsonValue>, diagnostic:compiler.core.Diagnostic):String {
		var out = envelope(id, false);
		out.name("error");
		writeDiagnostic(out, diagnostic);
		return out.endObject().toString();
	}

	static function failure(id:Null<JsonValue>, code:String, message:String):String {
		var out = envelope(id, false);
		out.name("error").beginObject().name("code").string(code).name("message").string(message).endObject();
		return out.endObject().toString();
	}

	/** A response opened past its `id` and `ok`, for the caller to end. The id is echoed as the request gave it. */
	static function envelope(id:Null<JsonValue>, ok:Bool):JsonWriter {
		var out = JsonText.writer().beginObject().name("id");
		JsonValues.write(out, id);
		return out.name("ok").bool(ok);
	}
}
