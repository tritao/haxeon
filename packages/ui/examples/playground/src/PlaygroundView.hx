import CodePalette;
import EditorCommands;
import EditorGutter;
import EditorOverlays;
import EditorOverlays.ClickableRow;
import LspModels.DiagnosticLevel;
import PlaygroundNavigation;
import PlaygroundShortcuts;
import PlaygroundSidePanel;
import PlaygroundSidePanel.ResolvedTracker;
import Samples;
import SyntaxHighlighter;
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
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Select.SelectOption;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.layout.SplitView.SplitOrientation;
import haxeon.ui.widgets.layout.SplitView.SplitSide;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextDecoration;
import haxeon.ui.widgets.text.TextDecoration.TextDecorationKind;
import haxeon.ui.widgets.text.TextDecoration.TextInlineHint;
import haxeon.ui.widgets.text.TextField;

/** Complete DartPad-inspired Haxeon UI Playground view. */
struct PlaygroundView implements Component implements Equatable {
	public static final Kind = StyleType("haxeon-playground");
	static final EMPTY_INLINE_HINTS:Array<TextInlineHint> = [];

	final state:Shared<PlaygroundState>;

	public function new(state:PlaygroundState) {
		this.state = Shared(state);
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		final app = state.value;
		final palette = CodePalette.forTheme(app.lightTheme);

		final rootStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.editorBg
		};

