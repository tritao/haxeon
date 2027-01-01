import CodePalette;
import LspModels.HoverInfo;
import LspModels.LspCodeAction;
import LspModels.LspCompletionItem;
import LspModels.SignatureHelpInfo;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.Length;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.text.SelectionArea;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/**
 * Reusable LSP editor overlay popups (completion list, signature help card, hover tooltip) for `haxeon-ui` code editors.
 */
class EditorOverlays {
	/** Appends active completion, signature-help, and hover popups to a `Stack` overlay list. */
	public static function appendPopups(stackItems:Array<StackChild>, palette:CodePalette,
			caretRect:Null<Rect>,
			completionOpen:Bool, completionLoading:Bool, lspReady:Bool,
			completionItems:Array<LspCompletionItem>, completionSelected:Int,
			@:escaping onAcceptCompletion:Int->Void, @:escaping onDismissCompletion:Void->Void,
			signatureHelp:Null<SignatureHelpInfo>, @:escaping onDismissSignature:Void->Void,
			hover:Null<HoverInfo>, showHover:Bool, @:escaping onDismissHover:Void->Void,
			suppressed:Bool):Void {
		if (completionOpen && (completionItems.length > 0 || completionLoading)) {
			final anchor = caretRect ?? Rect(120.0, 120.0, 2.0, 18.0);
			stackItems.push(StackChild("completion-popup",
				Popup(buildCompletionPopup(palette, lspReady, completionLoading, completionItems, completionSelected,
				onAcceptCompletion),
				anchor.x,
				anchor.y + anchor.height,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: onDismissCompletion,
				anchor:,
				label: "Completions",
				modal: false,
				dimBackdrop: false,
				dismissOnOutside: true,
				dismissOnEscape: true,
				layerZIndex: 20,
				menuSurface: true,
				viewportMargin: 10.0,
				flipHorizontally: true), zIndex: 20, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}

		if (signatureHelp != null && !suppressed) {
			final anchor = caretRect ?? Rect(120.0, 120.0, 2.0, 18.0);
			final estHeight = (!signatureHelp.documentation.isEmpty() || !signatureHelp.activeParamDoc.isEmpty())
				? 74.0 : 38.0;
			final sigX = anchor.x.max(12.0);
			final sigY = anchor.y - estHeight - 6.0 > 54.0
				? anchor.y - estHeight - 6.0 : anchor.y + anchor.height + 6.0;
			stackItems.push(StackChild("signature-popup", Popup(buildSignatureCard(signatureHelp, palette),
				sigX,
				sigY,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: onDismissSignature,
				label: "Signature help",
				modal: false,
				dimBackdrop: false,
				dismissOnOutside: false,
				dismissOnEscape: true,
				layerZIndex: 18,
				menuSurface: true,
				viewportMargin: 10.0), zIndex: 18, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}

		if (hover != null && showHover && !completionOpen && !suppressed) {
			final hoverAnchor = Rect(hover.x, hover.y, 12.0, 18.0);
			stackItems.push(StackChild("hover-popup", Popup(buildHoverCard(hover.text, palette),
				hover.x,
				hover.y + 20.0,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: onDismissHover,
				anchor: hoverAnchor,
				label: "Hover info",
				modal: false,
				dimBackdrop: false,
				dismissOnOutside: false,
				dismissOnEscape: true,
				layerZIndex: 15,
				menuSurface: true,
				viewportMargin: 12.0,
				flipHorizontally: true), zIndex: 15, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}
	}

	/** Appends Quick Fix (`codeAction`) and inline Rename (`F2`) popups when open. */
	public static function appendActionPopups(stackItems:Array<StackChild>, palette:CodePalette,
			caretRect:Null<Rect>,
			codeActionsOpen:Bool, codeActions:Array<LspCodeAction>, codeActionSelected:Int,
			@:escaping onAcceptCodeAction:Int->Void, @:escaping onDismissCodeActions:Void->Void,
			renameOpen:Bool, renameSymbol:String, renameDraft:String,
			@:escaping onRenameDraftChanged:String->Void, @:escaping onCommitRename:Void->Void,
			@:escaping onCancelRename:Void->Void):Void {
		final anchor = caretRect ?? Rect(120.0, 120.0, 2.0, 18.0);
		if (codeActionsOpen && codeActions.length > 0) {
			stackItems.push(StackChild("codeaction-popup",
				Popup(buildCodeActionPopup(palette, codeActions, codeActionSelected, onAcceptCodeAction),
				anchor.x,
				anchor.y + anchor.height + 4.0,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: onDismissCodeActions,
				anchor:,
				label: "Code Actions",
				modal: false,
				dimBackdrop: false,
				dismissOnOutside: true,
				dismissOnEscape: true,
				layerZIndex: 22,
				menuSurface: true,
				viewportMargin: 10.0,
				flipHorizontally: true), zIndex: 22, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}

		if (renameOpen) {
			stackItems.push(StackChild("rename-popup",
				Popup(buildRenamePopup(palette, renameSymbol, renameDraft, onRenameDraftChanged, onCommitRename,
				onCancelRename),
				anchor.x.max(12.0),
				anchor.y + anchor.height + 6.0,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: onCancelRename,
				anchor:,
				label: "Rename symbol",
				modal: true,
				dimBackdrop: false,
				dismissOnOutside: true,
				dismissOnEscape: true,
				layerZIndex: 24,
				menuSurface: true,
				viewportMargin: 12.0,
				flipHorizontally: true), zIndex: 24, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}
	}

	public static function buildCodeActionPopup(palette:CodePalette, actions:Array<LspCodeAction>,
			selected:Int, @:escaping onAccept:Int->Void):View {
		final rows:Array<Keyed> = [
			Keyed("qa-hdr", Text("Code Actions", LayoutStyle {padding = Insets(6.0, 2.0, 6.0, 4.0)},
				palette.muted, TextStyleOverride(fontSize: Length.px(11.0), wrap: TextWrap.None)))
		];
		for (i in 0...actions.length) {
			final action = actions[i];
			final active = i == selected;
			final idx = i;
			final rowStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(26.0),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				padding = Insets(8.0, 2.0, 8.0, 2.0),
				childGap = 8.0,
				radius = CornerRadii.all(4.0),
				background = active ? palette.bracketMatchBg : palette.toolbarBg
			};
			final badge = action.isPreferred ? "★" : "›";
			final kindLabel = codeActionKindLabel(action.kind);
			final kindColor = kindLabel == "Refactor" ? palette.typeName
				: (kindLabel == "Source" ? palette.muted : palette.accent);
			rows.push(Keyed('qa-$i', ClickableRow(Row([
				Keyed("badge", Text(badge, null, palette.accent,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None))),
				Keyed("title", Text(action.title, LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
					palette.text,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.None))),
				Keyed("kind", Text(kindLabel,
					LayoutStyle {
						padding = Insets(5.0, 1.0, 5.0, 1.0),
						background = palette.editorBg,
						radius = CornerRadii.all(3.0)
					},
					kindColor,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(10.5), wrap: TextWrap.None)))
			], rowStyle), () -> onAccept(idx))));
		}
		return Column(rows, LayoutStyle {
			width = LayoutAxis.fixed(420.0),
			height = LayoutAxis.fit(),
			padding = Insets(6.0, 6.0, 6.0, 6.0),
			childGap = 2.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		});
	}

	static function codeActionKindLabel(kind:String):String {
		if (kind.startsWith("refactor"))
			return "Refactor";
		if (kind.startsWith("source"))
			return "Source";
		return "Quick Fix";
	}

	public static function buildRenamePopup(palette:CodePalette, originalName:String, draft:String,
			@:escaping onChanged:String->Void, @:escaping onCommit:Void->Void,
			@:escaping onCancel:Void->Void):View {
		final field = TextField(draft,
			onChange: next -> onChanged(next),
			style: LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(30.0),
				padding = Insets(8.0, 4.0, 8.0, 4.0),
				background = palette.editorBg,
				radius = CornerRadii.all(4.0)
			},
			label: 'Rename $originalName',
			textStyle: TextStyle(13.0, FontFamily.Monospace),
			textColor: palette.text,
			multiline: false,
			onSubmit: _ -> onCommit());
		return Column([
			Keyed("ren-hdr", Text('Rename "$originalName" (Enter to apply, Esc to cancel)',
				null, palette.muted, TextStyleOverride(fontSize: Length.px(11.5), wrap: TextWrap.None))),
			Keyed("ren-field", field),
			Keyed("ren-btns", Row([
				Keyed("ren-apply", Button("Rename", onClick: onCommit, variant: ButtonVariant.Primary)),
				Keyed("ren-cancel", Button("Cancel", onClick: onCancel, variant: ButtonVariant.Secondary))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childGap = 6.0
			}))
		], LayoutStyle {
			width = LayoutAxis.fixed(320.0),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 8.0, 10.0, 8.0),
			childGap = 8.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		});
	}

	public static function buildCompletionPopup(palette:CodePalette, lspReady:Bool, loading:Bool,
			items:Array<LspCompletionItem>, selected:Int, @:escaping onAccept:Int->Void):View {
		final rows:Array<Keyed> = [];
		final total = items.length;
		if (total == 0 && loading) {
			final hint = lspReady ? "Loading completions…" : "Starting Haxeon LSP… loading completions";
			rows.push(Keyed("cmp-loading", Row([
				Keyed("cmp-loading-text", Text(hint, LayoutStyle {width = LayoutAxis.grow()}, palette.muted,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(26.0),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				padding = Insets(8.0, 2.0, 8.0, 2.0)
			})));
		} else {
			final windowSize = total.min(12);
			final startIdx = (selected - windowSize + 1).max(0).min((total - windowSize).max(0));
			final endIdx = (startIdx + windowSize).min(total);
			for (i in startIdx...endIdx) {
				final item:LspCompletionItem = items[i];
				final active = i == selected;
				final rowStyle = LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.fixed(24.0),
					direction = LayoutDirection.LeftToRight,
					childAlignY = LayoutAlignmentY.Center,
					padding = Insets(8.0, 2.0, 8.0, 2.0),
					childGap = 8.0,
					radius = CornerRadii.all(4.0),
					background = active ? palette.bracketMatchBg : palette.toolbarBg
				};
				final children:Array<Keyed> = [
					Keyed("kind", Text(item.kindLabel, LayoutStyle {width = LayoutAxis.fixed(48.0)}, palette.accent,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0), wrap: TextWrap.None))),
					Keyed("label", Text(item.label, LayoutStyle {width = LayoutAxis.grow()}, palette.text,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(13.0), wrap: TextWrap.None)))
				];
				final hasAutoImport = item.additionalTextEdits.length > 0;
				if (hasAutoImport) {
					children.push(Keyed("auto-import",
						Text("+imp",
						LayoutStyle {
							padding = Insets(4.0, 1.0, 4.0, 1.0),
							background = palette.inlayHintBg,
							radius = CornerRadii.all(3.0)
						},
						palette.accent,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(10.0),
						wrap: TextWrap.None))));
				}
				final rawDetail = item.detail;
				final displayDetail = if (hasAutoImport && !item.importHint.isEmpty()) {
					if (rawDetail.isEmpty() || rawDetail == 'import ${item.importHint}')
						item.importHint;
					else if (rawDetail.startsWith("import "))
						rawDetail.removePrefix("import ").trim();
					else
						'$rawDetail (${item.importHint})';
				} else {
					rawDetail;
				};
				if (!displayDetail.isEmpty() && displayDetail != item.label) {
					children.push(Keyed("detail",
						Text(displayDetail,
						LayoutStyle {width = LayoutAxis.fixed(hasAutoImport ? 150.0 : 180.0), clipHorizontal = true},
						palette.muted,
						TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0),
						wrap: TextWrap.None))));
				}
				final idx = i;
				rows.push(Keyed('cmp-$i', ClickableRow(Row(children, rowStyle), () -> onAccept(idx))));
			}
			if (loading) {
				rows.push(Keyed("cmp-updating", Text("Updating completions…",
					LayoutStyle {padding = Insets(8.0, 3.0, 8.0, 2.0)},
					palette.muted,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0), wrap: TextWrap.None))));
			}
		}
		final panelStyle = LayoutStyle {
			width = LayoutAxis.fixed(460.0),
			height = LayoutAxis.fit(),
			padding = Insets(6.0, 6.0, 6.0, 6.0),
			childGap = 2.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		};
		return Column(rows, panelStyle);
	}

	public static function buildSignatureCard(sig:SignatureHelpInfo, palette:CodePalette):View {
		final mono = TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None);
		final items:Array<Keyed> = [];

		final activeParamText = sig.activeParameter >= 0 && sig.activeParameter < sig.parameters.length
			? sig.parameters[sig.activeParameter] : "";
		final paramParts = !activeParamText.isEmpty() ? sig.label.splitOnce(activeParamText) : null;
		if (paramParts != null) {
			final before = paramParts.before;
			final after = paramParts.after;
			final spans:Array<Keyed> = [];
			if (!before.isEmpty())
				spans.push(Keyed("sig-pre", Text(before, null, palette.muted, mono)));
			spans.push(Keyed("sig-act", Text(activeParamText,
				LayoutStyle {
					padding = Insets(3.0, 1.0, 3.0, 1.0),
					background = palette.bracketMatchBg,
					radius = CornerRadii.all(3.0)
				},
				palette.accent, mono)));
			if (!after.isEmpty())
				spans.push(Keyed("sig-post", Text(after, null, palette.muted, mono)));
			items.push(Keyed("sig-line", Row(spans, LayoutStyle {
				width = LayoutAxis.fit(80.0, 420.0),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				wrapMode = LayoutWrapMode.Wrap,
				rowGap = 2.0
			})));
		} else {
			items.push(Keyed("sig-line", Text(sig.label,
				LayoutStyle {width = LayoutAxis.fit(80.0, 420.0)},
				palette.accent,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
				wrap: TextWrap.WordCharacter),
				selectable: true)));
		}

		final extraDoc = !sig.activeParamDoc.isEmpty()
			? sig.activeParamDoc : parseHoverMarkdown(sig.documentation).docs;
		if (!extraDoc.isEmpty()) {
			items.push(Keyed("sig-div", Divider()));
			items.push(Keyed("sig-doc", Text(extraDoc,
				LayoutStyle {width = LayoutAxis.fit(80.0, 420.0)},
				palette.text,
				TextStyleOverride(fontSize: Length.px(11.5), wrap: TextWrap.WordCharacter),
				selectable: true)));
		}

		return Column(items, LayoutStyle {
			width = LayoutAxis.fit(120.0, 440.0),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 7.0, 10.0, 7.0),
			childGap = 5.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		});
	}

	public static function buildHoverCard(rawText:String, palette:CodePalette):View {
		final parts = parseHoverMarkdown(rawText);
		final items:Array<Keyed> = [];
		if (!parts.signature.isEmpty()) {
			items.push(Keyed("hover-sig", Text(parts.signature,
				LayoutStyle {width = LayoutAxis.fit(80.0, 340.0)},
				palette.accent,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
				wrap: TextWrap.WordCharacter))));
		}
		if (!parts.docs.isEmpty()) {
			if (items.length > 0)
				items.push(Keyed("hover-div", Divider()));
			items.push(Keyed("hover-doc", Text(parts.docs,
				LayoutStyle {width = LayoutAxis.fit(80.0, 340.0)},
				palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.WordCharacter))));
		}
		if (items.length == 0) {
			items.push(Keyed("hover-fallback", Text(rawText,
				LayoutStyle {width = LayoutAxis.fit(80.0, 340.0)},
				palette.text,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
				wrap: TextWrap.WordCharacter))));
		}
		return SelectionArea(Column(items, LayoutStyle {
			width = LayoutAxis.fit(120.0, 360.0),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 8.0, 10.0, 8.0),
			childGap = 6.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		}), LayoutStyle {
			width = LayoutAxis.fit(120.0, 360.0),
			height = LayoutAxis.fit()
		});
	}

	public static function parseHoverMarkdown(raw:String):{signature:String, docs:String} {
		final sigLines:Array<String> = [];
		final docLines:Array<String> = [];
		var inFence = false;
		for (line in raw.replace("\r\n", "\n").split("\n")) {
			final trimmed = line.trim();
			if (trimmed.startsWith("```")) {
				inFence = !inFence;
				continue;
			}
			if (inFence) {
				sigLines.push(line);
			} else if (!trimmed.isEmpty()) {
				docLines.push(trimmed.replace("`", ""));
			}
		}
		return {
			signature: sigLines.join("\n").trim(),
			docs: docLines.join("\n").trim()
		};
	}
}

/** Simple clickable wrapper for completion rows, tab pills, and problem cards. */
class ClickableRow implements View {
	final child:View;
	final onClick:Void->Void;
	final cursor:Null<CursorShape>;

	public function new(child:View, @:escaping onClick:Void->Void, ?cursor:CursorShape) {
		this.child = child;
		this.onClick = onClick;
		this.cursor = cursor;
	}

	public function build(context:BuildContext):ViewRoot {
		final mod = RootModifier();
		mod.cursor = cursor;
		mod.on(UiEventKind.Click, event -> {
			onClick();
			event.preventDefault();
			event.stopPropagation();
		});
		return context.build(child, mod);
	}
}
