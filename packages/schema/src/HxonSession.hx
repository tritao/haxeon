package std.schema;

import std.Comparison;
import std.collections.ReadonlyArray;
import std.document.Block;
import std.document.StructureEdit;
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
import std.expression.Units;
import std.expression.Value;

/** Hierarchical scene-tree projection of an HXON block. */
typedef HxonSceneNode = {
	final id:String;
	final kind:String;
	final label:String;
	final parentId:Null<String>;
	final path:String;
	final depth:Int;
	final childIds:Array<String>;
	final hasExplicitId:Bool;
}

/** Resolved driving field target for "jump to driving field" navigation in an inspector. */
typedef HxonFieldTarget = {
	final key:String;
	final blockId:String;
	final blockKind:String;
	final blockLabel:String;
	final blockPath:String;
	final fieldName:String;
}

/** Inspector projection for one authored, defaulted, or unset optional field on an HXON block. */
typedef HxonInspectorRow = {
	final blockId:String;
	final fieldName:String;
	final schemaType:String;
	final required:Bool;
	final displayValue:String;
	final rawExpression:Null<String>;
	final evaluatedValue:Null<Value>;
	final unitSuffix:Null<String>;
	final isFormula:Bool;
	final isSet:Bool;
	final isEditableLiteral:Bool;
	final drivingTargets:Array<HxonFieldTarget>;
	/** The texts the schema allows, for a choice, or null for any. */
	final values:Null<ReadonlyArray<String>>;
	/** Where the value comes from, null for an unset field. */
	final provenance:Null<FieldProvenance>;
}

/**
 * Optional domain lifecycle and custom-projection hooks for `HxonSession<T>`.
 *
 * Domain engines (such as incremental CAD/BIM evaluators) can supply `onEditField`
 * to plug in `editProjected` fast paths, `onValidate` to reject semantically invalid
 * snapshots before they are published, `onChange` to sync live views, and `onDispose`
 * to release native resources.
 */
typedef HxonSessionHooks<T> = {
	final ?onEditField:(current:HxonDocument<T>, blockId:String, fieldName:String,
		value:Value) -> Result<HxonDocument<T>, String>;
	final ?onValidate:(previous:HxonDocument<T>, candidate:HxonDocument<T>, isPreview:Bool) -> Result<Void, String>;
	final ?onChange:(previous:HxonDocument<T>, next:HxonDocument<T>, isPreview:Bool) -> Void;
	final ?onDispose:(current:HxonDocument<T>) -> Void;
}

private typedef LiteralEditMeta = {
	final blockId:String;
	final fieldName:String;
	final beforeValue:Value;
	final afterValue:Value;
}

private typedef HistorySnapshot<T> = {
	final document:HxonDocument<T>;
	final description:String;
	final literalEdit:Null<LiteralEditMeta>;
}

private typedef ActiveDrag<T> = {
	final blockId:String;
	final fieldName:String;
	final preDragDoc:HxonDocument<T>;
	final preDragValue:Value;
	var hasPreviewUpdate:Bool;
	var lastPreviewValue:Null<Value>;
}

/**
 * Generic, strongly-typed interactive editing session for any schema-bound HXON document.
 *
 * Provides:
 * - Pre-order scene-tree projection (`sceneTree`, `sceneNode`)
 * - Formula-aware inspector rows with resolved `drivingTargets` ("jump to driving field")
 * - 60 Hz interactive drag preview (`beginDrag` / `updateDrag` / `commitDrag` / `cancelDrag`)
 * - Lossless literal, expression, and structural editing (`editField`, `setFieldExpression`,
 *   `removeField`, `renameBlock`, `moveBlock`, `insertBlock`, guarded `deleteBlock`)
 * - Bounded immutable undo/redo snapshot history and dirty tracking
 */
class HxonSession<T> implements std.Disposable {
	public static inline final DEFAULT_MAX_HISTORY:Int = 256;

	public var path(default, null):Null<String>;
	public var revision(default, null):Int = 0;
	public var isDisposed(default, null):Bool = false;

