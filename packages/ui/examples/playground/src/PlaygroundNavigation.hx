import CodePalette;
import EditorOverlays.ClickableRow;
import LspModels.SemanticTokenCodec;
import PlaygroundFile;
import haxeon.editor.TextDocument;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.Length;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.text.TextCursor;

/** One decoded symbol entry for the Go to Symbol (`Ctrl+Shift+O`) quick-pick outline. */
struct LspSymbolItem {
	public final name:String;
	public final detail:String;
	public final kindLabel:String;
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final depth:Int;
	public final containerName:String;
}

/** One decoded reference location returned by `textDocument/references` (`Shift+F12`). */
struct LspReferenceItem {
	public final uri:String;
	public final displayPath:String;
	public final fileIndex:Int;
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final preview:String;
}

/** One decoded CodeLens action returned by `textDocument/codeLens` (e.g. `▶ Run Test`). */
struct LspCodeLensItem {
	public final title:String;
	public final command:String;
	public final filePath:String;
	public final qualifiedName:String;
	public final displayName:String;
	public final start:Int;
	public final end:Int;
	public final line:Int;
}

/**
 * Reactive state + LSP decoders + UI builders for Go to Symbol (`Ctrl+Shift+O`),
 * Find References (`Shift+F12`), and clickable `▶ Run Test` CodeLens chips.
 * Keeps `PlaygroundState.hx` and `PlaygroundView.hx` clean and modular.
 */
class PlaygroundNavigation implements Observable {
	public var outlineOpen:Bool = false;
	public var outlineLoading:Bool = false;
	public var outlineFilter:String = "";
	public var outlineItems:Array<LspSymbolItem> = [];
	public var outlineSelected:Int = 0;
	@:unobservable var outlineAllItems:Array<LspSymbolItem> = [];

	public var referencesLoading:Bool = false;
	public var referencesSymbol:String = "";
	public var references:Array<LspReferenceItem> = [];

	@:unobservable public var activeSymbolsRequestId:Int = -1;
	@:unobservable public var activeReferencesRequestId:Int = -1;
	@:unobservable public var activeCodeLensRequestId:Int = -1;

	public function new() {}

	public function beginOutline():Void {
		outlineOpen = true;
		outlineLoading = true;
		outlineFilter = "";
		outlineAllItems = [];
		outlineItems = [];
		outlineSelected = 0;
	}

	public function applyOutline(items:Array<LspSymbolItem>):Void {
		outlineLoading = false;
		if (!outlineOpen)
			return;
		outlineAllItems = items;
		applyOutlineFilter();
	}

	public function setOutlineFilter(next:String):Void {
		if (outlineFilter == next)
			return;
		outlineFilter = next;
		outlineSelected = 0;
		applyOutlineFilter();
	}

	public function moveOutlineSelection(delta:Int):Void {
		final count = outlineItems.length;
		if (count <= 0) {
			outlineSelected = 0;
			return;
		}
		var next = (outlineSelected + delta) % count;
		if (next < 0)
			next += count;
		outlineSelected = next;
	}

	public function closeOutline():Bool {
		activeSymbolsRequestId = -1;
		if (!outlineOpen && !outlineLoading)
			return false;
		outlineOpen = false;
		outlineLoading = false;
		outlineFilter = "";
		outlineAllItems = [];
		outlineItems = [];
		outlineSelected = 0;
		return true;
	}

	function applyOutlineFilter():Void {
		final needle = outlineFilter.trim().toLowerCase();
		if (needle.isEmpty()) {
			outlineItems = outlineAllItems.copy();
		} else {
			final matched:Array<LspSymbolItem> = [];
			for (sym in outlineAllItems) {
				if (sym.name.toLowerCase().contains(needle)
					|| sym.kindLabel.toLowerCase().contains(needle)
					|| sym.detail.toLowerCase().contains(needle)
					|| sym.containerName.toLowerCase().contains(needle)) {
					matched.push(sym);
				}
			}
			outlineItems = matched;
		}
		if (outlineSelected >= outlineItems.length)
			outlineSelected = 0;
	}

	public function beginReferences(symbol:String):Void {
		referencesLoading = true;
		referencesSymbol = symbol;
		references = [];
	}

	public function applyReferences(items:Array<LspReferenceItem>):Void {
		referencesLoading = false;
		references = items;
	}

	public function clearReferences():Void {
		activeReferencesRequestId = -1;
		referencesLoading = false;
		referencesSymbol = "";
		references = [];
	}

