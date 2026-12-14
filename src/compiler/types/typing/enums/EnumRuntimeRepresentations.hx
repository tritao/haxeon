package compiler.types.typing.enums;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstEnumParameter;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.ProgramTypeUses;
import compiler.types.typing.TypingSession;

/** Concrete enum declarations are retained before erasure, including cases which do not mention T. */
@:nullSafety(Strict)
class EnumRuntimeRepresentations {
	final session:TypingSession;
	final recursion:EnumRecursion;
	final descriptorRecursion:EnumRecursion;

	public function new(session:TypingSession) {
		this.session = session;
		recursion = new EnumRecursion(session);
		descriptorRecursion = new EnumRecursion(session, BoxedDescriptor);
	}

	public function count():Int return session.programOutput.enumCount();

	/**
	 * Asks for the enum specializations `type` reaches (`ProgramTypeUses`). One that names a type parameter is asked for by the
	 * elaboration pass, for each type it stands for: an elaborated `Channel<Int>.receive`, typed with its own `T`, makes a
	 * `Result<Int, ChannelError>` (`TypingSession.deferParameterUse`, as `AnonymousTypeRegistry` registers structures).
	 */
	public function discover(type:CompilerType):Void {
		if (session.deferParameterUse(type, true))
			return;
		var uses = ProgramTypeUses.enumsOf(session, type);
		if (uses != null)
			uses.registerEnums(session);
	}

	/** Ask again for the retained specializations of `enums`, so unchanged incremental callers keep their names. */
	public function restore(enums:Array<TypedEnum>, retained:Map<String, Bool>):Void
		for (declaration in enums) {
			var origin = declaration.specializationOrigin,
				arguments = declaration.specializationArguments;
			if (origin != null && arguments != null
				&& retained.exists(declaration.name)
				&& session.hasEnum(origin)
				&& session.representation.typeNamesExist(arguments))
				discover(TInstance(NominalKind.Enum, DeclarationId.of(origin), arguments));
		}

	public function declaration(index:Int):TypedEnum {
		var type = session.programOutput.enumType(index), origin = switch type {
			case TInstance(_, name, _): name;
			default: throw new InternalError("Invalid enum request");
		};
		var source = session.enumDecls.getById(origin.symbol);
		if (source == null) throw new InternalError('Missing enum declaration "$origin"');
		var arguments = switch type {
			case TInstance(_, _, arguments): arguments;
			default: [];
		};
		var runtimeName = EnumRuntimeType.name(type);
		if (runtimeName == null) throw new InternalError('Missing enum runtime name for "$origin"');
		var resolvedName:String = runtimeName;
		return {
			name: resolvedName,
			specializationOrigin: origin.name,
			specializationArguments: arguments,
			isRecursive: isRecursive(origin.name),
			equatable: DeclaredConformance.hasId(session, type,
				compiler.types.DeclarationIndex.DeclarationId.EQUATABLE),
			hashable: DeclaredConformance.has(session, type, StdlibNames.HASHABLE),
			metadata: source.metadata,
			cases: [for (constructor in source.cases) {
				name: constructor.name, metadata: constructor.metadata, span: constructor.span,
				params: [for (parameter in constructor.params) storage(source.typeParameters, parameter, type)]
			}],
			span: source.span
		};
	}

	public function storage(parameters:Array<String>, parameter:AstEnumParameter, instance:CompilerType):CompilerType {
		var name = EnumRuntimeType.name(instance), origin = name == null ? null : EnumRuntimeType.declaration(name);
		// Non-regular recursive generic enums (e.g. E<T> -> Array<E<Array<T>>>) have an unbounded specialization
		// graph and keep Dynamic payload slots; regular recursive generic enums (e.g. Tree<T> -> Tree<T>) stay typed.
		if (parameters.length > 0 && origin != null && descriptorRecursion.isNonRegularRecursive(origin)) return TDynamic;
		return session.representation.enumParameterType(parameters, parameter, instance);
	}

	public function isRecursive(name:String):Bool return recursion.isRecursive(name);
}