	final maxHistory:Int;
	final hooks:Null<HxonSessionHooks<T>>;
	var committed:HxonDocument<T>;
	var preview:Null<HxonDocument<T>> = null;
	var activeDrag:Null<ActiveDrag<T>> = null;
	var saved:HxonDocument<T>;
	final undoStack:Array<HistorySnapshot<T>> = [];
	final redoStack:Array<HistorySnapshot<T>> = [];

	public function new(document:HxonDocument<T>, ?path:String, ?hooks:HxonSessionHooks<T>,
			maxHistory:Int = DEFAULT_MAX_HISTORY) {
		this.committed = document;
		this.path = path;
		this.hooks = hooks;
		this.maxHistory = maxHistory > 0 ? maxHistory : DEFAULT_MAX_HISTORY;
		this.saved = document;
	}

	/** Parse, bind, and open a new interactive session in one step. */
	@:generic public static function open<R>(source:String, schema:Schema, context:Context,
			?blockPath:(Block) -> String, ?filePath:String, ?hooks:HxonSessionHooks<R>,
			maxHistory:Int = 256):Result<HxonSession<R>, String> {
		final doc = try HxonDocument.open<R>(source, schema, context, blockPath);
		return Ok(new HxonSession(doc, filePath, hooks, maxHistory));
	}

	/** Active bound document (live drag preview if dragging, committed snapshot otherwise). */
	public var document(get, never):HxonDocument<T>;

	function get_document():HxonDocument<T> return activeDocument();

	/** Last committed document snapshot (unchanged during an uncommitted drag preview). */
	public var committedDocument(get, never):HxonDocument<T>;

	function get_committedDocument():HxonDocument<T> return committed;

	/** Active strongly-typed root value. */
	public var value(get, never):T;

	function get_value():T return activeDocument().value;

	/** Active `Binding<T>` snapshot. */
	public var binding(get, never):Binding<T>;

	function get_binding():Binding<T> return activeDocument().binding;

	/** Committed lossless HXON source text (remains unchanged during an uncommitted drag preview). */
	public var source(get, never):String;

	function get_source():String return committed.source;

	/** Live HXON source text, reflecting an active drag preview if one is in progress. */
	public var previewSource(get, never):String;

	function get_previewSource():String return activeDocument().source;

	/** Whether the committed HXON source, or that of an imported file, differs from the last opened or saved snapshot. */
	public var dirty(get, never):Bool;

	function get_dirty():Bool return !committed.document.sameText(saved.document);

	/** Whether an interactive drag preview transaction is currently active. */
	public var isDragging(get, never):Bool;

	function get_isDragging():Bool return activeDrag != null;

	public var canUndo(get, never):Bool;

	function get_canUndo():Bool return !isDisposed && activeDrag == null && undoStack.length > 0;

	public var canRedo(get, never):Bool;

	function get_canRedo():Bool return !isDisposed && activeDrag == null && redoStack.length > 0;

	public var undoCount(get, never):Int;

	function get_undoCount():Int return undoStack.length;

	public var redoCount(get, never):Int;

	function get_redoCount():Int return redoStack.length;

	/** Mark the current committed source as saved, clearing the `dirty` flag. */
	public function markSaved(?savedPath:String):Void {
		if (savedPath != null) path = savedPath;
		saved = committed;
	}

	/** Hierarchical pre-order scene-tree projection of all blocks in the active HXON document. */
	public function sceneTree():Array<HxonSceneNode> {
		if (isDisposed) return [];
		final doc = activeDocument();
		final nodes:Array<HxonSceneNode> = [];
		for (root in doc.document.roots) collectSceneNodes(doc, root, null, 0, nodes);
		return nodes;
	}

	/** Look up a single scene-tree node by block `#id` or resolved block path. */
	public function sceneNode(blockId:String):Null<HxonSceneNode> {
		for (node in sceneTree()) {
			if (node.id == blockId || node.path == blockId) return node;
		}
		return null;
	}

