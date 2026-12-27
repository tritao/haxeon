package std.schema;

import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.ImportResolver;
import std.document.StructureEdit;
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Value;
import std.schema.Hxon;

/**
 * Immutable, typed HXON document snapshot wrapping `Binding<T>` with high-level
 * lossless field editing and reference-safe structural operations.
 */
class HxonDocument<T> {
	public final binding:Binding<T>;

	public function new(binding:Binding<T>) {
		this.binding = binding;
	}

	/** Parse and bind an HXON source string using the default 2-segment `HxonPath.blockPath` mapping. */
	@:generic public static function open<R>(source:String, schema:Schema, context:Context,
			?path:(Block) -> String):Result<HxonDocument<R>, String> {
		final bound = try Hxon.bind<R>(source, schema, context, path ?? HxonPath.blockPath);
		return Ok(new HxonDocument(bound));
	}

	/** As `open`, with the files the document imports, whose text `resolve` supplies (`Hxon.bindWithImports`). */
	@:generic public static function openWithImports<R>(source:String, schema:Schema, context:Context,
			@:escaping resolve:ImportResolver, ?path:(Block) -> String,
			sourcePath:String = ""):Result<HxonDocument<R>, String> {
		final bound = try Hxon.bindWithImports<R>(source, schema, context, path ?? HxonPath.blockPath, resolve,
			sourcePath);
		return Ok(new HxonDocument(bound));
	}

	/** Convenience alias for `HxonPath.blockPath`. */
	public static function blockPathOf(block:Block):String return HxonPath.blockPath(block);

	/** Convenience alias for `HxonPath.slug`. */
	public static function slug(label:String):String return HxonPath.slug(label);

	/** Lossless HXON source text of this snapshot's main file. Those of imported files are in `document.files`. */
	public var source(get, never):String;

	function get_source():String return binding.document.source;

	/** Strongly-typed bound root value. */
	public var value(get, never):T;

	function get_value():T return binding.value;

	/** Underlying parsed `std.document.Document`. */
	public var document(get, never):Document;

	function get_document():Document return binding.document;

	/** Underlying incremental `std.expression.Evaluator`. */
	public var model(get, never):Evaluator;

	function get_model():Evaluator return binding.model;

	/** Schema contract governing this document. */
	public var schema(get, never):Schema;

	function get_schema():Schema return binding.schema;

	/** Expression capability context (units and functions). */
	public var context(get, never):Context;

	function get_context():Context return binding.context;

	/** Look up an authored block by its explicit `#id`. */
	public function blockById(id:String):Null<Block> return binding.document.byId(id);

	/** Look up a block by explicit `#id`, falling back to its `blockPath`. */
	public function findBlock(idOrPath:String):Null<Block>
		return binding.document.byId(idOrPath) ?? binding.block(idOrPath);

	/** The path formulas name `block` by, or its `Binding.key` when it shares that path with other blocks. */
	public function blockPath(block:Block):String return binding.key(block) ?? binding.path(block);

	/** Look up the source block owning a resolved field key, including defaulted fields. */
	public function owner(key:String):Null<Block> return binding.owner(key);

	/** Where the value of a field comes from (`Binding.fieldProvenance`). */
	public function fieldProvenance(block:Block, name:String):Null<FieldProvenance>
		return binding.fieldProvenance(block, name);

	/** Replace scalar literals in a single lossless transaction. */
	public function edit(changes:Array<{field:Field, value:Value}>):Result<HxonDocument<T>, String> {
		final next = try binding.edit(changes);
		return Ok(new HxonDocument(next));
	}

	/** Replace scalar literals with an optional trusted incremental projector. */
	public function editProjected(changes:Array<{field:Field, value:Value}>,
			project:Null<(Evaluator) -> Null<T>>):Result<HxonDocument<T>, String> {
		final next = try binding.editProjected(changes, project);
		return Ok(new HxonDocument(next));
	}

