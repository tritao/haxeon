package compiler.doc;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.doc.Documentation.DocumentationComment;
import compiler.doc.Documentation.DocumentationTools;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstTypeAlias;

/** Where a member is written. */
private typedef MemberPlace = {
	final span:SourceSpan;
	final metadata:Null<Array<AstMetadata>>;
}

/** Where a type is written, and its members by name. */
private typedef DeclarationPlace = {
	final span:SourceSpan;
	final metadata:Null<Array<AstMetadata>>;
	final members:() -> Map<String, MemberPlace>;
}

/**
 * The doc comments of declarations a typer copies into a program (a JSON Schema's descriptions). The AST does not hold comments,
 * so they are read from the declaring file's text: code made from one must read the file's `FactAspect.Snapshot`.
 *
 * They are looked for by name in `written`, the syntax of this build (`SemanticProgram.written`). A declaration of the program
 * itself can be an earlier build's, which edits of comments leave as it was: in a file whose text is let go of, and at a place
 * the declaration has left.
 */
class DeclarationComments {
	final places:Map<String, DeclarationPlace> = [];
	/** `DeclarationPlace.members` of the types looked in, made once: a type is asked for each of its members. */
	final memberPlaces:Map<String, Map<String, MemberPlace>> = [];
	final scanned:runtime.ObjectMap<SourceFile, Array<DocumentationComment>> = new runtime.ObjectMap();

	/**
	 * How many names are looked for in the declarations one by one before all are indexed: a build typing a body or two asks for a
	 * few, and indexing every declaration of the program costs more than looking.
	 */
	static inline final MAX_SCANS = 8;

	final written:AstProgram;
	var scans = 0;
	var indexed = false;

	public function new(written:AstProgram)
		this.written = written;

	/** The place of the type `name`: of two declarations of the name, the one `index` sets last. */
	function placeNamed(name:String):Null<DeclarationPlace> {
		var known = places.get(name);
		if (known != null || indexed)
			return known;
		if (++scans > MAX_SCANS) {
			index();
			return places.get(name);
		}
		var found:Null<DeclarationPlace> = null;
		for (decl in written.classes)
			if (decl.name == name)
				found = classPlace(decl);
		if (found == null)
			for (decl in written.interfaces)
				if (decl.name == name)
					found = interfacePlace(decl);
		if (found == null)
			for (decl in written.abstracts)
				if (decl.name == name)
					found = abstractPlace(decl);
		if (found == null)
			for (decl in written.enums)
				if (decl.name == name)
					found = enumPlace(decl);
		if (found == null)
			for (decl in written.aliases)
				if (decl.name == name)
					found = aliasPlace(decl);
		if (found != null)
			places.set(name, found);
		return found;
	}

	function index():Void {
		indexed = true;
		for (decl in written.aliases)
			places.set(decl.name, aliasPlace(decl));
		for (decl in written.enums)
			places.set(decl.name, enumPlace(decl));
		for (decl in written.abstracts)
			places.set(decl.name, abstractPlace(decl));
		for (decl in written.interfaces)
			places.set(decl.name, interfacePlace(decl));
		for (decl in written.classes)
			places.set(decl.name, classPlace(decl));
	}

	static function aliasPlace(decl:AstTypeAlias):DeclarationPlace
		return {span: decl.span, metadata: decl.metadata, members: switch decl.type {
			case AnonymousType(fields): () -> [for (field in fields) field.name => placeOf(field.span, field.metadata)];
			default: noMembers;
		}
		};

	static function enumPlace(decl:AstEnum):DeclarationPlace
		return {
			span: decl.span,
			metadata: decl.metadata,
			members: () -> [for (entry in decl.cases) entry.name => placeOf(entry.span, entry.metadata)]
		};

	static function abstractPlace(decl:AstAbstract):DeclarationPlace
		return {span: decl.span, metadata: decl.metadata, members: noMembers};

	static function interfacePlace(decl:AstInterface):DeclarationPlace
		return {
			span: decl.span,
			metadata: null,
			members: () -> [for (method in decl.methods) method.name => placeOf(method.span, method.metadata)]
		};

	static function classPlace(decl:AstClass):DeclarationPlace
		return {
			span: decl.span,
			metadata: decl.metadata,
			members: () -> [for (field in decl.fields) field.name => placeOf(field.span, field.metadata)]
		};

	static function placeOf(span:SourceSpan, metadata:Null<Array<AstMetadata>>):MemberPlace
		return {span: span, metadata: metadata};

	static function noMembers():Map<String, MemberPlace>
		return [];

	/** The doc comment of the type `name`, which the program holds at `span`. */
	public function ofType(name:String, span:SourceSpan, metadata:Null<Array<AstMetadata>>):Documentation {
		var place = placeNamed(name);
		// A program that loads its modules as they are asked for holds each as it is written now.
		return place == null ? at(span, metadata) : at(place.span, place.metadata);
	}

	/** The doc comment of `member` (a field, constructor or method) of the type `owner`, which the program holds at `span`. */
	public function ofMember(owner:String, member:String, span:SourceSpan,
			metadata:Null<Array<AstMetadata>>):Documentation {
		var members = memberPlaces.get(owner);
		if (members == null) {
			var declaration = placeNamed(owner);
			if (declaration != null)
				memberPlaces.set(owner, members = declaration.members());
		}
		var place = members == null ? null : members.get(member);
		return place == null ? at(span, metadata) : at(place.span, place.metadata);
	}

	/** The doc comment of the declaration at `span`, written before it or before its first annotation. */
	function at(span:SourceSpan, metadata:Null<Array<AstMetadata>>):Documentation {
		var file = span.file.origin, comments = scanned.get(file);
		if (comments == null)
			scanned.set(file, comments = DocumentationTools.scan(file));
		var found = DocumentationTools.forSpan(file, comments, span);
		if (found.lines.length == 0 && metadata != null && metadata.length > 0
			&& metadata[0].span.file.origin == file)
			found = DocumentationTools.forSpan(file, comments, metadata[0].span);
		return found;
	}

	/** The prose of `documentation`: its lines without the `@param`, `@return` and other tag lines, trimmed. */
	public static function prose(documentation:Documentation):String
		return [
			for (line in documentation.lines)
				if (!isTag(line)) line
		].join("\n").trim();

	static function isTag(line:String):Bool {
		if (line.byteLength() < 2 || line.utf8Bytes().get(0) != "@".code)
			return false;
		var code = line.utf8Bytes().get(1);
		return code >= "a".code && code <= "z".code;
	}
}