		app.preview.syncLayout(app);
		final editorPane = buildEditorColumn(app, palette);
		final shell = if (app.embedMode) {
			final embedBar = PlaygroundSidePanel.buildEmbedBottomPanel(app, palette);
			// Embeds have no side panel: a running preview takes the right of the editor.
			final workPane:View = if (app.preview.active) {
				SplitView(editorPane,
					PlaygroundSidePanel.buildPreviewPanel(app, palette),
					orientation: SplitOrientation.Horizontal,
					resizableSide: SplitSide.Trailing,
					extent: app.splitExtent,
					minimumExtent: 260.0,
					maximumExtent: 680.0,
					style: LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
					onResize: next -> {
						app.splitExtent = next;
					});
			} else {
				editorPane;
			};
			final centerView:View = if (app.outputCollapsed) {
				Column([
					Keyed("embed-editor", workPane),
					Keyed("embed-div", Divider()),
					Keyed("embed-out-bar", embedBar)
				], LayoutStyle {
					width = LayoutAxis.grow(),
					height = LayoutAxis.grow()
				});
			} else {
				SplitView(workPane,
					embedBar,
					orientation: SplitOrientation.Vertical,
					resizableSide: SplitSide.Trailing,
					extent: 150.0,
					minimumExtent: 90.0,
					maximumExtent: 340.0,
					style: LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()});
			};
			Column([
				Keyed("toolbar", buildToolbar(app, palette)),
				Keyed("toolbar-div", Divider()),
				Keyed("embed-main", centerView)
			], rootStyle);
		} else {
			final sidePane = PlaygroundSidePanel.buildSidePanel(app, palette);
			final split = SplitView(editorPane,
				sidePane,
				orientation: SplitOrientation.Horizontal,
				resizableSide: SplitSide.Trailing,
				extent: app.splitExtent,
				minimumExtent: 260.0,
				maximumExtent: 680.0,
				style: LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				onResize: next -> {
					app.splitExtent = next;
				});
			Column([
				Keyed("toolbar", buildToolbar(app, palette)),
				Keyed("toolbar-div", Divider()),
				Keyed("main-split", split),
				Keyed("status-div", Divider()),
				Keyed("status-bar", buildStatusBar(app, palette))
			], rootStyle);
		};

		final stackItems:Array<StackChild> = [
			StackChild("shell", shell, width: LayoutAxis.grow(), height: LayoutAxis.grow())
		];

		// Options popover dynamically anchored beneath the Options button at any viewport width.
		if (app.popups.optionsOpen) {
			final btnRect = app.popups.optionsAnchor ?? Rect(960.0, 8.0, 80.0, 32.0);
			final popX = (btnRect.x + btnRect.width - 270.0).max(8.0);
			final popY = btnRect.y + btnRect.height + 6.0;
			stackItems.push(StackChild("options-popup", Popup(buildOptionsPopover(app, palette),
				popX,
				popY,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: () -> {
					app.popups.optionsOpen = false;
				},
					anchor: btnRect,
					label: "Playground options",
					modal: false,
					dimBackdrop: false,
					dismissOnOutside: true,
					dismissOnEscape: true,
					layerZIndex: 25,
					menuSurface: true,
					viewportMargin: 10.0,
					flipHorizontally: true), zIndex: 25, width: LayoutAxis.grow(), height: LayoutAxis.grow()));
		}

		// LSP completion, signature help, and hover popups.
		EditorOverlays.appendPopups(stackItems, palette, app.caretRect,
			app.popups.completionOpen, app.popups.completionLoading, app.lspReady, app.popups.completionItems,
			app.popups.completionSelected,
			idx -> app.acceptCompletion(idx),
			() -> {
				app.popups.completionOpen = false;
				app.popups.completionLoading = false;
			},
				app.popups.signatureHelp,
				() -> {
			app.popups.signatureHelp = null;
		},
			app.popups.hover,
			!app.popups.pointerDown && app.workspace.selectionStart == app.workspace.selectionEnd,
			() -> {
			app.popups.hover = null;
		},
			app.popups.optionsOpen || app.popups.codeActionsOpen || app.popups.renameOpen || app.nav.outlineOpen);

		// LSP quick-fix (`Ctrl+.`) and inline rename (`F2`) popups.
		EditorOverlays.appendActionPopups(stackItems, palette, app.caretRect,
			app.popups.codeActionsOpen, app.popups.codeActions, app.popups.codeActionSelected,
			idx -> app.acceptCodeAction(idx),
			() -> app.closeCodeActions(),
			app.popups.renameOpen, app.popups.renameSymbol, app.popups.renameDraft,
			next -> {
				app.popups.renameDraft = next;
			},
				() -> app.commitRename(),
				() -> app.cancelRename());

		// Go to Symbol / Document Outline (`Ctrl+Shift+O`) filterable quick-pick popup.
		PlaygroundNavigation.appendOutlinePopup(stackItems, palette,
			app.nav.outlineOpen, app.nav.outlineLoading, app.nav.outlineFilter,
			app.nav.outlineItems, app.nav.outlineSelected,
			next -> app.nav.setOutlineFilter(next),
			idx -> app.acceptOutlineSymbol(idx),
			() -> {
				app.nav.closeOutline();
			});

		final root = Stack(stackItems, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});

		final modifier = RootModifier();
		PlaygroundShortcuts.attach(modifier, app);
		return context.build(root, modifier);
	}

	function buildToolbar(app:PlaygroundState, palette:CodePalette):View {
		if (app.embedMode) {
			final titleText = !app.embedTitle.isEmpty()
				? app.embedTitle : 'Haxeon · ${Samples.byId(app.workspace.sampleId).title}';
			return Row([
				Keyed("embed-title", Text(titleText,
					LayoutStyle {padding = Insets(4.0, 2.0, 6.0, 2.0), clipHorizontal = true},
					palette.text,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.None))),
				Keyed("spacer", Spacer()),
				Keyed("reset-btn", Button("Reset",
					onClick: () -> app.resetSample(),
					variant: ButtonVariant.Secondary,
					styleId: "reset-btn")),
				Keyed("open-full-btn", Button("Open in Playground ↗",
					onClick: () -> app.openInFullPlayground(),
					variant: ButtonVariant.Secondary,
					styleId: "open-full-btn")),
				Keyed("run-btn", Button(app.runPending ? "Compiling…" : "▶ Run",
					onClick: () -> app.triggerRun(),
					enabled: !app.runPending,
					variant: ButtonVariant.Primary,
					styleId: "run-btn"))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				wrapMode = LayoutWrapMode.NoWrap,
				padding = Insets(10.0, 6.0, 10.0, 6.0),
				childGap = 6.0,
				background = palette.toolbarBg
			});
		}

		final barStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			wrapMode = LayoutWrapMode.Wrap,
			padding = Insets(12.0, 8.0, 12.0, 8.0),
			rowGap = 6.0,
			columnGap = 8.0,
			background = palette.toolbarBg
		};

		final items:Array<Keyed> = [];

		final sampleOptions:Array<SelectOption<String>> = [
			for (s in Samples.ALL) SelectOption(s.id, s.title, s.id)
		];
		final currentSample = Samples.byId(app.workspace.sampleId);
		items.push(Keyed("sample-select", Select(sampleOptions,
			currentSample.id,
			onChange: chosen -> {
				app.selectSample(Samples.byId(chosen));
			},
				style: LayoutStyle {width = LayoutAxis.fixed(270.0), height = LayoutAxis.fixed(32.0)},
				accessibilityLabel: "Select sample")));

		items.push(Keyed("format-btn", Button("Format",
			onClick: () -> app.requestFormatting(),
			enabled: app.lspReady && !app.workspace.activeFile().readOnly,
			variant: ButtonVariant.Secondary,
			styleId: "format-btn")));

		items.push(Keyed("outline-btn", Button("Symbols",
			onClick: () -> app.requestDocumentSymbols(),
			enabled: app.lspReady,
			variant: ButtonVariant.Secondary,
			styleId: "outline-btn")));

		items.push(Keyed("reset-btn", Button("Reset",
			onClick: () -> app.resetSample(),
			variant: ButtonVariant.Secondary,
			styleId: "reset-btn")));

		items.push(Keyed("copy-btn", Button("Copy",
			onClick: () -> app.copyActiveCode(),
			variant: ButtonVariant.Secondary,
			styleId: "copy-btn")));

		items.push(Keyed("share-btn", Button("Share",
			onClick: () -> app.shareCode(),
			variant: ButtonVariant.Secondary,
			styleId: "share-btn")));

		items.push(Keyed("spacer", Spacer()));

		final statusColor = app.lspReady ? palette.successColor : palette.muted;
		items.push(Keyed("lsp-status", Text(app.lspStatus,
			LayoutStyle {padding = Insets(6.0, 4.0, 6.0, 4.0)},
			statusColor,
			TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))));

		items.push(Keyed("options-btn", ResolvedTracker(Button("Options",
			onClick: () -> {
				app.popups.optionsOpen = !app.popups.optionsOpen;
			},
				variant: ButtonVariant.Secondary,
				selected: app.popups.optionsOpen,
				styleId: "options-btn"),
				rect -> {
			app.popups.optionsAnchor = rect;
		})));

		items.push(Keyed("autorun-btn", Button("Auto",
			onClick: () -> app.toggleAutoRun(),
			variant: ButtonVariant.Secondary,
			selected: app.autoRunEnabled,
			accessibilityLabel: app.autoRunEnabled ? "Auto-run enabled" : "Auto-run disabled",
			styleId: "auto-run-toggle")));

		items.push(Keyed("run-btn", Button(app.runPending ? "Compiling…" : "▶ Run",
			onClick: () -> app.triggerRun(),
			enabled: !app.runPending,
			variant: ButtonVariant.Primary,
			styleId: "run-btn")));

		return Row(items, barStyle);
	}

	function buildEditorColumn(app:PlaygroundState, palette:CodePalette):View {
		final activeFile = app.workspace.activeFile();
		final children:Array<Keyed> = [];
		if (!app.embedMode || app.workspace.files.length > 1) {
			children.push(Keyed("file-tabs", buildFileTabs(app, palette)));
			children.push(Keyed("file-tabs-div", Divider()));
		}
		if (activeFile.readOnly) {
			final closeIdx = app.workspace.activeFileIndex;
			children.push(Keyed("ro-banner", Row([
				Keyed("ro-label", Text('Read-only stdlib · ${activeFile.path}',
					LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
					palette.accent,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None))),
				Keyed("ro-close", Button("Close",
					onClick: () -> app.closeFile(closeIdx),
					variant: ButtonVariant.Secondary,
					styleId: "ro-close"))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 8.0,
				padding = Insets(10.0, 5.0, 10.0, 5.0),
				background = palette.toolbarBg
			})));
			children.push(Keyed("ro-div", Divider()));
		}
		if (activeFile.codeLenses.length > 0) {
			children.push(Keyed("codelens-bar", PlaygroundNavigation.buildCodeLensBar(palette,
				activeFile.codeLenses,
				app.runPending,
				idx -> app.runCodeLens(idx),
				() -> app.runAllCodeLenses())));
			children.push(Keyed("codelens-div", Divider()));
		}
		children.push(Keyed("editor-area", buildEditorArea(app, palette)));
		return Column(children, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.editorBg
		});
	}

	function buildFileTabs(app:PlaygroundState, palette:CodePalette):View {
		final stripStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			wrapMode = LayoutWrapMode.Wrap,
			padding = Insets(8.0, 5.0, 8.0, 5.0),
			rowGap = 4.0,
			columnGap = 6.0,
			background = palette.gutterBg
		};
		final tabs:Array<Keyed> = [];
		var editableCount = 0;
		for (i in 0...app.workspace.files.length) {
			final f = app.workspace.files[i];
			if (!f.readOnly)
				editableCount++;
			final isActive = i == app.workspace.activeFileIndex;
			final fileErrors = f.diagnostics.length;
			final closable = i > 0 && (!app.embedMode || f.readOnly);
			final baseName = f.displayName();
			final idx = i;

			final pillChildren:Array<Keyed> = [
				Keyed("lbl", Text(baseName, null,
					isActive ? palette.text : palette.muted,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.None)))
			];
			if (fileErrors > 0) {
				pillChildren.push(Keyed("err", Text('($fileErrors)', null, palette.errorColor,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))));
			}
			if (closable) {
				pillChildren.push(Keyed("close", ClickableRow(Row([
					Keyed("x", Text("×", null, palette.muted,
						TextStyleOverride(fontSize: Length.px(14.0), wrap: TextWrap.None)))
				], LayoutStyle {
					padding = Insets(4.0, 0.0, 2.0, 0.0),
					childAlignY = LayoutAlignmentY.Center,
					radius = CornerRadii.all(3.0)
				}), () -> app.closeFile(idx), CursorShape.Hand)));
			}

			final pillInner = ClickableRow(Row(pillChildren, LayoutStyle {
				height = LayoutAxis.fixed(28.0),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 6.0,
				padding = Insets(10.0, 0.0, closable ? 6.0 : 10.0, 0.0),
				background = isActive ? palette.editorBg : palette.toolbarBg,
				radius = CornerRadii.all(5.0)
			}), () -> app.switchFile(idx), CursorShape.Hand);

			tabs.push(Keyed('ftab-${f.uri()}', Column([Keyed("in", pillInner)], LayoutStyle {
				padding = Insets(1.0, 1.0, 1.0, 1.0),
				background = isActive ? palette.accent : palette.border,
				radius = CornerRadii.all(6.0)
			})));
		}
		if (!app.embedMode && editableCount < 6) {
			tabs.push(Keyed("add-file", Button("+ File",
				onClick: () -> app.addNewFile(),
				variant: ButtonVariant.Secondary,
				styleId: "add-file")));
		}
		return Row(tabs, stripStyle);
	}

	function buildEditorArea(app:PlaygroundState, palette:CodePalette):View {
		final activeFile = app.workspace.activeFile();
		final doc = activeFile.document;
		final activeLine = app.workspace.activeLine();
		final gutter = EditorGutter(doc.paragraphCount(),
			activeLine,
			app.fontSize,
			palette.gutterText,
			palette.gutterActiveText,
			palette.gutterBg,
			palette.errorColor,
			palette.warningColor,
			activeFile.diagnostics,
			app.workspace.diagnosticsRevision,
			activeFile.foldingRanges,
			activeFile.foldingRangesRevision,
			activeFile.collapsedFolds,
			activeFile.collapsedFoldsRevision,
			range -> app.toggleFold(range));

		final fieldStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(10.0, 10.0, 24.0, 24.0),
			background = palette.editorBg
		};

		final field = TextField("",
			style: fieldStyle,
			label: 'Haxeon editor: ${activeFile.path}',
			textStyle: TextStyle(app.fontSize, FontFamily.Monospace),
			textColor: palette.text,
			multiline: true,
			document: doc,
			onEdit: tx -> {
				final prevS = app.workspace.selectionStart;
				final prevE = app.workspace.selectionEnd;
				app.workspace.controlledSelection = null;
				app.workspace.selectionStart = tx.selectionStart;
				app.workspace.selectionEnd = tx.selectionEnd;
				app.notifyTextFieldEdit(prevS, prevE, tx.replacementText);
			},
				readOnly: activeFile.readOnly,
				tabWidth: 4,
				wrap: TextWrap.None,
				codeWordBoundaries: true,
				historyManagedExternally: true,
				presentationRevision: app.presentationRevision,
				onSelectionChange: sel -> {
			app.notifySelectionChanged(sel.anchor, sel.focus);
		},
			onCaretRect: rect -> {
			app.caretRect = rect;
		},
			onLayoutResolved: (layout, geometry) -> {
			gutter.resolveTextLayout(layout, geometry);
		},
			onEditIntent: (intent, _) -> {
			if (activeFile.readOnly)
				return false;
			final prevS = app.workspace.selectionStart;
			final prevE = app.workspace.selectionEnd;
			switch intent {
				case Insert(text) if (text == "\n"):
					return app.applyCommandResult(prevS, prevE, EditorCommands.smartEnter(doc, prevS, prevE), "\n");
				case Insert(text):
					final paired = EditorCommands.tryAutoPair(doc, prevS, prevE, text);
					if (paired != null)
						return app.applyCommandResult(prevS, prevE, paired, text);
					return false;
				case DeleteBackward:
					final bs = EditorCommands.trySmartBackspace(doc, prevS, prevE);
					if (bs != null)
						return app.applyCommandResult(prevS, prevE, bs, "");
					return false;
				case _:
					return false;
			}
		},
			onTextPointerDown: (offset, event) -> {
			if (event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super)) {
				app.closeCompletions();
				app.clearCtrlHover();
				app.workspace.selectionStart = offset;
				app.workspace.selectionEnd = offset;
				app.requestDefinition();
				return true;
			}
			app.popups.hover = null;
			return false;
		},
			onTextPointerMove: (offset, event) -> {
			if (app.popups.ctrlHoverHintId >= 0) {
				app.popups.hover = null;
				return;
			}
			final isCtrl = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
			app.updateCtrlHover(offset, isCtrl);
			app.requestHoverAt(offset, event.x, event.y);
		},
			selectionProvider: () -> app.workspace.controlledSelection,
			paintRunProvider: (start, end) -> SyntaxHighlighter.paintRuns(doc, palette, activeFile.semanticTokens,
			activeFile.semanticRevision, start, end),
			decorationProvider: (start, end) -> buildDecorations(app, palette, start, end),
			inlineHintProvider: (start, end) -> buildInlineHints(app, palette, start, end),
			onInlineHintPointerDown: (hint, event) -> {
			if (hint.targetId >= 0
				&& (event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super))) {
				return app.navigateToInlayHint(hint.targetId);
			}
			return false;
		},
			onInlineHintPointerMove: (hint, event) -> {
			final isCtrl = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
			app.updateCtrlHoverHint(hint != null ? hint.targetId : -1, isCtrl);
		},
			foldedRanges: activeFile.collapsedFolds,
			onUnfoldRange: range -> app.unfoldRange(range));

		final scroll = ScrollView(field,
			LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow(), background = palette.editorBg},
			ScrollAxis.Both,
			controller: app.editorScroll,
			fillViewport: true);

		final hasCtrlLink = (app.popups.ctrlHoverStart >= 0 && app.popups.ctrlHoverEnd > app.popups.ctrlHoverStart)
			|| app.popups.ctrlHoverHintId >= 0;
		return PointerLeaveHandler(Row([
			Keyed("gutter", gutter),
			Keyed('editor-scroll-${activeFile.path}', scroll)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		}), () -> {
			app.popups.hover = null;
			app.popups.lastPointerOffset = -1;
			app.popups.lastPointerHintId = -1;
			app.clearCtrlHover();
		}, hasCtrlLink ? CursorShape.Hand : null);
	}

	function buildDecorations(app:PlaygroundState, palette:CodePalette, start:Int, end:Int):Array<TextDecoration> {
		final out:Array<TextDecoration> = [];
		final activeFile = app.workspace.activeFile();
		final doc = activeFile.document;
		final caret = app.workspace.selectionEnd.max(0).min(doc.codepointCount);
		out.push(TextDecoration(caret, caret, palette.activeLineBg, TextDecorationKind.WholeLineBackground));

		final pair = SyntaxHighlighter.matchBracket(doc, caret);
		if (pair != null) {
			if (pair.open + 1 > start && pair.open < end) {
				out.push(TextDecoration(pair.open, pair.open + 1, palette.bracketMatchBg,
					TextDecorationKind.Background));
			}
			if (pair.close + 1 > start && pair.close < end) {
				out.push(TextDecoration(pair.close, pair.close + 1, palette.bracketMatchBg,
					TextDecorationKind.Background));
			}
		}

		final docLen = doc.codepointCount;
		if (activeFile.highlightsRevision == doc.revision && activeFile.highlights.length > 0) {
			for (h in activeFile.highlights) {
				if (h.end <= start || h.start >= end)
					continue;
				final hs = h.start.max(0).min(docLen);
				final he = h.end.max(hs).min(docLen);
				if (he > hs) {
					out.push(TextDecoration(hs, he, h.write ? palette.highlightWriteBg : palette.highlightReadBg,
						TextDecorationKind.Background));
				}
			}
		}
		if (app.popups.ctrlHoverStart >= 0 && app.popups.ctrlHoverEnd > app.popups.ctrlHoverStart) {
			final cs = app.popups.ctrlHoverStart.max(0).min(docLen);
			final ce = app.popups.ctrlHoverEnd.max(cs).min(docLen);
			if (ce > cs && ce > start && cs < end)
				out.push(TextDecoration(cs, ce, palette.accent, TextDecorationKind.Underline));
		}
		for (d in activeFile.diagnostics) {
			if (d.end <= start || d.start >= end)
				continue;
			final ds = d.start.max(0).min(docLen);
			final de = d.end.max(ds).min(docLen);
			if (de <= ds)
				continue;
			final color = d.severity == Error ? palette.errorColor : palette.warningColor;
			out.push(TextDecoration(ds, de, color, TextDecorationKind.WavyUnderline));
		}
		return out;
	}

	function buildInlineHints(app:PlaygroundState, palette:CodePalette, start:Int,
			end:Int):Array<TextInlineHint> {
		if (!app.inlayHintsEnabled)
			return EMPTY_INLINE_HINTS;
		final activeFile = app.workspace.activeFile();
		final doc = activeFile.document;
		if (activeFile.inlayHints.length == 0 || activeFile.inlayHintsRevision != doc.revision)
			return EMPTY_INLINE_HINTS;
		final out:Array<TextInlineHint> = [];
		for (i in 0...activeFile.inlayHints.length) {
			final h = activeFile.inlayHints[i];
			if (h.offset < start || h.offset > end)
				continue;
			final label = h.label.trim();
			if (label.isEmpty())
				continue;
			final targetId = h.targetUri != null ? i : -1;
			final hintColor = targetId >= 0 && app.popups.ctrlHoverHintId == i ? palette.accent : palette.inlayHintText;
			out.push(TextInlineHint(h.offset, label, hintColor, palette.inlayHintBg,
				paddingLeft: h.isType, paddingRight: !h.isType, targetId:));
		}
		return out;
	}

	function buildOptionsPopover(app:PlaygroundState, palette:CodePalette):View {
		final labelStyle = TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None);
		final rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		};
		final nsRow = Row([
			Keyed("ns-strict", Button("Strict",
				onClick: () -> app.setNullSafety("strict"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "strict")),
			Keyed("ns-strict-threaded", Button("Threaded",
				onClick: () -> app.setNullSafety("strict-threaded"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "strict-threaded")),
			Keyed("ns-off", Button("Off",
				onClick: () -> app.setNullSafety("off"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "off"))
		], rowStyle);

		final warnRow = Row([
			Keyed("werror-off", Button("Allow Warnings",
				onClick: () -> app.setWarningsAsErrors(false),
				variant: ButtonVariant.Secondary,
				selected: !app.warningsAsErrors)),
			Keyed("werror-on", Button("-W error",
				onClick: () -> app.setWarningsAsErrors(true),
				variant: ButtonVariant.Secondary,
				selected: app.warningsAsErrors))
		], rowStyle);

		final sizeRow = Row([
			Keyed("sz-12", Button("12px",
				onClick: () -> app.setFontSize(12.0),
				variant: ButtonVariant.Secondary,
				selected: app.fontSize == 12.0)),
			Keyed("sz-14", Button("14px",
				onClick: () -> app.setFontSize(14.0),
				variant: ButtonVariant.Secondary,
				selected: app.fontSize == 14.0)),
			Keyed("sz-16", Button("16px",
				onClick: () -> app.setFontSize(16.0),
				variant: ButtonVariant.Secondary,
				selected: app.fontSize == 16.0))
		], rowStyle);

		final themeRow = Row([
			Keyed("th-dark", Button("Dark",
				onClick: () -> app.setTheme(false),
				variant: ButtonVariant.Secondary,
				selected: !app.lightTheme)),
			Keyed("th-light", Button("Light",
				onClick: () -> app.setTheme(true),
				variant: ButtonVariant.Secondary,
				selected: app.lightTheme))
		], rowStyle);

		final inlayRow = Row([
			Keyed("inlay-off", Button("Off",
				onClick: () -> app.setInlayHintsEnabled(false),
				variant: ButtonVariant.Secondary,
				selected: !app.inlayHintsEnabled)),
			Keyed("inlay-on", Button("On",
				onClick: () -> app.setInlayHintsEnabled(true),
				variant: ButtonVariant.Secondary,
				selected: app.inlayHintsEnabled))
		], rowStyle);

		final autoRunRow = Row([
			Keyed("autorun-off", Button("Off",
				onClick: () -> app.setAutoRunEnabled(false),
				variant: ButtonVariant.Secondary,
				selected: !app.autoRunEnabled)),
			Keyed("autorun-on", Button("On",
				onClick: () -> app.setAutoRunEnabled(true),
				variant: ButtonVariant.Secondary,
				selected: app.autoRunEnabled))
		], rowStyle);

		return Column([
			Keyed("opt-ns-lbl", Text("Null Safety", null, palette.muted, labelStyle)),
			Keyed("opt-ns-row", nsRow),
			Keyed("opt-we-lbl", Text("Compiler Warnings", null, palette.muted, labelStyle)),
			Keyed("opt-we-row", warnRow),
			Keyed("opt-ar-lbl", Text("Auto-Run on Edit", null, palette.muted, labelStyle)),
			Keyed("opt-ar-row", autoRunRow),
			Keyed("opt-inlay-lbl", Text("Inlay Type & Param Hints", null, palette.muted, labelStyle)),
			Keyed("opt-inlay-row", inlayRow),
			Keyed("opt-sz-lbl", Text("Editor Font Size", null, palette.muted, labelStyle)),
			Keyed("opt-sz-row", sizeRow),
			Keyed("opt-th-lbl", Text("Theme", null, palette.muted, labelStyle)),
			Keyed("opt-th-row", themeRow)
		], LayoutStyle {
			width = LayoutAxis.fixed(266.0),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 12.0, 12.0, 12.0),
			childGap = 8.0,
			background = palette.toolbarBg,
			radius = CornerRadii.all(6.0)
		});
	}

	function buildStatusBar(app:PlaygroundState, palette:CodePalette):View {
		final lc = app.workspace.cursorLineColumn();
		final errs = app.workspace.errorCount();
		final warns = app.workspace.warningCount();
		final style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			padding = Insets(10.0, 5.0, 10.0, 5.0),
			childGap = 12.0,
			background = palette.statusBg
		};
		final textOverride = TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5),
			wrap: TextWrap.None);

		final activeFile = app.workspace.activeFile();
		final fileLabel = activeFile.shortStatusName();
		final diagLabel = errs == 0 && warns == 0 ? "0 errors"
			: (warns > 0 ? '$errs err · $warns warn' : '$errs err');
		final toast = app.popups.toastText;
		final middleText = toast != null && !toast.isEmpty() ? toast : app.runStatus;
		final middleColor = toast != null && !toast.isEmpty() ? palette.successColor : palette.muted;

		return Row([
			Keyed("file", Text(fileLabel, null, activeFile.readOnly ? palette.accent : palette.text, textOverride)),
			Keyed("pos", Text('Ln ${lc.line}, Col ${lc.col}', null, palette.text, textOverride)),
			Keyed("errs", Text(diagLabel, null,
				errs > 0 ? palette.errorColor : (warns > 0 ? palette.warningColor : palette.muted), textOverride)),
			Keyed("ns", Text('null:${app.nullSafety}', null, palette.muted, textOverride)),
			Keyed("status-msg", Text(middleText,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				middleColor,
				textOverride)),
			Keyed("hints", Text("^Space · ^⇧O · ⇧F12 · F12", null, palette.muted, textOverride))
		], style);
	}
}

/** Dismisses transient hover popups when the pointer leaves the editor surface. */
private class PointerLeaveHandler implements View {
	final onLeave:() -> Void;
	final cursor:Null<CursorShape>;

	public function new(final child:View, escaping onLeave:() -> Void, ?cursor:CursorShape) {
		this.onLeave = onLeave;
		this.cursor = cursor;
	}

	public function build(context:BuildContext):ViewRoot {
		final mod = RootModifier();
		mod.cursor = cursor;
		mod.on(UiEventKind.HoverLeave, _ -> onLeave());
		return context.build(child, mod);
	}
}
