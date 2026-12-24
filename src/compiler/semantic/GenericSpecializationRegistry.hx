package compiler.semantic;

import compiler.core.InternalError;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** Structured identity and deterministic naming for generated generic ABI bodies. */
typedef GenericSpecialization = {
	final origin:String;
	final representations:Array<CompilerType>;
	final name:String;
	final isNew:Bool;
}

/**
 * Inputs for a generic function body. Unit records retain closed requests for ordinary methods
 * across builds and restarts. Other requests are supplied by typing callers.
 */
typedef GenericSpecializationRequest = {
	final name:String;
	final origin:String;
	final representations:Array<CompilerType>;
	final policies:Array<String>;
	final owner:Null<String>;
	final functionName:String;
	final isStatic:Bool;
	final receiver:Null<CompilerType>;
	final substitutions:Map<String, CompilerType>;
	final constants:Map<String, String>;
}

class GenericSpecializationRegistry {
	var names:Map<String, String> = [];

	// Only closed types can cross typing sessions. A monomorph can retain its inference context, and a key path needs its
	// definition. A structure is closed when its name says what it is, as a digest of its fields does: an open literal's still
	// gains fields, and one that contains itself has its typedef's name, which stays when the typedef's fields change.
	final produced:Map<String, GenericSpecializationRequest> = [];
	final pending:Map<String, GenericSpecializationRequest> = [];

	static function closed(type:CompilerType):Bool {
		return switch type {
			case TMonomorph(_) | TTypeParameter(_, _) | TKeyPath(_, _, _): false;
			case TAnonymous(name, fields): SemanticSignature.isAnonymousName(name)
				&& !SemanticSignature.isRecursiveAnonymousName(name)
				&& Lambda.foreach(fields, field -> closed(field.type));
			case TInstance(_, _, arguments): allClosed(arguments);
			case TAbstract(_, arguments, representation): allClosed(arguments) && closed(representation);
			case TFunction(arguments, result, _): allClosed(arguments) && closed(result);
			case TNullable(element) | TArray(element) | TIterator(element): closed(element);
			case TMap(key, value): closed(key) && closed(value);
			default: true;
		};
	}

	static function allClosed(types:Array<CompilerType>):Bool {
		for (type in types)
			if (!closed(type))
				return false;
		return true;
	}

	public function remember(request:GenericSpecializationRequest, supported:Bool):Void {
		produced.remove(request.name);
		if (!supported || request.constants.iterator().hasNext() || !allClosed(request.representations)
			|| (request.receiver != null && !closed(request.receiver)))
			return;
		for (type in request.substitutions)
			if (!closed(type))
				return;
		produced.set(request.name, request);
	}

	/** Transfer this build's input to the unit record that owns its lifetime and rollback. */
	public function takeProduced(name:String):Null<GenericSpecializationRequest> {
		var request = produced.get(name);
		if (request != null)
			produced.remove(name);
		return request;
	}

	public function scheduleRebuild(request:GenericSpecializationRequest):Void
		pending.set(request.name, request);

	public function takeRebuilds():Array<GenericSpecializationRequest> {
		var result = [for (request in pending) request];
		pending.clear();
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		return result;
	}

	/** Opt-in comparison of requests made during one typing run. */
	public var checkRequests(get, never):Bool;
	var requests:Null<Map<String, String>>;

	inline function get_checkRequests():Bool
		return requests != null;

	var replays:Null<Map<String, Bool>>;

	public function beginRequestCheck():Void {
		requests = [];
		replays = [];
	}

	public function new(?state:Bytes) {
		if (state != null)
			restore(state);
	}

	public function copy():GenericSpecializationRegistry {
		var result = new GenericSpecializationRegistry();
		result.names = names.copy();
		// Workers merge their own observations. A candidate build starts with no prior observations.
		if (checkRequests)
			result.beginRequestCheck();
		return result;
	}

	/** Merges all entries from `other` into this registry (entries are deterministic by key). */
	public function mergeFrom(other:GenericSpecializationRegistry):Void {
		for (key => name in other.names)
			if (!names.exists(key))
				names.set(key, name);
		for (name => request in other.produced)
			produced.set(name, request);
		var observed = other.requests;
		if (checkRequests && observed != null)
			for (name => spelled in observed)
				checkSpelled(name, spelled);
		var replayed = other.replays;
		if (replayed != null)
			for (name => fromDeclarations in replayed)
				recordReplay(name, fromDeclarations);
	}

	/**
	 * Records, while `checkRequests`, whether the body of `name` was typed from its request replayed against the current
	 * declarations (`fromDeclarations`), or from its first requester's declaration where replay is not supported yet.
	 */
	public function recordReplay(name:String, fromDeclarations:Bool):Void {
		var observed = replays;
		if (observed != null && !observed.exists(name))
			observed.set(name, fromDeclarations);
	}

