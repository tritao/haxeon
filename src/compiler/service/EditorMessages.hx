package compiler.service;

/**
 * What an editor asks of the session a project's check keeps, and what it gets back: values only, which the language server
 * reads with or without a server to ask (the browser's has none). `compiler.protocol.CompilerServerProtocol` puts them on the wire.
 */
class EditorMessages {
	/** The severity of a `ServedDiagnostic` that is a finding of a typed lint rule. */
	public static inline final LINT_SEVERITY = "Lint";
}

/** An editor's unsaved text of a file (`path`, absolute), which an analysis reads in place of the file's. */
typedef SourceOverlay = {
	final path:String;
	final text:String;
}

/**
 * What an editor asks of the session a project's check keeps (`Analyze`): the diagnostics of `files` (absolute paths), typed with
 * `overlays` in place of their files' text for that analysis only.
 */
typedef EditorAnalysis = {
	final files:Array<String>;
	final overlays:Array<SourceOverlay>;

	/** The typed lint rules to read of what the analysis typed, by file (`lint.ModuleLint`); a file left out is not linted. */
	final ?lint:Array<FileLint>;
}

/** The rules `EditorAnalysis.lint` asks for in `file`, one of its files. */
typedef FileLint = {
	final file:String;
	final rules:Array<String>;
}

/**
 * A diagnostic of an analysed file, as an editor shows it: its span as offsets into the text the analysis read (the overlay's,
 * else the file's), its severity (`Error` or `Warning`), its code and its message. A finding of a lint rule asked for
 * (`EditorAnalysis.lint`) has severity `EditorMessages.LINT_SEVERITY`, and the rule as its code.
 */
typedef ServedDiagnostic = {
	final start:Int;
	final end:Int;
	final severity:String;
	final code:String;
	final message:String;
}

/** What an editor asks at a position of a file (`Query`). */
enum abstract EditorQueryKind(String) to String {
	/** The declaration or type at the position, and its documentation. */
	var Hover = "hover";

	/** What may be written at the position. */
	var Completion = "completion";

	/** Where what the position names is declared. */
	var Definition = "definition";

	/** The file's declarations; the position is not read. */
	var DocumentSymbols = "documentSymbols";

	/** The call the position is in the arguments of: its signature, and the argument the position is in. */
	var SignatureHelp = "signatureHelp";

	/** Where in the file what the position names is declared and used. */
	var DocumentHighlights = "documentHighlights";

	/** The file's semantic tokens: those from the position to the query's `end`, or all of them when the end is not after it. */
	var SemanticTokens = "semanticTokens";

	/** The fixes of the diagnostics from the position to the query's `end`. */
	var CodeActions = "codeActions";

	/** The inlay hints from the position to the query's `end`. */
	var InlayHints = "inlayHints";

	/** Where the type of what the position names is declared. */
	var TypeDefinition = "typeDefinition";

	/** Where in the program what the position names is declared and used: every module's typed bodies are read. */
	var References = "references";

	/** The declarations in the program that implement or override what the position names. */
	var Implementations = "implementations";

	/** The name at the position a rename would change, if the program types. */
	var PrepareRename = "prepareRename";

	/** The edits that rename what the position names to the query's `text` across the program, if the program types. */
	var Rename = "rename";

	/** The program's declarations whose names contain the query's `text`; no file or position is read. */
	var WorkspaceSymbols = "workspaceSymbols";

	/** The function or method at the position, as the item of a call hierarchy. */
	var PrepareCallHierarchy = "prepareCallHierarchy";

	/** The calls in the program to the call hierarchy item `identity`; no file or position is read. */
	var IncomingCalls = "incomingCalls";

	/** The calls the call hierarchy item `identity` makes; no file or position is read. */
	var OutgoingCalls = "outgoingCalls";

	/** The class or interface at the position, as the item of a type hierarchy. */
	var PrepareTypeHierarchy = "prepareTypeHierarchy";

	/** The direct supertypes of the type hierarchy item `identity`; no file or position is read. */
	var Supertypes = "supertypes";

	/** The direct subtypes in the program of the type hierarchy item `identity`; no file or position is read. */
	var Subtypes = "subtypes";
}

/**
 * What an editor asks of the session a project's check keeps (`Query`): `kind` at `position`, an offset into the text the query
 * reads of `file` (absolute): its overlay's, else the file's. `overlays` are the editor's unsaved buffers, as for `Analyze`.
 */
typedef EditorQuery = {
	final kind:EditorQueryKind;
	final file:String;
	final position:Int;

	/** Where the range of `CodeActions` and `InlayHints` that starts at `position` ends; the other kinds give `position`. */
	final end:Int;

	final overlays:Array<SourceOverlay>;

	/** The new name of `Rename`, and what the names of `WorkspaceSymbols` contain. */
	final ?text:String;

	/** The hierarchy item of `IncomingCalls`, `OutgoingCalls`, `Supertypes` and `Subtypes`, as the session's answer named it. */
	final ?identity:String;
}

/**
 * A range of a file in an answer to an editor (`EditorAnswer`): offsets into the text the query read (the overlay's, else the
 * file's), and the same as editor positions (a line, and UTF-16 units into it), so an editor that holds no copy of the file can
 * show it.
 */
typedef ServedRange = {
	final path:String;
	final start:Int;
	final end:Int;
	final startLine:Int;
	final startCharacter:Int;
	final endLine:Int;
	final endCharacter:Int;
}

/** A text edit of an answer: `range` replaced by `text`. */
typedef ServedEdit = {
	final range:ServedRange;
	final text:String;
}

/**
 * A completion candidate (`compiler.service.LanguageService.CompletionItem`), with the edits it makes beside its own text: the
 * import an item from another module adds, which an editor applies without resolving the item again.
 */
