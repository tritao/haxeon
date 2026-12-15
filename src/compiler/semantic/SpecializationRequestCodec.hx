package compiler.semantic;

import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.semantic.GenericSpecializationRegistry.GenericSpecializationRequest;
import compiler.types.CompilerTypeCodec.CompilerTypeReader;
import compiler.types.CompilerTypeCodec.CompilerTypeWriter;
import compiler.types.Type.CompilerType;

/**
 * An ordinary method's replay inputs, stored beside its unit reads. The unit key supplies the emitted name.
 * Declaration IDs cross processes by name through CompilerTypeCodec. Constant key paths need definitions
 * outside the request and are excluded by GenericSpecializationRegistry.
 */
@:nullSafety(Strict)
class SpecializationRequestCodec {
	public static function write(output:QueryStoreWriter, types:CompilerTypeWriter,
			request:GenericSpecializationRequest):Void {
		var owner = request.owner;
		if (owner == null || request.constants.iterator().hasNext())
			throw new InternalError("unsupported specialization request in query store");
		output.text(request.origin);
		output.text(owner);
		output.text(request.functionName);
		output.flag(request.isStatic);
		var receiver = request.receiver;
		output.flag(receiver != null);
		if (receiver != null)
			types.type(receiver);
		types.types(request.representations);
		output.count(request.policies.length);
		for (policy in request.policies)
			output.text(policy);
		var keys = [for (key in request.substitutions.keys()) key];
		keys.sort(Reflect.compare);
		output.count(keys.length);
		for (key in keys) {
			output.text(key);
			var type = request.substitutions.get(key);
			if (type == null)
				throw new InternalError("missing specialization substitution");
			types.type(type);
		}
	}

	public static function read(input:QueryStoreReader, types:CompilerTypeReader,
			name:String):GenericSpecializationRequest {
		var origin = input.text(),
			owner = input.text(),
			method = input.text(),
			isStatic = input.flag(),
			receiver = input.flag() ? types.type() : null,
			representations = types.types(),
			policies = [for (_ in 0...input.count()) input.text()],
			substitutions:Map<String, CompilerType> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			if (substitutions.exists(key))
				throw new InternalError("duplicate specialization substitution in query store");
			substitutions.set(key, types.type());
		}
		if (name
			!= GeneratedNames.specialization(GenericSpecializationRegistry.keyFor(origin, representations, policies)))
			throw new InternalError("specialization request does not match its stored unit");
		return {
			name: name,
			origin: origin,
			owner: owner,
			functionName: method,
			isStatic: isStatic,
			receiver: receiver,
			representations: representations,
			policies: policies,
			substitutions: substitutions,
			constants: []
		};
	}
}