	/** Whether the body of `name` was typed by replay (`recordReplay`), null when its body was not typed with checks on. */
	public function replayed(name:String):Null<Bool>
		return replays?.get(name);

	/**
	 * Records `request` while `checkRequests`, and fails when another request of its emitted name gave different inputs: the
	 * name would then stand for whichever body its first caller typed.
	 */
	public function recordRequest(request:GenericSpecializationRequest):Void
		if (checkRequests)
			checkSpelled(request.name, spellRequest(request));

	/** The canonical spelling of the first recorded request of `name` (`spellRequest`), null when none is or none is kept. */
	public function recordedRequest(name:String):Null<String>
		return requests?.get(name);

	function checkSpelled(name:String, spelled:String):Void {
		var observed = requests;
		if (observed == null)
			return;
		var prior = observed.get(name);
		if (prior == null)
			observed.set(name, spelled);
		else if (prior != spelled)
			throw new InternalError('Generic specialization "$name" requested with different inputs: $prior; $spelled');
	}

	/** `request` spelled canonically: its types by `SemanticSignature.type`, its maps in key order. */
	static function spellRequest(request:GenericSpecializationRequest):String {
		function part(value:String):String
			return value.length + ":" + value;
		function sorted<T>(map:Map<String, T>, spell:T->String):String {
			var entries = [for (key => value in map) part(key) + part(spell(value))];
			entries.sort(Reflect.compare);
			return entries.join(",");
		}
		var receiver = request.receiver;
		var fields = [
			request.origin,
			[for (type in request.representations) part(SemanticSignature.type(type))].join(""),
			[for (policy in request.policies) part(policy)].join(""),
			request.owner ?? "",
			request.functionName,
			request.isStatic ? "static" : "instance",
			receiver == null ? "" : SemanticSignature.type(receiver),
			sorted(request.substitutions, type -> SemanticSignature.type(type)),
			sorted(request.constants, name -> name)
		];
		return [for (field in fields) part(field)].join("");
	}

	public function exportState():Bytes {
		var keys = [for (key in names.keys()) key];
		keys.sort(Reflect.compare);
		var output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("GSR");
		output.writeByte(1);
		output.writeInt32(keys.length);
		for (key in keys) {
			var name = names.get(key);
			if (name == null)
				throw new InternalError("Missing generic specialization");
			writeString(output, key);
			writeString(output, name);
		}
		return output.getBytes();
	}

	function restore(state:Bytes):Void {
		var input = new BytesInput(state);
		var restoredNames:Map<String, Bool> = [];
		input.bigEndian = false;
		try {
			if (input.readString(3) != "GSR" || input.readByte() != 1)
				throw new InternalError("Invalid generic specialization state");
			var count = input.readInt32();
			if (count < 0 || count > 0x100000)
				throw new InternalError("Invalid generic specialization count");
			for (_ in 0...count) {
				var key = readString(input), name = readString(input);
				if (names.exists(key))
					throw new InternalError("Duplicate generic specialization");
				if (restoredNames.exists(name))
					throw new InternalError("Generic specialization name collision");
				names.set(key, name);
				restoredNames.set(name, true);
			}
			if (input.position != state.length)
				throw new InternalError("Trailing generic specialization state");
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated generic specialization state");
		}
	}

	static function writeString(output:BytesOutput, value:String):Void {
		var bytes = Bytes.ofString(value);
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	static function readString(input:BytesInput):String {
		var length = input.readInt32();
		if (length < 0 || length > 0x100000)
			throw new InternalError("Invalid generic specialization string");
		return input.readString(length);
	}

	public static function keyFor(origin:String, representations:Array<CompilerType>,
			policies:Null<Array<String>>):String {
		var signature = [for (type in representations) SemanticSignature.type(type)].join(","),
			policy = policies == null ? "legacy" : policies.join(",");
		return GeneratedNames.specializationKey(origin, policy, signature);
	}

	public static function sameRequest(left:Null<GenericSpecializationRequest>,
			right:Null<GenericSpecializationRequest>):Bool
		return left == right || (left != null && right != null && spellRequest(left) == spellRequest(right));

	public function request(origin:String, representations:Array<CompilerType>,
			?policies:Array<String>):GenericSpecialization {
		var key = keyFor(origin, representations, policies);
		var existing = names.get(key);
		if (existing != null) {
			var resolvedName:String = existing;
			return {
				origin: origin,
				representations: representations.copy(),
				name: resolvedName,
				isNew: false
			};
		}
		var name = GeneratedNames.specialization(key);
		names.set(key, name);
		return {
			origin: origin,
			representations: representations.copy(),
			name: name,
			isNew: true
		};
	}
}
