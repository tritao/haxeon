import CodePalette;
import EditorCommands;
import EditorGutter;
import EditorOverlays;
import EditorOverlays.ClickableRow;
import LspModels.DiagnosticLevel;
import LspModels.OutputLineKind;
import PlaygroundFile.PanelTab;
import PlaygroundNavigation;
import PreviewSurface;
import Samples;
import SyntaxHighlighter;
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
import haxeon.ui.Rect;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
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
import haxeon.ui.widgets.text.TextEditorState.TextEditIntent;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;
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

		app.syncPreviewLayout();
		final editorPane = buildEditorColumn(app, palette);
		final shell = if (app.embedMode) {
			final embedBar = buildEmbedBottomPanel(app, palette);
			// Embeds have no side panel: a running preview takes the right of the editor.
			final workPane:View = if (app.previewActive) {
				SplitView(editorPane,
					buildPreviewPanel(app, palette),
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
			final sidePane = buildSidePanel(app, palette);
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
		if (app.optionsOpen) {
			final btnRect = app.optionsAnchor ?? Rect(960.0, 8.0, 80.0, 32.0);
			final popX = (btnRect.x + btnRect.width - 270.0).max(8.0);
			final popY = btnRect.y + btnRect.height + 6.0;
			stackItems.push(StackChild("options-popup", Popup(buildOptionsPopover(app, palette),
				popX,
				popY,
				style: LayoutStyle {padding = Insets(0.0, 0.0, 0.0, 0.0)},
				onDismiss: () -> {
					app.optionsOpen = false;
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
			app.completionOpen, app.completionLoading, app.lspReady, app.completionItems, app.completionSelected,
			idx -> app.acceptCompletion(idx),
			() -> {
				app.completionOpen = false;
				app.completionLoading = false;
			},
				app.signatureHelp,
				() -> {
			app.signatureHelp = null;
		},
			app.hover,
			!app.pointerDown && app.selectionStart == app.selectionEnd,
			() -> {
			app.hover = null;
		},
			app.optionsOpen || app.codeActionsOpen || app.renameOpen || app.nav.outlineOpen);

		// LSP quick-fix (`Ctrl+.`) and inline rename (`F2`) popups.
		EditorOverlays.appendActionPopups(stackItems, palette, app.caretRect,
			app.codeActionsOpen, app.codeActions, app.codeActionSelected,
			idx -> app.acceptCodeAction(idx),
			() -> app.closeCodeActions(),
			app.renameOpen, app.renameSymbol, app.renameDraft,
			next -> {
				app.renameDraft = next;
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

		// Global playground shortcuts + IDE editor commands + popup navigation intercepted in Capture phase.
		final modifier = RootModifier();
		final handleKey = (event:UiEvent, isRepeat:Bool) -> {
			final ctrl = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
			final shift = event.modifiers.contains(UiModifier.Shift);
			final alt = event.modifiers.contains(UiModifier.Alt);
			if (event.key == UiKey.Escape
				&& (app.completionOpen || app.codeActionsOpen || app.renameOpen || app.nav.outlineOpen
				|| app.hover != null || app.signatureHelp != null || app.optionsOpen)) {
				app.dismissPopups();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			// While the Outline quick-pick is open, intercept navigation keys and let typing flow to its filter field.
			if (app.nav.outlineOpen) {
				if (event.key == UiKey.Down) {
					app.nav.moveOutlineSelection(1);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.Up) {
					app.nav.moveOutlineSelection(-1);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.PageDown) {
					app.nav.moveOutlineSelection(6);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.PageUp) {
					app.nav.moveOutlineSelection(-6);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (!isRepeat && event.key == UiKey.Enter && app.nav.outlineItems.length > 0) {
					app.acceptOutlineSymbol(app.nav.outlineSelected);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				return;
			}
			// While the Rename popup input is open, let typing/Enter flow directly to its TextField.
			if (app.renameOpen)
				return;
			if (app.codeActionsOpen && app.codeActions.length > 0) {
				final count = app.codeActions.length;
				if (event.key == UiKey.Down) {
					app.codeActionSelected = (app.codeActionSelected + 1) % count;
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.Up) {
					app.codeActionSelected = (app.codeActionSelected + count - 1) % count;
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (!isRepeat && (event.key == UiKey.Tab || event.key == UiKey.Enter)) {
					app.acceptCodeAction(app.codeActionSelected);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}
			if (app.completionOpen && app.completionItems.length > 0) {
				final count = app.completionItems.length;
				if (event.key == UiKey.Down) {
					app.completionSelected = (app.completionSelected + 1) % count;
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.Up) {
					app.completionSelected = (app.completionSelected + count - 1) % count;
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.PageDown) {
					app.completionSelected = (app.completionSelected + 6).min(count - 1);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (event.key == UiKey.PageUp) {
					app.completionSelected = (app.completionSelected - 6).max(0);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
				if (!isRepeat && (event.key == UiKey.Tab || event.key == UiKey.Enter)) {
					app.acceptCompletion(app.completionSelected);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}

			// Unified Undo / Redo (Ctrl+Z, Ctrl+Shift+Z, Ctrl+Y).
			if (ctrl && !alt && event.key == UiKey.Z) {
				if (shift ? app.redo() : app.undo()) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}
			if (ctrl && !alt && !shift && event.key == UiKey.Y) {
				if (app.redo()) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}

			// Standard IDE code-editor shortcuts (editable files only).
			final activeFile = app.activeFile();
			if (!activeFile.readOnly) {
				final doc = activeFile.document;
				final prevS = app.selectionStart;
				final prevE = app.selectionEnd;

				// Tab / Shift+Tab: indent / outdent instead of jumping focus out of the code editor.
				if (!ctrl && !alt && event.key == UiKey.Tab) {
					if (shift)
						app.applyCommandResult(prevS, prevE, EditorCommands.outdent(doc, prevS, prevE));
					else
						app.applyCommandResult(prevS, prevE, EditorCommands.indent(doc, prevS, prevE), "\t");
					event.preventDefault();
					event.stopPropagation();
					return;
				}

				// Ctrl+/: toggle line comment.
				if (ctrl && !alt && event.key == UiKey.Slash && !isRepeat) {
					app.applyCommandResult(prevS, prevE, EditorCommands.toggleLineComment(doc, prevS, prevE));
					event.preventDefault();
					event.stopPropagation();
					return;
				}

				// Alt+Up / Alt+Down: move line(s); Shift+Alt+Up / Down: duplicate line(s).
				if (alt && !ctrl && (event.key == UiKey.Up || event.key == UiKey.Down)) {
					final next = shift
						? EditorCommands.duplicateLines(doc, prevS, prevE, event.key == UiKey.Down)
						: EditorCommands.moveLines(doc, prevS, prevE, event.key == UiKey.Up ? -1 : 1);
					app.applyCommandResult(prevS, prevE, next);
					event.preventDefault();
					event.stopPropagation();
					return;
				}

				// Ctrl+Shift+K: delete current/selected line(s).
				if (ctrl && shift && !alt && event.key == UiKey.K) {
					app.applyCommandResult(prevS, prevE, EditorCommands.deleteLines(doc, prevS, prevE));
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}

			// Ctrl+Shift+[ / Ctrl+Shift+]: fold / unfold range at cursor (works in read-only stdlib tabs too).
			if (ctrl && shift && !alt && event.key == UiKey.LeftBracket && !isRepeat) {
				if (app.foldAtCursor()) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}
			if (ctrl && shift && !alt && event.key == UiKey.RightBracket && !isRepeat) {
				if (app.unfoldAtCursor()) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}

			// Ctrl+D: select word under cursor (works in read-only stdlib tabs too).
			if (ctrl && !shift && !alt && event.key == UiKey.D && !isRepeat) {
				final word = EditorCommands.selectWord(app.activeDocument(), app.selectionEnd);
				if (word != null) {
					app.applyCommandResult(app.selectionStart, app.selectionEnd, word);
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}

			if (isRepeat)
				return;
			if (ctrl && shift && event.key == UiKey.Space) {
				app.requestSignatureHelp();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (ctrl && event.key == UiKey.Space) {
				app.requestCompletion();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (ctrl && event.key == UiKey.Enter) {
				app.triggerRun();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (ctrl && !alt && ((shift && event.key == UiKey.F) || (!shift && event.key == UiKey.S))) {
				app.requestFormatting();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (ctrl && !alt && !shift && event.key == UiKey.Period) {
				app.requestCodeActions();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (event.key == UiKey.F2) {
				app.requestPrepareRename();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (ctrl && shift && !alt && event.key == UiKey.O) {
				app.requestDocumentSymbols();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (shift && !ctrl && !alt && event.key == UiKey.F12) {
				app.requestReferences();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (event.key == UiKey.F12) {
				app.requestDefinition();
				event.preventDefault();
				event.stopPropagation();
			}
		};
		modifier.on(UiEventKind.KeyDown, event -> {
			if (isCtrlOrSuperKey(event.key))
				app.setCtrlHeld(true);
			handleKey(event, false);
		}, UiEventPhase.Capture);
		modifier.on(UiEventKind.KeyRepeat, event -> handleKey(event, true), UiEventPhase.Capture);
		modifier.on(UiEventKind.KeyUp, event -> {
			if (isCtrlOrSuperKey(event.key))
				app.setCtrlHeld(false);
		}, UiEventPhase.Capture);
		modifier.on(UiEventKind.Blur, _ -> {
			app.setCtrlHeld(false);
		}, UiEventPhase.Capture);
		modifier.on(UiEventKind.PointerDown, _ -> {
			app.pointerDown = true;
			app.hover = null;
		}, UiEventPhase.Capture);
		modifier.on(UiEventKind.PointerUp, _ -> {
			app.pointerDown = false;
		}, UiEventPhase.Capture);
		modifier.on(UiEventKind.PointerCancel, _ -> {
			app.pointerDown = false;
		}, UiEventPhase.Capture);
		return context.build(root, modifier);
	}

	function buildToolbar(app:PlaygroundState, palette:CodePalette):View {
		if (app.embedMode) {
			final titleText = !app.embedTitle.isEmpty()
				? app.embedTitle : 'Haxeon · ${Samples.byId(app.sampleId).title}';
			return Row([
				Keyed("embed-title", Text(titleText,
					LayoutStyle {padding = Insets(4.0, 2.0, 6.0, 2.0), clipHorizontal = true},
					palette.text,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.None))),
				Keyed("spacer", Spacer()),
				Keyed("reset-btn", Button("Reset",
					onClick: () -> app.resetSample(),
					variant: ButtonVariant.Secondary)),
				Keyed("open-full-btn", Button("Open in Playground ↗",
					onClick: () -> app.openInFullPlayground(),
					variant: ButtonVariant.Secondary)),
				Keyed("run-btn", Button(app.runPending ? "Compiling…" : "▶ Run",
					onClick: () -> app.triggerRun(),
					enabled: !app.runPending,
					variant: ButtonVariant.Primary))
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
		final currentSample = Samples.byId(app.sampleId);
		items.push(Keyed("sample-select", Select(sampleOptions,
			currentSample.id,
			onChange: chosen -> {
				app.selectSample(Samples.byId(chosen));
			},
				style: LayoutStyle {width = LayoutAxis.fixed(270.0), height = LayoutAxis.fixed(32.0)},
				accessibilityLabel: "Select sample")));

		items.push(Keyed("format-btn", Button("Format",
			onClick: () -> app.requestFormatting(),
			enabled: app.lspReady && !app.activeFile().readOnly,
			variant: ButtonVariant.Secondary)));

		items.push(Keyed("outline-btn", Button("Symbols",
			onClick: () -> app.requestDocumentSymbols(),
			enabled: app.lspReady,
			variant: ButtonVariant.Secondary)));

		items.push(Keyed("reset-btn", Button("Reset",
			onClick: () -> app.resetSample(),
			variant: ButtonVariant.Secondary)));

		items.push(Keyed("copy-btn", Button("Copy",
			onClick: () -> app.copyActiveCode(),
			variant: ButtonVariant.Secondary)));

		items.push(Keyed("share-btn", Button("Share",
			onClick: () -> app.shareCode(),
			variant: ButtonVariant.Secondary)));

		items.push(Keyed("spacer", Spacer()));

		final statusColor = app.lspReady ? palette.successColor : palette.muted;
		items.push(Keyed("lsp-status", Text(app.lspStatus,
			LayoutStyle {padding = Insets(6.0, 4.0, 6.0, 4.0)},
			statusColor,
			TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))));

		items.push(Keyed("options-btn", ResolvedTracker(Button("Options",
			onClick: () -> {
				app.optionsOpen = !app.optionsOpen;
			},
				variant: ButtonVariant.Secondary,
				selected: app.optionsOpen),
				rect -> {
			app.optionsAnchor = rect;
		})));

		items.push(Keyed("run-btn", Button(app.runPending ? "Compiling…" : "▶ Run",
			onClick: () -> app.triggerRun(),
			enabled: !app.runPending,
			variant: ButtonVariant.Primary)));

		return Row(items, barStyle);
	}

	function buildEditorColumn(app:PlaygroundState, palette:CodePalette):View {
		final activeFile = app.activeFile();
		final children:Array<Keyed> = [];
		if (!app.embedMode || app.files.length > 1) {
			children.push(Keyed("file-tabs", buildFileTabs(app, palette)));
			children.push(Keyed("file-tabs-div", Divider()));
		}
		if (activeFile.readOnly) {
			final closeIdx = app.activeFileIndex;
			children.push(Keyed("ro-banner", Row([
				Keyed("ro-label", Text('Read-only stdlib · ${activeFile.path}',
					LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
					palette.accent,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None))),
				Keyed("ro-close", Button("Close",
					onClick: () -> app.closeFile(closeIdx),
					variant: ButtonVariant.Secondary))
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
		for (i in 0...app.files.length) {
			final f = app.files[i];
			if (!f.readOnly)
				editableCount++;
			final isActive = i == app.activeFileIndex;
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
				variant: ButtonVariant.Secondary)));
		}
		return Row(tabs, stripStyle);
	}

	function buildEditorArea(app:PlaygroundState, palette:CodePalette):View {
		final activeFile = app.activeFile();
		final doc = activeFile.document;
		final activeLine = app.activeLine();
		final gutter = EditorGutter(doc.paragraphCount(),
			activeLine,
			app.fontSize,
			palette.gutterText,
			palette.gutterActiveText,
			palette.gutterBg,
			palette.errorColor,
			palette.warningColor,
			activeFile.diagnostics,
			app.diagnosticsRevision,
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
				final prevS = app.selectionStart;
				final prevE = app.selectionEnd;
				app.controlledSelection = null;
				app.selectionStart = tx.selectionStart;
				app.selectionEnd = tx.selectionEnd;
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
			final prevS = app.selectionStart;
			final prevE = app.selectionEnd;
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
				app.selectionStart = offset;
				app.selectionEnd = offset;
				app.requestDefinition();
				return true;
			}
			app.hover = null;
			return false;
		},
			onTextPointerMove: (offset, event) -> {
			if (app.ctrlHoverHintId >= 0) {
				app.hover = null;
				return;
			}
			final isCtrl = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
			app.updateCtrlHover(offset, isCtrl);
			app.requestHoverAt(offset, event.x, event.y);
		},
			selectionProvider: () -> app.controlledSelection,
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

		final hasCtrlLink = (app.ctrlHoverStart >= 0 && app.ctrlHoverEnd > app.ctrlHoverStart)
			|| app.ctrlHoverHintId >= 0;
		return PointerLeaveHandler(Row([
			Keyed("gutter", gutter),
			Keyed('editor-scroll-${activeFile.path}', scroll)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		}), () -> {
			app.hover = null;
			app.lastPointerOffset = -1;
			app.lastPointerHintId = -1;
			app.clearCtrlHover();
		}, hasCtrlLink ? CursorShape.Hand : null);
	}

	function buildDecorations(app:PlaygroundState, palette:CodePalette, start:Int, end:Int):Array<TextDecoration> {
		final out:Array<TextDecoration> = [];
		final activeFile = app.activeFile();
		final doc = activeFile.document;
		final caret = app.selectionEnd.max(0).min(doc.codepointCount);
		out.push(TextDecoration(caret, caret, palette.activeLineBg, TextDecorationKind.WholeLineBackground));

		final pair = SyntaxHighlighter.matchBracket(doc, caret);
		if (pair != null) {
			if (pair.open + 1 > start && pair.open < end)
				out.push(TextDecoration(pair.open, pair.open + 1, palette.bracketMatchBg,
					TextDecorationKind.Background));
			if (pair.close + 1 > start && pair.close < end)
				out.push(TextDecoration(pair.close, pair.close + 1, palette.bracketMatchBg,
					TextDecorationKind.Background));
		}

		final docLen = doc.codepointCount;
		if (activeFile.highlightsRevision == doc.revision && activeFile.highlights.length > 0) {
			for (h in activeFile.highlights) {
				if (h.end <= start || h.start >= end)
					continue;
				final hs = h.start.max(0).min(docLen);
				final he = h.end.max(hs).min(docLen);
				if (he > hs)
					out.push(TextDecoration(hs, he, h.write ? palette.highlightWriteBg : palette.highlightReadBg,
						TextDecorationKind.Background));
			}
		}
		if (app.ctrlHoverStart >= 0 && app.ctrlHoverEnd > app.ctrlHoverStart) {
			final cs = app.ctrlHoverStart.max(0).min(docLen);
			final ce = app.ctrlHoverEnd.max(cs).min(docLen);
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
		final activeFile = app.activeFile();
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
			final hintColor = targetId >= 0 && app.ctrlHoverHintId == i ? palette.accent : palette.inlayHintText;
			out.push(TextInlineHint(h.offset, label, hintColor, palette.inlayHintBg,
				paddingLeft: h.isType, paddingRight: !h.isType, targetId: targetId));
		}
		return out;
	}

	function buildSidePanel(app:PlaygroundState, palette:CodePalette):View {
		final panelStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.gutterBg
		};

		final tabBarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			padding = Insets(10.0, 6.0, 10.0, 6.0),
			childGap = 6.0,
			background = palette.toolbarBg
		};

		final refCount = app.nav.references.length;
		final refsLabel = refCount > 0 ? 'Refs ($refCount)' : "Refs";
		final tabItems:Array<Keyed> = [Keyed("tab-output", Button("Output",
			onClick: () -> {
				app.activeTab = Output;
			},
				variant: ButtonVariant.Secondary,
				selected: app.activeTab == Output)),
				Keyed("tab-docs", Button("Docs",
				onClick: () -> {
			app.activeTab = Docs;
			app.requestCursorDocs();
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Docs)),
			Keyed("tab-refs", Button(refsLabel,
			onClick: () -> {
			app.activeTab = Refs;
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Refs)),
			Keyed("tab-ir", Button("IR",
			onClick: () -> {
			app.activeTab = Ir;
			app.requestIrIfNeeded();
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Ir))];
		if (app.previewActive) {
			tabItems.push(Keyed("tab-preview", Button("Preview",
				onClick: () -> {
					app.activeTab = Preview;
				},
					variant: ButtonVariant.Secondary,
					selected: app.activeTab == Preview)));
		}

		final tabBar = Row(tabItems, tabBarStyle);

		final bodyView:View = switch app.activeTab {
			// Not scrolled: the preview fills exactly this body.
			case Preview: buildPreviewPanel(app, palette);
			case Output: buildOutputBody(app, palette);
			case Docs: buildDocsBody(app, palette);
			case Ir: buildIrBody(app, palette);
			case Refs: PlaygroundNavigation.buildReferencesBody(palette,
				app.nav.referencesSymbol,
				app.nav.referencesLoading,
				app.nav.references,
				() -> app.requestReferences(),
				idx -> app.jumpToReference(idx));
		};

		return Column([
			Keyed("panel-tabs", tabBar),
			Keyed("panel-div", Divider()),
			Keyed("panel-body", app.activeTab == Preview ? bodyView : ScrollView(bodyView,
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true)),
			Keyed("problems-div", Divider()),
			Keyed("problems-tray", buildProblemsTray(app, palette))
		], panelStyle);
	}

	/** The preview's controls over the program's frame: drawn here, or by the page's frame over this area. */
	function buildPreviewPanel(app:PlaygroundState, palette:CodePalette):View {
		final header = Row([
			Keyed("pv-status", Text(app.previewStatus,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("pv-restart", Button("Restart",
				onClick: () -> app.restartPreview(),
				variant: ButtonVariant.Secondary)),
			Keyed("pv-close", Button("Close",
				onClick: () -> app.closePreview(),
				variant: ButtonVariant.Secondary))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0,
			padding = Insets(10.0, 4.0, 10.0, 4.0),
			background = palette.gutterBg
		});
		final content:Array<Keyed> = app.previewInCanvas && app.previewFrame != null
			? [Keyed("pv-frame", PreviewSurface(app))]
			: [];
		final stage = ResolvedTracker(Column(content, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.editorBg
		}), rect -> app.setPreviewRect(rect));
		return Column([
			Keyed("pv-header", header),
			Keyed("pv-div", Divider()),
			Keyed("pv-stage", stage)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
	}

	function buildEmbedBottomPanel(app:PlaygroundState, palette:CodePalette):View {
		final errs = app.errorCount();
		final warns = app.warningCount();
		final statusText = errs > 0
			? (errs == 1 ? "1 error" : '$errs errors')
			: (warns > 0 ? '$warns warn' : app.runStatus);
		final statusColor = errs > 0
			? palette.errorColor
			: (warns > 0 ? palette.warningColor : palette.muted);
		final chevron = app.outputCollapsed ? "▸" : "▾";
		final header = ClickableRow(Row([
			Keyed("em-out-lbl", Text("Output", null, palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("em-out-status", Text(statusText,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				statusColor,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))),
			Keyed("em-out-toggle", Text(chevron, null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(30.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(10.0, 0.0, 10.0, 0.0),
			background = palette.toolbarBg
		}), () -> app.toggleEmbedOutput(), CursorShape.Hand);

		if (app.outputCollapsed)
			return header;

		final body:View = switch app.activeTab {
			case Refs: PlaygroundNavigation.buildReferencesBody(palette,
				app.nav.referencesSymbol,
				app.nav.referencesLoading,
				app.nav.references,
				() -> app.requestReferences(),
				idx -> app.jumpToReference(idx));
			default: buildOutputBody(app, palette);
		};
		return Column([
			Keyed("em-hdr", header),
			Keyed("em-div", Divider()),
			Keyed("em-body", ScrollView(body,
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.gutterBg
		});
	}

	function buildProblemsTray(app:PlaygroundState, palette:CodePalette):View {
		final problems = app.allProblems();
		final errs = app.errorCount();
		final warns = app.warningCount();
		final expanded = app.problemsExpanded();

		final countLabel = if (problems.length == 0) {
			"0 issues";
		} else if (errs > 0 && warns > 0) {
			'$errs err · $warns warn';
		} else if (errs > 0) {
			errs == 1 ? "1 error" : '$errs errors';
		} else {
			warns == 1 ? "1 warning" : '$warns warnings';
		};
		final badgeColor = errs > 0 ? palette.errorColor : (warns > 0 ? palette.warningColor : palette.successColor);
		final chevron = expanded ? "▾" : "▸";

		final header = ClickableRow(Row([
			Keyed("prob-title", Text("Problems", null, palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("prob-count", Text(countLabel, null, badgeColor,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))),
			Keyed("prob-spacer", Spacer()),
			Keyed("prob-toggle", Text(chevron, null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(10.0, 6.0, 10.0, 6.0),
			background = palette.toolbarBg
		}), () -> app.toggleProblemsTray());

		if (!expanded)
			return header;

		final trayHeight = problems.length == 0 ? 48.0
			: (problems.length == 1 ? 94.0 : (problems.length == 2 ? 164.0 : 216.0));
		return Column([
			Keyed("prob-hdr", header),
			Keyed("prob-hdr-div", Divider()),
			Keyed("prob-scroll", ScrollView(buildProblemsBody(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(trayHeight)},
				ScrollAxis.Vertical,
				controller: app.problemsScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			background = palette.gutterBg
		});
	}

	function buildOutputBody(app:PlaygroundState, palette:CodePalette):View {
		final rows:Array<Keyed> = [
			Keyed("out-hdr", Row([
				Keyed("out-title", Text("Console", null, palette.muted,
					TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
				Keyed("out-hdr-spacer", Spacer()),
				Keyed("out-clear", Button("Clear",
					onClick: () -> app.clearOutput(),
					variant: ButtonVariant.Secondary))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				padding = Insets(0.0, 0.0, 0.0, 6.0)
			}))
		];
		for (i in 0...app.outputLines.length) {
			final entry = app.outputLines[i];
			final color = switch entry.kind {
				case Stdout: palette.text;
				case Stderr: palette.errorColor;
				case System: palette.muted;
			};
			rows.push(Keyed('out-$i', Text(entry.text,
				LayoutStyle {width = LayoutAxis.grow()},
				color,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(13.0),
				wrap: TextWrap.WordCharacter))));
		}
		return Column(rows, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 12.0),
			childGap = 4.0
		});
	}

	function buildProblemsBody(app:PlaygroundState, palette:CodePalette):View {
		final problems = app.allProblems();
		if (problems.length == 0) {
			return Column([
				Keyed("no-problems", Text("No problems detected across workspace.",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.successColor,
					TextStyleOverride(fontSize: Length.px(13.0))))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 10.0, 12.0, 12.0)
			});
		}
		final rows:Array<Keyed> = [];
		for (i in 0...problems.length) {
			final p = problems[i];
			final d = p.diagnostic;
			final sevColor = d.severity == Error ? palette.errorColor : palette.warningColor;
			final prefix = d.severity == Error ? "ERROR" : "WARN";
			final header = '$prefix ${d.code}  (${p.path}:${d.line + 1}:${d.column + 1})';
			final cardStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(10.0, 8.0, 10.0, 8.0),
				childGap = 3.0,
				background = palette.editorBg,
				radius = CornerRadii.all(5.0)
			};
			final targetFile = p.fileIndex;
			final targetOffset = d.start;
			final targetEnd = d.end;
			final headerRow = Row([
				Keyed("hdr", Text(header, LayoutStyle {width = LayoutAxis.grow()}, sevColor,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0)))),
				Keyed("fix", Button("Fix",
					onClick: () -> app.requestQuickFixForProblem(targetFile, targetOffset, targetEnd),
					variant: ButtonVariant.Secondary))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 6.0
			});
			final card = Column([
				Keyed("hdr-row", headerRow),
				Keyed("msg", Text(d.message, LayoutStyle {width = LayoutAxis.grow()}, palette.text,
					TextStyleOverride(fontSize: Length.px(13.0), wrap: TextWrap.WordCharacter)))
			], cardStyle);
			rows.push(Keyed('prob-$i', ClickableRow(card, () -> app.jumpToProblem(targetFile, targetOffset))));
		}
		return Column(rows, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 10.0, 10.0, 12.0),
			childGap = 8.0
		});
	}

	function buildDocsBody(app:PlaygroundState, palette:CodePalette):View {
		if (app.cursorDocs.isEmpty()) {
			return Column([
				Keyed("docs-empty-title", Text("Cursor Documentation",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.text,
					TextStyleOverride(fontSize: Length.px(13.5)))),
				Keyed("docs-empty-hint",
					Text("Move the cursor onto any Haxeon type, method, field, or variable to inspect its signature and documentation live.",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.muted,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.WordCharacter)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 12.0, 12.0, 12.0),
				childGap = 6.0
			});
		}

		final title = !app.cursorDocsSymbol.isEmpty() ? app.cursorDocsSymbol : "Symbol Info";
		return Column([
			Keyed("docs-sym", Text(title,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.accent,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(13.5)))),
			Keyed("docs-card", Column([
				Keyed("docs-content", Text(app.cursorDocs,
					LayoutStyle {width = LayoutAxis.grow()},
					palette.text,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.5),
					wrap: TextWrap.WordCharacter)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(10.0, 10.0, 10.0, 10.0),
				background = palette.editorBg,
				radius = CornerRadii.all(6.0)
			}))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 12.0),
			childGap = 8.0
		});
	}

	function buildIrBody(app:PlaygroundState, palette:CodePalette):View {
		if (app.irText.isEmpty()) {
			final msg = app.irLoading
				? "Compiling workspace to inspect Haxeon's optimized SSA IR…"
				: "Click Run (or open IR) to inspect Haxeon's optimized SSA IR for your types and functions.";
			return Column([
				Keyed("ir-empty",
					Text(msg,
					LayoutStyle {width = LayoutAxis.grow()},
					palette.muted,
					TextStyleOverride(fontSize: Length.px(13.0), wrap: TextWrap.WordCharacter)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 12.0, 12.0, 12.0)
			});
		}
		return Column([
			Keyed("ir-code", Text(app.irText,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.text,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
				wrap: TextWrap.WordCharacter)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 14.0)
		});
	}

	function buildOptionsPopover(app:PlaygroundState, palette:CodePalette):View {
		final labelStyle = TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None);
		final nsRow = Row([
			Keyed("ns-strict", Button("Strict",
				onClick: () -> app.setNullSafety("strict"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "strict")),
			Keyed("ns-warn", Button("Warn",
				onClick: () -> app.setNullSafety("warn"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "warn")),
			Keyed("ns-off", Button("Off",
				onClick: () -> app.setNullSafety("off"),
				variant: ButtonVariant.Secondary,
				selected: app.nullSafety == "off"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		});

		final warnRow = Row([
			Keyed("werror-off", Button("Allow Warnings",
				onClick: () -> app.setWarningsAsErrors(false),
				variant: ButtonVariant.Secondary,
				selected: !app.warningsAsErrors)),
			Keyed("werror-on", Button("-W error",
				onClick: () -> app.setWarningsAsErrors(true),
				variant: ButtonVariant.Secondary,
				selected: app.warningsAsErrors))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		});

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
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		});

		final themeRow = Row([
			Keyed("th-dark", Button("Dark",
				onClick: () -> app.setTheme(false),
				variant: ButtonVariant.Secondary,
				selected: !app.lightTheme)),
			Keyed("th-light", Button("Light",
				onClick: () -> app.setTheme(true),
				variant: ButtonVariant.Secondary,
				selected: app.lightTheme))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		});

		final inlayRow = Row([
			Keyed("inlay-off", Button("Off",
				onClick: () -> app.setInlayHintsEnabled(false),
				variant: ButtonVariant.Secondary,
				selected: !app.inlayHintsEnabled)),
			Keyed("inlay-on", Button("On",
				onClick: () -> app.setInlayHintsEnabled(true),
				variant: ButtonVariant.Secondary,
				selected: app.inlayHintsEnabled))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childGap = 6.0
		});

		return Column([
			Keyed("opt-ns-lbl", Text("Null Safety", null, palette.muted, labelStyle)),
			Keyed("opt-ns-row", nsRow),
			Keyed("opt-we-lbl", Text("Compiler Warnings", null, palette.muted, labelStyle)),
			Keyed("opt-we-row", warnRow),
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
		final lc = app.cursorLineColumn();
		final errs = app.errorCount();
		final warns = app.warningCount();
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

		final activeFile = app.activeFile();
		final fileLabel = activeFile.shortStatusName();
		final diagLabel = errs == 0 && warns == 0 ? "0 errors"
			: (warns > 0 ? '$errs err · $warns warn' : '$errs err');
		final toast = app.toastText;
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

/** Reports a child's resolved viewport rect: popups anchor to it, and the page places the preview frame by it. */
private class ResolvedTracker implements View {
	final child:View;
	final onRect:Rect->Void;

	public function new(child:View, @:escaping onRect:Rect->Void) {
		this.child = child;
		this.onRect = onRect;
	}

	public function build(context:BuildContext):ViewRoot {
		final mod = RootModifier();
		mod.onResolved(item -> onRect(item.viewportBounds()));
		return context.build(child, mod);
	}
}

/** Dismisses transient hover popups when the pointer leaves the editor surface. */
private class PointerLeaveHandler implements View {
	final child:View;
	final onLeave:Void->Void;
	final cursor:Null<CursorShape>;

	public function new(child:View, @:escaping onLeave:Void->Void, ?cursor:CursorShape) {
		this.child = child;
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

function isCtrlOrSuperKey(key:UiKey):Bool {
	return key == UiKey.LeftControl || key == UiKey.RightControl || key == UiKey.LeftSuper || key == UiKey.RightSuper;
}