	/**
	 * Build inspector rows for a block: explicitly authored fields first (in source order),
	 * followed by defaulted and unset optional schema fields (sorted alphabetically).
	 *
	 * Formula rows expose `isFormula = true`, `isEditableLiteral = false`, and resolved
	 * `drivingTargets` via `binding.model.dependencies(key)` + `binding.owner(depKey)`.
	 */
	public function inspectorRows(blockId:String):Array<HxonInspectorRow> {
		if (isDisposed) return [];
		final active = activeDocument();
		final block = active.findBlock(blockId);
		if (block == null) return [];
		final model = active.model;
		final blockPath = active.blockPath(block);
		final resolvedBlockId = blockIdOf(active, block);
		final rule = active.schema.rule(block.kind);

		final rows:Array<HxonInspectorRow> = [];
		final seen = new Map<String, Bool>();

		for (field in block.fields) {
			seen.set(field.name, true);
			final fieldRule = rule?.fields?.get(field.name);
			final key = blockPath + "." + field.name;
			final evalVal = resolveOptionalValue(model, key);
			final suffix = literalUnitSuffix(field.expression);
			rows.push({
				blockId: resolvedBlockId,
				fieldName: field.name,
				schemaType: fieldRule == null ? "Any" : fieldRule.type,
				required: fieldRule == null ? false : fieldRule.required,
				displayValue: formatDisplayValue(evalVal, suffix, active.context),
				rawExpression: field.text(),
				evaluatedValue: evalVal,
				unitSuffix: suffix,
				isFormula: isFormulaExpression(field.expression),
				isSet: true,
				isEditableLiteral: isEditableLiteralExpression(field.expression),
				drivingTargets: resolveDrivingTargets(active, model, key),
				values: fieldRule?.values,
				provenance: Explicit(field)
			});
		}

		if (rule != null) {
			final remaining:Array<String> = [];
			for (fieldName in rule.fields.keys()) {
				if (!seen.exists(fieldName)) remaining.push(fieldName);
			}
			remaining.sort((a, b) -> Comparison.compare(a, b));
			for (fieldName in remaining) {
				final fieldRule = rule.fields.get(fieldName);
				if (fieldRule == null) continue;
				final key = blockPath + "." + fieldName;
				final evalVal = resolveOptionalValue(model, key);
				final provenance = active.fieldProvenance(block, fieldName);
				final fallback = provenance?.value();
				final suffix = fallback == null ? null : literalUnitSuffix(fallback);
				rows.push({
					blockId: resolvedBlockId,
					fieldName: fieldName,
					schemaType: fieldRule.type,
					required: fieldRule.required,
					displayValue: formatDisplayValue(evalVal, suffix, active.context),
					rawExpression: null,
					evaluatedValue: evalVal,
					unitSuffix: suffix,
					isFormula: fallback == null ? false : isFormulaExpression(fallback),
					isSet: false,
					isEditableLiteral: false,
					drivingTargets: resolveDrivingTargets(active, model, key),
					values: fieldRule.values,
					provenance: provenance
				});
			}
		}

		return rows;
	}

	/** Look up a single inspector row by block `#id` (or path) and field name. */
	public function inspectorRow(blockId:String, fieldName:String):Null<HxonInspectorRow> {
		for (row in inspectorRows(blockId)) {
			if (row.fieldName == fieldName) return row;
		}
		return null;
	}

	/** Resolve direct driving field targets for a specific block field ("jump to driving field"). */
	public function drivingTargets(blockId:String, fieldName:String):Array<HxonFieldTarget> {
		final row = inspectorRow(blockId, fieldName);
		return row == null ? [] : row.drivingTargets;
	}