	/** Losslessly edit a single literal field by block `#id` (or block path) and field name. */
	public function editField(blockId:String, fieldName:String, value:Value):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		final field = block.field(fieldName);
		if (field == null) return Err('Missing field $fieldName on block #$blockId');
		return edit([{field: field, value: value}]);
	}

	/** Losslessly insert an unset optional field or replace an existing field's expression. */
	public function setField(blockId:String, fieldName:String, exprText:String,
			?replace:String):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		final nextDoc = switch binding.document.setField(block, fieldName, exprText, replace) {
			case Ok(updated): updated;
			case Err(problem): return Err(problem.describe(binding.document.source));
		}
		final nextBinding = try binding.rebind(nextDoc);
		return Ok(new HxonDocument(nextBinding));
	}

	/** Losslessly remove an optional field assignment and rebind. */
	public function removeField(blockId:String, fieldName:String):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		final field = block.field(fieldName);
		if (field == null) return Err('Missing field $fieldName on block #$blockId');
		final nextDoc = switch binding.document.removeField(field) {
			case Ok(updated): updated;
			case Err(problem): return Err(problem.describe(binding.document.source));
		}
		final nextBinding = try binding.rebind(nextDoc);
		return Ok(new HxonDocument(nextBinding));
	}

	/** Apply coordinated structural edits (`Rename`, `Move`, `Insert`, `Delete`) atomically. */
	public function restructure(changes:Array<StructureEdit>):Result<HxonDocument<T>, String> {
		final nextBinding = try binding.restructure(changes);
		return Ok(new HxonDocument(nextBinding));
	}

	/** Rename a block label atomically via `StructureEdit.Rename`, rewriting all references. */
	public function renameBlock(blockId:String, newLabel:String, labelIndex:Int = 0):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		return restructure([StructureEdit.Rename(block, labelIndex, newLabel)]);
	}

	/** Give a block an `#id`, or replace the one it has together with every `#id` reference to it. */
	public function identifyBlock(blockId:String, newId:String):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		return restructure([StructureEdit.Identify(block, newId)]);
	}

	/** Reparent a block atomically via `StructureEdit.Move`, preserving `#id` and internal source. */
	public function moveBlock(blockId:String, targetParentId:String):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		final targetParent = findBlock(targetParentId);
		if (targetParent == null) return Err('Unknown target parent block ID #$targetParentId');
		return restructure([StructureEdit.Move(block, targetParent)]);
	}

	/** Insert a new child block fragment into `parentBlockId` atomically via `StructureEdit.Insert`. */
	public function insertBlock(parentBlockId:String, blockSource:String):Result<HxonDocument<T>, String> {
		final parent = findBlock(parentBlockId);
		if (parent == null) return Err('Unknown parent block ID #$parentBlockId');
		return restructure([StructureEdit.Insert(parent, blockSource)]);
	}

	/**
	 * Delete a block atomically via `StructureEdit.Delete`.
	 *
	 * Rejects root deletion and any deletion that would leave dangling formula or schema-default
	 * references, leaving this snapshot unchanged.
	 */
	public function deleteBlock(blockId:String):Result<HxonDocument<T>, String> {
		final block = findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		return restructure([StructureEdit.Delete(block)]);
	}

	/** Recheck host capabilities, optionally invalidating keys reading changed external state. */
	public function refresh(?invalidate:Array<String>):Result<HxonDocument<T>, String> {
		final nextBinding = try binding.refresh(invalidate);
		return Ok(new HxonDocument(nextBinding));
	}

	/** Rebind raw HXON source text using this document's schema, context, path mapping, and decoder. */
	public function rebindSource(nextSource:String, incremental:Bool = true):Result<HxonDocument<T>, String> {
		final nextBinding = try binding.rebindSource(nextSource, incremental);
		return Ok(new HxonDocument(nextBinding));
	}
}