typedef ServedCompletionItem = {
	final label:String;
	final kind:String;
	final detail:String;
	final sortText:Null<String>;
	final insertText:Null<String>;
	final edits:Array<ServedEdit>;
}

/** A declaration of a file (`compiler.service.LanguageService.DocumentSymbol`). */
typedef ServedSymbol = {
	final name:String;
	final kind:String;
	final detail:String;
	final range:ServedRange;
}

/**
 * The signature of the call a position is in the arguments of (`compiler.service.LanguageService.SignatureHelp`): its label, its
 * parameters' labels, the one the position is in, and the documentation of the callee and of each parameter, as Markdown.
 */
typedef ServedSignature = {
	final label:String;
	final parameters:Array<String>;
	final activeParameter:Int;
	final documentation:Null<String>;
	final parameterDocumentation:Null<Array<Null<String>>>;
}

/** A declaration or use of what a position names (`compiler.service.LanguageService.DocumentHighlight`); `write` when it assigns. */
typedef ServedHighlight = {
	final range:ServedRange;
	final write:Bool;
}

/**
 * A semantic token of the queried file (`compiler.service.LanguageService.SemanticToken`): offsets into the text the query read,
 * which is the editor's own text of the file, so the editor encodes them as it encodes its own tokens.
 */
typedef ServedToken = {
	final start:Int;
	final end:Int;
	final type:String;
	final modifiers:Array<String>;
}

/**
 * A fix of a diagnostic of the queried file (`compiler.service.LanguageService.CodeAction`): `diagnostic` has offsets into the text
 * the query read, the edits name their files, and `preferred` says an editor may apply it without asking.
 */
typedef ServedCodeAction = {
	final title:String;
	final preferred:Bool;
	final ?kind:String;
	final diagnostic:Null<ServedDiagnostic>;
	final edits:Array<ServedEdit>;
}

/** An inlay hint of the queried file (`compiler.service.LanguageService.InlayHint`), at an offset into the text the query read. */
typedef ServedHint = {
	final position:Int;
	final label:String;
	final kind:String;
	final paddingLeft:Bool;
	final paddingRight:Bool;
	final ?location:ServedRange;
}

/**
 * A declaration of the program (`compiler.service.LanguageService.WorkspaceSymbol`): its name, its kind, the declaration it is a
 * member of, and whether it is deprecated.
 */
typedef ServedWorkspaceSymbol = {
	final name:String;
	final kind:String;
	final container:Null<String>;
	final deprecated:Bool;
	final range:ServedRange;
}

/**
 * An item of a call or type hierarchy (`compiler.service.LanguageService.CallHierarchyItem`, `TypeHierarchyItem`). `identity` names
 * it to the session in the queries that follow from it; it is a symbol's, so it holds across edits that keep the declaration.
 */
typedef ServedHierarchyItem = {
	final identity:String;
	final name:String;
	final kind:String;
	final detail:String;
	final range:ServedRange;
}

/** The calls between a call hierarchy item and `item` (`compiler.service.LanguageService.CallHierarchyRelation`). */
typedef ServedCall = {
	final item:ServedHierarchyItem;
	final ranges:Array<ServedRange>;
}

/**
 * What the session answers an editor's `Query`. `loaded` is false when its program has not loaded the file, and the editor answers
 * the query itself; otherwise the field of the query's kind holds the answer, null or empty for none, and the others are absent.
 */
typedef EditorAnswer = {
	final loaded:Bool;

	/** `Hover`: what the position names, as code, and its documentation as Markdown (empty for none). */
	final ?hover:String;

	final ?documentation:String;

	/** `Definition`: where the position's name is declared. */
	final ?definition:ServedRange;

	/** `Completion`: the candidates, and whether the list is incomplete (more typing asks again). */
	final ?items:Array<ServedCompletionItem>;

	final ?incomplete:Bool;

	/** `DocumentSymbols`: the file's declarations. */
	final ?symbols:Array<ServedSymbol>;

	/** `SignatureHelp`: the signature of the call the position is in. */
	final ?signature:ServedSignature;

	/** `DocumentHighlights`: the declaration and uses in the file of what the position names. */
	final ?highlights:Array<ServedHighlight>;

	/** `SemanticTokens`: the file's tokens, in order. */
	final ?tokens:Array<ServedToken>;

	/** `CodeActions`: the fixes of the range's diagnostics. */
	final ?actions:Array<ServedCodeAction>;

	/** `InlayHints`: the range's hints. */
	final ?hints:Array<ServedHint>;

	/** `References` and `Implementations`: where in the program. */
	final ?locations:Array<ServedRange>;

	/** `PrepareRename`: the name a rename changes, and its text. */
	final ?target:ServedRange;

	final ?placeholder:String;

	/** `Rename`: the edits, in every file they change. */
	final ?edits:Array<ServedEdit>;

	/**
	 * Why the session will not answer a rename (the program does not type) or a hierarchy item's query (the item is gone), which the
	 * editor reports instead of answering itself; null otherwise.
	 */
	final ?refused:String;

	/** `WorkspaceSymbols`: the program's declarations that match. */
	final ?workspaceSymbols:Array<ServedWorkspaceSymbol>;

	/** `PrepareCallHierarchy` and `PrepareTypeHierarchy`: the item at the position. */
	final ?item:ServedHierarchyItem;

	/** `IncomingCalls` and `OutgoingCalls`: the calls, by the item at their other end. */
	final ?calls:Array<ServedCall>;

	/** `Supertypes` and `Subtypes`: the related types. */
	final ?types:Array<ServedHierarchyItem>;
}