	/**
	 * Begin a 60 Hz interactive drag preview on an editable literal field.
	 *
	 * Rejects formula fields cleanly so callers can jump to a driving field instead.
	 * Does not modify committed `source` or push onto undo history until `commitDrag()`.
	 */
	public function beginDrag(blockId:String, fieldName:String):Result<Void, String> {
		if (isDisposed) return Err("HXON session has been disposed");
		if (activeDrag != null) return Err("An interactive drag is already in progress");
		final block = committed.findBlock(blockId);
		if (block == null) return Err('Unknown block ID #$blockId');
		final field = block.field(fieldName);
		if (field == null) return Err('Missing field $fieldName on block #$blockId');
		if (!isEditableLiteralExpression(field.expression)) {
			return Err('Field $fieldName on block #$blockId is a formula or non-scalar expression; edit its driving field instead');
		}
		final key = committed.blockPath(block) + "." + fieldName;
		final currentValue = switch committed.model.resolve(key) {
			case Ok(v): v;
			case Err(e): return Err(e);
		}
		activeDrag = {
			blockId: blockId,
			fieldName: fieldName,
			preDragDoc: committed,
			preDragValue: currentValue,
			hasPreviewUpdate: false,
			lastPreviewValue: null
		};
		return Ok();
	}

	/** Advance the active drag preview to `value` without polluting committed `source` or undo history. */
	public function updateDrag(value:Value):Result<Void, String> {
		if (isDisposed) return Err("HXON session has been disposed");
		final drag = activeDrag;
		if (drag == null) return Err("No active drag in progress");
		final current = activeDocument();
		final next = try applyFieldEdit(current, drag.blockId, drag.fieldName, value);
		_ = try validateTransition(current, next, true);
		preview = next;
		drag.hasPreviewUpdate = true;
		drag.lastPreviewValue = value;
		revision++;
		notifyChange(current, next, true);
		return Ok();
	}

	/**
	 * Commit the active drag preview to `source` via a single lossless commit and push ONE undo entry.
	 *
	 * If no preview value changed relative to the pre-drag source, ends the drag without pushing undo.
	 */
	public function commitDrag():Result<Void, String> {
		if (isDisposed) return Err("HXON session has been disposed");
		final drag = activeDrag;
		if (drag == null) return Err("No active drag in progress");
		final next = preview;
		if (!drag.hasPreviewUpdate || next == null) {
			activeDrag = null;
			preview = null;
			return Ok();
		}
		if (next.document.sameText(drag.preDragDoc.document)) {
			final previous = committed;
			committed = next;
			preview = null;
			activeDrag = null;
			if (previous != next) notifyChange(previous, next, false);
			return Ok();
		}
		_ = try validateTransition(committed, next, false);
		final previous = committed;
		final finalVal = drag.lastPreviewValue;
		pushUndo({
			document: drag.preDragDoc,
			description: 'Drag #${drag.blockId}.${drag.fieldName}',
			literalEdit: finalVal == null ? null : {
				blockId: drag.blockId,
				fieldName: drag.fieldName,
				beforeValue: drag.preDragValue,
				afterValue: finalVal
			}
		});
		committed = next;
		preview = null;
		activeDrag = null;
		revision++;
		notifyChange(previous, next, false);
		return Ok();
	}

	/** Cancel the active drag preview and restore the exact pre-drag source and bound state. */
	public function cancelDrag():Result<Void, String> {
		if (isDisposed) return Err("HXON session has been disposed");
		final drag = activeDrag;
		if (drag == null) return Err("No active drag in progress");
		final currentPreview = preview;
		if (!drag.hasPreviewUpdate || currentPreview == null) {
			activeDrag = null;
			preview = null;
			return Ok();
		}
		final editHook = hooks?.onEditField;
		var restored = drag.preDragDoc;
		if (editHook != null) {
			switch editHook(currentPreview, drag.blockId, drag.fieldName, drag.preDragValue) {
				case Ok(candidate) if (candidate.document.sameText(drag.preDragDoc.document)):
					restored = candidate;
				default:
			}
		}
		_ = try validateTransition(currentPreview, restored, false);
		committed = restored;
		preview = null;
		activeDrag = null;
		revision++;
		notifyChange(currentPreview, restored, false);
		return Ok();
	}

