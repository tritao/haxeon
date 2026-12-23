package compiler.types.typing;

import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;

/** Read-only forwarding declared on an abstract, without implicit conversion to its storage type. */
class AbstractForwarding {
	/** Named field reads only; forwarding never grants assignment or implicit conversion. */
	public static function classStorage(session:TypingSession, type:CompilerType, member:String):Null<CompilerType> {
		return switch type {
			case TAbstract(name, _, underlying):
				var declaration = session.declarations.abstracts.getById(name.symbol);
				if (declaration == null || !allowed(declaration, member)) null;
				else switch underlying {
					case TInstance(Class, _, _): underlying;
					default: null;
				}
			default: null;
		};
	}

	public static function arrayStorage(session:TypingSession, type:CompilerType,
			member:Null<String>):Null<CompilerType> {
		return switch type {
			case TAbstract(name, _, underlying):
				var declaration = session.declarations.abstracts.getById(name.symbol);
				if (declaration == null || !allowed(declaration, member)) null;
				else switch underlying {
					case TArray(_): underlying;
					default: null;
				}
			default: null;
		};
	}

	/** The `Map` an abstract forwards `member` to (`@:forward`), or with a null `member` its `@:arrayAccess` to; null otherwise. */
	public static function mapStorage(session:TypingSession, type:CompilerType,
			member:Null<String>):Null<CompilerType> {
		return switch type {
			case TAbstract(name, _, underlying):
				var declaration = session.declarations.abstracts.getById(name.symbol);
				if (declaration == null || !allowed(declaration, member)) null;
				else switch underlying {
					case TMap(_, _): underlying;
					default: null;
				}
			default: null;
		};
	}

	/** Whether `value[index]` reads a value of `type`, an abstract: by its method, or by forwarding to the collection it is over. */
	public static function readsByIndex(session:TypingSession, type:CompilerType):Bool
		return accessMethod(session, type, false) != null || arrayStorage(session, type, null) != null
			|| mapStorage(session, type, null) != null;

	/**
	 * The method an abstract declares `@:arrayAccess` for indexing a value of `type`: the read `value[index]` with one argument,
	 * the store `value[index] = stored` with two, as Haxe has them. Null when it declares none. The declaration has at most
	 * one of each (`DeclarationIndex.validateIndexMethods`).
	 */
	public static function accessMethod(session:TypingSession, type:CompilerType, store:Bool):Null<String> {
		var declaration = switch type {
			case TAbstract(name, _, _): session.declarations.abstracts.getById(name.symbol);
			default: null;
		};
		if (declaration == null)
			return null;
		var arity = store ? 2 : 1;
		for (method in declaration.methods)
			if (!method.isStatic && method.arguments.length == arity
				&& compiler.syntax.AstFunctions.hasMetadata(method, "arrayAccess"))
				return method.name;
		return null;
	}

	static function allowed(declaration:AstAbstract, member:Null<String>):Bool {
		if (declaration.metadata == null)
			return false;
		for (entry in declaration.metadata) {
			if (member == null && entry.name == "arrayAccess")
				return true;
			if (member != null && entry.name == "forward")
				for (argument in entry.arguments)
					switch argument {
						case AstExpression.Variable(name, _) if (name == member):
							return true;
						default:
					}
		}
		return false;
	}
}