	public function dismissAll():Bool
		return closeOutline();

	// --- LSP Decoders ---

	/** Decodes either hierarchical `DocumentSymbol[]` or flat `SymbolInformation[]`. */
	public static function decodeDocumentSymbols(doc:TextDocument, result:JsonValue):Array<LspSymbolItem> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspSymbolItem> = [];
		for (entry in list) {
			final obj = entry.asObject();
			if (obj != null)
				collectSymbolEntry(doc, obj, 0, "", out);
		}
		return out;
	}

	static function collectSymbolEntry(doc:TextDocument, obj:JsonObject, depth:Int, container:String,
			out:Array<LspSymbolItem>):Void {
		final name = obj.string("name") ?? "";
		if (name.isEmpty())
			return;
		final kindLabel = symbolKindLabel(obj.int("kind"));
		final detail = obj.string("detail") ?? "";
		final explicitContainer = obj.string("containerName") ?? container;

		final locObj = obj.object("location");
		var rangeObj:Null<JsonObject> = locObj?.object("range");
		if (rangeObj == null)
			rangeObj = obj.object("selectionRange");
		if (rangeObj == null)
			rangeObj = obj.object("range");
		final decoded = SemanticTokenCodec.decodeRange(doc, rangeObj);
		if (decoded != null) {
			out.push(LspSymbolItem(name, detail, kindLabel, decoded.start, decoded.end,
				decoded.line, decoded.col, depth, explicitContainer));
		}

		final children = obj.array("children");
		if (children != null && children.length > 0) {
			for (child in children) {
				final childObj = child.asObject();
				if (childObj != null)
					collectSymbolEntry(doc, childObj, depth + 1, name, out);
			}
		}
	}

	public static function symbolKindLabel(kind:Null<Int>):String {
		if (kind == null)
			return "sym";
		return switch kind {
			case 2 | 3: "mod";
			case 5: "class";
			case 6: "method";
			case 7: "prop";
			case 8: "field";
			case 9: "ctor";
			case 10: "enum";
			case 11: "iface";
			case 12: "fn";
			case 13: "var";
			case 14: "const";
			case 22: "case";
			case 23: "struct";
			case 26: "tparam";
			default: "sym";
		};
	}

	/** Decodes LSP `Location[]` into navigable workspace/stdlib references with source line previews. */
	public static function decodeReferences(files:Array<PlaygroundFile>,
			result:JsonValue):Array<LspReferenceItem> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspReferenceItem> = [];
		for (entry in list) {
			final loc = entry.asObject();
			if (loc == null)
				continue;
			final uri = loc.string("uri") ?? "";
			if (uri.isEmpty())
				continue;
			final rangeObj = loc.object("range");
			var fileIdx = -1;
			for (i in 0...files.length) {
				if (files[i].uri() == uri) {
					fileIdx = i;
					break;
				}
			}
			var displayPath = shortDisplayPath(uri);
			var startOffset = 0;
			var endOffset = 0;
			var line = 0;
			var col = 0;
			var preview = "";
			if (fileIdx >= 0) {
				final file = files[fileIdx];
				displayPath = file.path;
				final doc = file.document;
				final decoded = SemanticTokenCodec.decodeRange(doc, rangeObj);
				if (decoded != null) {
					startOffset = decoded.start;
					endOffset = decoded.end;
					line = decoded.line;
					col = decoded.col;
					preview = extractLinePreview(doc, line);
				}
			} else if (rangeObj != null) {
				final s = rangeObj.object("start");
				line = s?.int("line") ?? 0;
				col = s?.int("character") ?? 0;
			}
			out.push(LspReferenceItem(uri, displayPath, fileIdx, startOffset, endOffset, line, col, preview));
		}
		out.sort((a, b) -> {
			if (a.displayPath != b.displayPath)
				return a.displayPath < b.displayPath ? -1 : 1;
			if (a.line != b.line)
				return a.line - b.line;
			return a.column - b.column;
		});
		return out;
	}

	/** Decodes LSP `CodeLens[]` into clickable test-runner lens items. */
	public static function decodeCodeLenses(doc:TextDocument, fallbackPath:String,
			result:JsonValue):Array<LspCodeLensItem> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspCodeLensItem> = [];
		for (entry in list) {
			final lens = entry.asObject();
			if (lens == null)
				continue;
			final decoded = SemanticTokenCodec.decodeRange(doc, lens.object("range"));
			if (decoded == null)
				continue;
			final cmd = lens.object("command");
			final title = cmd?.string("title") ?? "▶ Run";
			final commandName = cmd?.string("command") ?? "";
			final args = cmd?.array("arguments");
			final argPath = args != null && args.length > 0 ? (args[0].asText() ?? fallbackPath) : fallbackPath;
			final argTarget = args != null && args.length > 1 ? (args[1].asText() ?? "") : "";
			var displayName = argTarget.splitOnceLast(".")?.after ?? argTarget;
			if (displayName.isEmpty() && decoded.end > decoded.start)
				displayName = doc.sliceCodepoints(decoded.start, decoded.end).trim();
			if (displayName.isEmpty())
				displayName = 'line ${decoded.line + 1}';
			out.push(LspCodeLensItem(title, commandName, argPath, argTarget, displayName,
				decoded.start, decoded.end, decoded.line));
		}
		out.sort((a, b) -> a.line - b.line);
		return out;
	}

	/** Builds a clean strict-safe synthetic runner module for executing a `@:test` CodeLens target in `wasm32`. */
	public static function buildTestRunnerSource(lenses:Array<LspCodeLensItem>):String {
		final imports:Array<String> = [];
		final seen:Map<String, Bool> = [];
		final calls:Array<String> = [];
		for (lens in lenses) {
			final target = lens.qualifiedName;
			if (target.isEmpty())
				continue;
			final dot = target.splitOnce(".");
			if (dot != null && !dot.before.isEmpty()) {
				final mod = dot.before;
				if (seen.get(mod) == null) {
					seen.set(mod, true);
					imports.push('import $mod;');
				}
			}
			final safeLabel = lens.displayName.replace("\\", "\\\\").replace('"', '\\"');
			calls.push('\tprintln("▶ Test: $safeLabel");');
			calls.push('\t$target();');
			calls.push('\tprintln("✓ PASS: $safeLabel");');
		}
		final lines:Array<String> = [];
		for (imp in imports)
			lines.push(imp);
		if (imports.length > 0)
			lines.push("");
		lines.push("function main():Void {");
		if (calls.length == 0) {
			lines.push('\tprintln("No runnable tests found.");');
		} else {
			for (c in calls)
				lines.push(c);
		}
		lines.push("}");
		return lines.join("\n") + "\n";
	}

	static function extractLinePreview(doc:TextDocument, line:Int):String {
		final count = doc.paragraphCount();
		if (line < 0 || line >= count)
			return "";
		final r = doc.paragraphRangeAtIndex(line);
		final text = doc.sliceCodepoints(r.start, r.end).trim();
		final cursor = TextCursor(text);
		var count = 0;
		var cut = text.startIndex();
		while (!cursor.atEnd()) {
			cursor.advance();
			count++;
			if (count == 107)
				cut = cursor.index();
			if (count > 110)
				return text.slice(text.startIndex(), cut) + "…";
		}
		return text;
	}

	static function shortDisplayPath(uri:String):String {
		final prefixWs = "file:///workspace/src/";
		if (uri.startsWith(prefixWs))
			return uri.removePrefix(prefixWs);
		final prefixStd = "file:///stdlib/";
		if (uri.startsWith(prefixStd))
			return 'stdlib/${uri.removePrefix(prefixStd)}';
		final prefixFile = "file://";
		if (uri.startsWith(prefixFile))
			return uri.removePrefix(prefixFile);
		return uri;
	}

	// --- UI Builders ---

	/** Appends the filterable Go to Symbol (`Ctrl+Shift+O`) quick-pick overlay when open. */
	public static function appendOutlinePopup(stackItems:Array<StackChild>, palette:CodePalette,
			open:Bool, loading:Bool, filter:String, items:Array<LspSymbolItem>, selected:Int,
			@:escaping onFilterChanged:String->Void, @:escaping onAccept:Int->Void,
			@:escaping onDismiss:Void->Void):Void {
		if (!open)
			return;
		final content = buildSymbolOutlinePopup(palette, loading, filter, items, selected,
			onFilterChanged, onAccept);
		stackItems.push(StackChild("outline-popup", Popup(content,
			240.0,
			58.0,
			style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
			onDismiss: onDismiss,
			label: "Go to Symbol",
			modal: false,
			dimBackdrop: false,
			dismissOnOutside: true,
			dismissOnEscape: true,
			layerZIndex: 28,
			menuSurface: true,
			viewportMargin: 12.0), zIndex: 28, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
	}

	public static function buildSymbolOutlinePopup(palette:CodePalette, loading:Bool, filter:String,
			items:Array<LspSymbolItem>, selected:Int, @:escaping onFilterChanged:String->Void,
			@:escaping onAccept:Int->Void):View {
		final filterField = TextField(filter,
			onChange: next -> onFilterChanged(next),
			style: LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(30.0),
				padding = Insets(8.0, 4.0, 8.0, 4.0),
				background = palette.editorBg,
				radius = CornerRadii.all(4.0)
			},
			label: "Filter symbols",
			textStyle: TextStyle(13.0, FontFamily.Monospace),
			textColor: palette.text,
			multiline: false,
			onSubmit: _ -> {
				if (items.length > 0)
					onAccept(selected);
			});

		final header = Row([
			Keyed("sym-title", Text("Go to Symbol", null, palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("sym-spacer", Spacer()),
			Keyed("sym-count", Text(loading ? "Loading…" : '${items.length} symbols', null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0), wrap: TextWrap.None)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			padding = Insets(2.0, 0.0, 2.0, 2.0)
		});

		final rows:Array<Keyed> = [
			Keyed("sym-hdr", header),
			Keyed("sym-filter", filterField),
			Keyed("sym-div", Divider())
		];

		if (loading && items.length == 0) {
			rows.push(Keyed("sym-loading", Text("Indexing document symbols…",
				LayoutStyle {padding = Insets(8.0, 8.0, 8.0, 8.0)},
				palette.muted,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))));
		} else if (items.length == 0) {
			final emptyMsg = !filter.trim().isEmpty()
				? 'No symbols match "$filter"'
				: "No symbols found in this file.";
			rows.push(Keyed("sym-empty", Text(emptyMsg,
				LayoutStyle {padding = Insets(8.0, 8.0, 8.0, 8.0)},
				palette.muted,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))));
		} else {
			final windowSize = items.length.min(10);
			final startIdx = (selected - windowSize + 1).max(0).min((items.length - windowSize).max(0));
			final endIdx = (startIdx + windowSize).min(items.length);
			for (i in startIdx...endIdx) {
				final sym = items[i];
				final active = i == selected;
				final idx = i;
				final indent = (sym.depth * 14.0).min(42.0);
				final kindColor = symbolKindColor(palette, sym.kindLabel);
				final rowChildren:Array<Keyed> = [
					Keyed("kind", Text(sym.kindLabel,
						LayoutStyle {
							width = LayoutAxis.fixed(48.0),
							padding = Insets(4.0, 1.0, 4.0, 1.0),
							background = palette.editorBg,
							radius = CornerRadii.all(3.0)
						},
						kindColor,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(10.5),
						wrap: TextWrap.None))),
					Keyed("name", Text(sym.name,
						LayoutStyle {
							width = LayoutAxis.grow(),
							padding = Insets(indent, 0.0, 0.0, 0.0),
							clipHorizontal = true
						},
						palette.text,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.5),
						wrap: TextWrap.None)))
				];
				if (!sym.detail.isEmpty()) {
					rowChildren.push(Keyed("detail", Text(sym.detail,
						LayoutStyle {width = LayoutAxis.fit(0.0, 130.0), clipHorizontal = true},
						palette.muted,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0),
						wrap: TextWrap.None))));
				}
				rowChildren.push(Keyed("line", Text(':${sym.line + 1}',
					null, palette.muted,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0),
					wrap: TextWrap.None))));

				rows.push(Keyed('sym-row-$i', ClickableRow(Row(rowChildren, LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.fixed(27.0),
					direction = LayoutDirection.LeftToRight,
					childAlignY = LayoutAlignmentY.Center,
					padding = Insets(8.0, 2.0, 8.0, 2.0),
					childGap = 8.0,
					radius = CornerRadii.all(4.0),
					background = active ? palette.bracketMatchBg : palette.toolbarBg
				}), () -> onAccept(idx), CursorShape.Hand)));
			}
		}

		rows.push(Keyed("sym-hint", Text("↑↓ select · Enter jump · Esc close",
			LayoutStyle {padding = Insets(4.0, 4.0, 4.0, 0.0)},
			palette.muted,
			TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(10.5), wrap: TextWrap.None))));

		return Column(rows, LayoutStyle {
			width = LayoutAxis.fixed(480.0),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 8.0, 10.0, 8.0),
			childGap = 4.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(8.0)
		});
	}

	static function symbolKindColor(palette:CodePalette, kindLabel:String):Color {
		return switch kindLabel {
			case "class" | "struct" | "enum" | "iface" | "tparam": palette.typeName;
			case "fn" | "method" | "ctor": palette.funcName;
			case "field" | "prop": palette.property;
			case "case": palette.enumMember;
			default: palette.accent;
		};
	}

	/** Builds the References panel tab body showing `file:line:col` + line preview cards. */
	public static function buildReferencesBody(palette:CodePalette, symbol:String, loading:Bool,
			items:Array<LspReferenceItem>, @:escaping onFindAtCursor:Void->Void,
			@:escaping onJump:Int->Void):View {
		final header = Row([
			Keyed("ref-title", Text(!symbol.isEmpty() ? 'References: $symbol (${items.length})' : "References",
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				!symbol.isEmpty() ? palette.accent : palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("ref-find", Button("Find at cursor",
				onClick: onFindAtCursor,
				variant: ButtonVariant.Secondary))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(0.0, 0.0, 0.0, 6.0)
		});

		final rows:Array<Keyed> = [Keyed("ref-hdr", header)];

		if (loading) {
			rows.push(Keyed("ref-loading", Text('Searching references for "$symbol"…',
				LayoutStyle {width = LayoutAxis.grow()},
				palette.muted,
				TextStyleOverride(fontSize: Length.px(12.5)))));
		} else if (items.length == 0) {
			final hint = !symbol.isEmpty()
				? 'No references found for "$symbol".'
				: "Place the cursor on a symbol and press Shift+F12 (or click Find at cursor) to list all references.";
			rows.push(Keyed("ref-empty", Text(hint,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.muted,
				TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.WordCharacter))));
		} else {
			for (i in 0...items.length) {
				final item = items[i];
				final idx = i;
				final locText = '${item.displayPath}:${item.line + 1}:${item.column + 1}';
				final cardChildren:Array<Keyed> = [
					Keyed("loc", Text(locText,
						LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
						palette.accent,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5),
						wrap: TextWrap.None)))
				];
				if (!item.preview.isEmpty()) {
					cardChildren.push(Keyed("prev", Text(item.preview,
						LayoutStyle {width = LayoutAxis.grow()},
						palette.text,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
						wrap: TextWrap.WordCharacter))));
				}
				rows.push(Keyed('ref-$i', ClickableRow(Column(cardChildren, LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.fit(),
					padding = Insets(10.0, 7.0, 10.0, 7.0),
					childGap = 3.0,
					background = palette.editorBg,
					radius = CornerRadii.all(5.0)
				}), () -> onJump(idx), CursorShape.Hand)));
			}
		}

		return Column(rows, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 12.0),
			childGap = 6.0
		});
	}

	/** Builds the subtle clickable `▶ Run Test` chip bar shown above the editor when `@:test` lenses exist. */
	public static function buildCodeLensBar(palette:CodePalette, lenses:Array<LspCodeLensItem>,
			running:Bool, @:escaping onRunLens:Int->Void, @:escaping onRunAll:Void->Void):View {
		final chips:Array<Keyed> = [
			Keyed("cl-label", Text("Tests", null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0), wrap: TextWrap.None)))
		];
		if (lenses.length > 1) {
			chips.push(Keyed("cl-all", ClickableRow(Row([
				Keyed("lbl", Text('▶ Run All (${lenses.length})', null, palette.successColor,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None)))
			], LayoutStyle {
				height = LayoutAxis.fixed(22.0),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				padding = Insets(8.0, 0.0, 8.0, 0.0),
				background = palette.editorBg,
				radius = CornerRadii.all(4.0)
			}), () -> {
				if (!running)
					onRunAll();
			}, CursorShape.Hand)));
		}
		final maxShown = lenses.length.min(8);
		for (i in 0...maxShown) {
			final lens = lenses[i];
			final idx = i;
			final label = '${lens.title} · ${lens.displayName}';
			chips.push(Keyed('cl-$i', ClickableRow(Row([
				Keyed("lbl", Text(label, null, running ? palette.muted : palette.accent,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None)))
			], LayoutStyle {
				height = LayoutAxis.fixed(22.0),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				padding = Insets(8.0, 0.0, 8.0, 0.0),
				background = palette.editorBg,
				radius = CornerRadii.all(4.0)
			}), () -> {
				if (!running)
					onRunLens(idx);
			}, CursorShape.Hand)));
		}
		return Row(chips, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			wrapMode = LayoutWrapMode.Wrap,
			padding = Insets(10.0, 4.0, 10.0, 4.0),
			rowGap = 4.0,
			columnGap = 6.0,
			background = palette.gutterBg
		});
	}
}