	/** Losslessly edit a literal field via `Binding.edit`, preserving comments, formatting, and formulas. */
	public function editField(blockId:String, fieldName:String, value:Value):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final beforeBlock = previous.findBlock(blockId);
		final beforeValue:Null<Value> = if (beforeBlock != null) {
			resolveOptionalValue(previous.model, previous.blockPath(beforeBlock) + "." + fieldName);
		} else {
			null;
		}

		final next = try applyFieldEdit(previous, blockId, fieldName, value);
		if (next.document.sameText(previous.document)) {
			committed = next;
			return Ok();
		}
		_ = try validateTransition(previous, next, false);
		pushUndo({
			document: previous,
			description: 'Edit #$blockId.$fieldName',
			literalEdit: beforeValue == null ? null : {
				blockId: blockId,
				fieldName: fieldName,
				beforeValue: beforeValue,
				afterValue: value
			}
		});
		committed = next;
		revision++;
		notifyChange(previous, next, false);
		return Ok();
	}

	/** Losslessly insert an unset optional field or replace a field's expression via `Document.setField`. */
	public function setFieldExpression(blockId:String, fieldName:String, exprText:String,
			?replace:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.setField(blockId, fieldName, exprText, replace);
		return commitChange(previous, next, 'Set #$blockId.$fieldName');
	}

	/** Losslessly remove an optional field assignment via `Document.removeField`. */
	public function removeField(blockId:String, fieldName:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.removeField(blockId, fieldName);
		return commitChange(previous, next, 'Remove #$blockId.$fieldName');
	}

	/** Apply coordinated structural edits atomically. */
	public function restructure(changes:Array<StructureEdit>):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.restructure(changes);
		return commitChange(previous, next, "Restructure document");
	}

	/** Rename a block label atomically via `StructureEdit.Rename`, rewriting all references. */
	public function renameBlock(blockId:String, newLabel:String, labelIndex:Int = 0):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.renameBlock(blockId, newLabel, labelIndex);
		return commitChange(previous, next, 'Rename #$blockId to "$newLabel"');
	}

	/** Give a block an `#id`, or replace the one it has together with every `#id` reference to it. */
	public function identifyBlock(blockId:String, newId:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.identifyBlock(blockId, newId);
		return commitChange(previous, next, 'Identify #$blockId as #$newId');
	}

	/** Reparent a block atomically via `StructureEdit.Move`, preserving `#id`, comments, and formatting. */
	public function moveBlock(blockId:String, targetParentId:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.moveBlock(blockId, targetParentId);
		return commitChange(previous, next, 'Move #$blockId into #$targetParentId');
	}

	/** Insert a new child block fragment into `parentBlockId` atomically via `StructureEdit.Insert`. */
	public function insertBlock(parentBlockId:String, blockSource:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.insertBlock(parentBlockId, blockSource);
		return commitChange(previous, next, 'Insert block in #$parentBlockId');
	}

	/**
	 * Delete a block atomically via `StructureEdit.Delete`.
	 *
	 * Rejects root deletion and any deletion leaving dangling formula or schema-default references.
	 */
	public function deleteBlock(blockId:String):Result<Void, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final previous = committed;
		final next = try previous.deleteBlock(blockId);
		return commitChange(previous, next, 'Delete #$blockId');
	}

	/** Undo the most recent committed edit, restoring exact HXON source and typed binding. */
	public function undo():Result<Bool, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final entry = undoStack.pop();
		if (entry == null) return Ok(false);
		final previous = committed;
		final restored = switch restoreSnapshot(entry, true) {
			case Ok(next): next;
			case Err(error):
				undoStack.push(entry);
				return Err(error);
		}
		redoStack.push({
			document: previous,
			description: entry.description,
			literalEdit: entry.literalEdit
		});
		committed = restored;
		revision++;
		notifyChange(previous, restored, false);
		return Ok(true);
	}

	/** Redo the most recently undone edit, restoring exact HXON source and typed binding. */
	public function redo():Result<Bool, String> {
		final guard = ensureEditable();
		if (guard != null) return Err(guard);
		final entry = redoStack.pop();
		if (entry == null) return Ok(false);
		final previous = committed;
		final restored = switch restoreSnapshot(entry, false) {
			case Ok(next): next;
			case Err(error):
				redoStack.push(entry);
				return Err(error);
		}
		undoStack.push({
			document: previous,
			description: entry.description,
			literalEdit: entry.literalEdit
		});
		committed = restored;
		revision++;
		notifyChange(previous, restored, false);
		return Ok(true);
	}

	/** Release session history and invoke the optional `onDispose` hook (idempotent). */
	public function dispose():Void {
		if (isDisposed) return;
		isDisposed = true;
		final disposeHook = hooks?.onDispose;
		if (disposeHook != null) disposeHook(activeDocument());
		preview = null;
		activeDrag = null;
		undoStack.truncate(0);
		redoStack.truncate(0);
	}

	function activeDocument():HxonDocument<T> return preview ?? committed;

	function ensureEditable():Null<String> {
		if (isDisposed) return "HXON session has been disposed";
		if (activeDrag != null) return "Cannot modify document while a drag is in progress; commit or cancel first";
		return null;
	}

	function applyFieldEdit(current:HxonDocument<T>, blockId:String, fieldName:String,
			value:Value):Result<HxonDocument<T>, String> {
		final editHook = hooks?.onEditField;
		if (editHook != null) return editHook(current, blockId, fieldName, value);
		return current.editField(blockId, fieldName, value);
	}

	function validateTransition(previous:HxonDocument<T>, candidate:HxonDocument<T>,
			isPreview:Bool):Result<Void, String> {
		final validateHook = hooks?.onValidate;
		if (validateHook != null) return validateHook(previous, candidate, isPreview);
		return Ok();
	}

	function notifyChange(previous:HxonDocument<T>, next:HxonDocument<T>, isPreview:Bool):Void {
		final changeHook = hooks?.onChange;
		if (changeHook != null) changeHook(previous, next, isPreview);
	}

	function pushUndo(snapshot:HistorySnapshot<T>):Void {
		undoStack.push(snapshot);
		while (undoStack.length > maxHistory) undoStack.shift();
		redoStack.truncate(0);
	}

	function commitChange(previous:HxonDocument<T>, next:HxonDocument<T>, description:String):Result<Void, String> {
		if (next.document.sameText(previous.document)) {
			committed = next;
			return Ok();
		}
		_ = try validateTransition(previous, next, false);
		pushUndo({
			document: previous,
			description: description,
			literalEdit: null
		});
		committed = next;
		revision++;
		notifyChange(previous, next, false);
		return Ok();
	}

	function restoreSnapshot(entry:HistorySnapshot<T>, isUndo:Bool):Result<HxonDocument<T>, String> {
		final editHook = hooks?.onEditField;
		final meta = entry.literalEdit;
		var candidate = entry.document;
		if (editHook != null && meta != null) {
			final targetValue = isUndo ? meta.beforeValue : meta.afterValue;
			switch editHook(committed, meta.blockId, meta.fieldName, targetValue) {
				case Ok(restored) if (restored.document.sameText(entry.document.document)):
					candidate = restored;
				default:
			}
		}
		_ = try validateTransition(committed, candidate, false);
		return Ok(candidate);
	}

	static function collectSceneNodes<R>(doc:HxonDocument<R>, block:Block, parentId:Null<String>, depth:Int,
			out:Array<HxonSceneNode>):Void {
		final id = blockIdOf(doc, block);
		final childIds = [for (child in block.children) blockIdOf(doc, child)];
		out.push({
			id: id,
			kind: block.kind,
			label: labelOf(block),
			parentId: parentId,
			path: doc.blockPath(block),
			depth: depth,
			childIds: childIds,
			hasExplicitId: block.id != null
		});
		for (child in block.children) collectSceneNodes(doc, child, id, depth + 1, out);
	}

	static function resolveDrivingTargets<R>(doc:HxonDocument<R>, model:Evaluator, key:String):Array<HxonFieldTarget> {
		final targets:Array<HxonFieldTarget> = [];
		final seen = new Map<String, Bool>();
		for (depKey in model.dependencies(key)) {
			if (seen.exists(depKey)) continue;
			seen.set(depKey, true);
			final ownerBlock = doc.owner(depKey);
			if (ownerBlock == null) continue;
			final dot = depKey.lastIndexOf(".");
			final depField = dot >= 0 ? depKey.substring(dot + 1) : depKey;
			targets.push({
				key: depKey,
				blockId: blockIdOf(doc, ownerBlock),
				blockKind: ownerBlock.kind,
				blockLabel: labelOf(ownerBlock),
				blockPath: doc.blockPath(ownerBlock),
				fieldName: depField
			});
		}
		return targets;
	}

	static function resolveOptionalValue(model:Evaluator, key:String):Null<Value> {
		if (!model.hasBinding(key)) return null;
		return switch model.resolve(key) {
			case Ok(v): v;
			case Err(_): null;
		}
	}

	static function isEditableLiteralExpression(expr:Expression):Bool {
		return switch expr {
			case Decimal(_, _), Negative(Decimal(_, _)), Text(_), Boolean(_), Reference(_): true;
			default: false;
		}
	}

	static function isFormulaExpression(expr:Expression):Bool {
		return switch expr {
			case Decimal(_, _), Text(_), Boolean(_), Nil, Reference(_): false;
			case Negative(Decimal(_, _)): false;
			case Path(_), ReferencePath(_, _), Binary(_, _, _), Call(_, _), Negative(_), Not(_),
				Conditional(_, _, _): true;
			case Items(values):
				for (item in values) {
					if (isFormulaExpression(item)) return true;
				}
				false;
			case Record(fields):
				for (item in fields) {
					if (isFormulaExpression(item)) return true;
				}
				false;
		}
	}

	static function literalUnitSuffix(expr:Expression):Null<String> {
		return switch expr {
			case Decimal(_, suffix) if (suffix != ""): suffix;
			case Negative(Decimal(_, suffix)) if (suffix != ""): suffix;
			default: null;
		}
	}

	static function formatDisplayValue(value:Null<Value>, preferredSuffix:Null<String>, context:Context):String {
		if (value == null) return "";
		return switch value {
			case Number(amount, ""):
				formatNumber(amount);
			case Number(amount, dim):
				if (preferredSuffix != null) {
					final unit = context.units.get(preferredSuffix);
					if (unit != null && unit.dimension == dim && unit.factor.isFinite() && unit.factor != 0.0) {
						return formatNumber(amount / unit.factor) + preferredSuffix;
					}
				}
				final canonical = Units.canonicalSuffix(context, dim);
				canonical != null ? formatNumber(amount) + canonical : formatNumber(amount) + " " + dim;
			case Text(s): s;
			case Boolean(b): b ? "true" : "false";
			case Nil: "";
			case List(items):
				"[" + [for (item in items) formatDisplayValue(item, null, context)].join(", ") + "]";
			case Record(fields):
				final keys = [for (k in fields.keys()) k];
				keys.sort((a, b) -> Comparison.compare(a, b));
				"{" + [for (k in keys) '$k: ${formatDisplayValue(fields.get(k), null, context)}'].join(", ") + "}";
		}
	}

	static function formatNumber(n:Float):String {
		final normalized = Math.abs(n) < 1e-12 ? 0.0 : n;
		final roundedInt = Math.round(normalized);
		if (Math.abs(normalized - roundedInt) < 1e-9 && Math.abs(normalized) < 1e15) {
			return '$roundedInt';
		}
		final scaled = normalized.roundTo(6);
		if (Math.abs(normalized - scaled) < 1e-9) return '$scaled';
		return '$normalized';
	}

	static function blockIdOf<R>(doc:HxonDocument<R>, block:Block):String return block.id ?? doc.blockPath(block);

	static function labelOf(block:Block):String {
		return block.labels.length > 0 ? block.labels[0] : (block.id ?? block.kind);
	}
}
