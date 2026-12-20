package pages;

import UiExplorer;
import components.ShowcaseKit;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.AnimationController.SpringController;
import haxeon.ui.core.View;
import haxeon.ui.gestures.GestureRecognizer;
import haxeon.ui.widgets.GestureDetector;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.text.Text;

/** Gesture arbitration and Haxe-owned tween/spring motion demonstrations. */
class GesturesPage {
	static inline final DEFAULT_CARD_X:Float = 18.0;
	static inline final DEFAULT_CARD_Y:Float = 18.0;
	static inline final CARD_WIDTH:Float = 230.0;
	static inline final DIVIDER_EXTENT:Float = 8.0;
	static inline final STAGE_HORIZONTAL_INSET:Float = 76.0;

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		var gestures = explorer.state.gestures;
		explorer.pageHeading(items, "Gestures & Motion",
			"Haxeon recognizers arbitrate taps, holds and drags; frame-ticked tween and spring controllers animate ordinary UI state.");
		var stageStyle = explorer.panelStyle();
		stageStyle.height = LayoutAxis.fixed(174.0);
		var cardStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(48.0)};
		var buttonStyle = ShowcaseKit.buttonStyle(explorer);
		buttonStyle.width = LayoutAxis.grow();
		buttonStyle.height = LayoutAxis.fixed(48.0);
		var gestureCard = ShowcaseKit.button(explorer, "Touch, hold, or drag me", "gesture-card-button", () -> {
			gestures.message = "Button activation routed through the child view.";
		}, false, true, null, buttonStyle);
		var detector = GestureDetector(gestureCard, [GestureRecognizer.tap(_ -> {
			gestures.tapCount++;
			gestures.message = "Tap recognized.";
		}),
			GestureRecognizer.doubleTap(_ -> {
			gestures.doubleTapCount++;
			gestures.message = "Double tap recognized on the same target.";
		}),
			GestureRecognizer.longPress(_ -> {
			gestures.longPressCount++;
			gestures.message = "Long press recognized after a stationary hold.";
		}),
			GestureRecognizer.drag(8.0, _ -> {
			gestures.dragCount++;
			gestures.dragOriginX = gestures.dragCardX;
			gestures.dragOriginY = gestures.dragCardY;
			gestures.message = "Drag won the gesture arena.";
		}, event -> {
			var sidebar = explorer.state.catalogWidth > 0.0
				? explorer.state.catalogWidth
				: (explorer.width < 760.0 ? 176.0 : 212.0);
			var inspectorWidth = explorer.state.inspector.open && explorer.width >= 880.0
				? explorer.state.inspector.width + DIVIDER_EXTENT
				: 0.0;
			var stageWidth = explorer.width - sidebar - DIVIDER_EXTENT - inspectorWidth - STAGE_HORIZONTAL_INSET;
			var maxX = (stageWidth - CARD_WIDTH - 8.0).max(8.0);
			gestures.dragCardX = (gestures.dragOriginX + event.deltaX).clamp(8.0, maxX);
			gestures.dragCardY = (gestures.dragOriginY + event.deltaY).clamp(8.0, 96.0);
		}, _ -> {
			gestures.message = "Drag ended.";
		})], cardStyle);

		items.push(explorer.keyed("gesture-playground",
			explorer.panel("gesture-playground-card", [explorer.keyed("heading", explorer.heading("Gesture arena")),
			explorer.keyed("copy",
			explorer.caption("Tap and double-tap the card, hold for a long press, or move past the drag threshold. A recognized drag cancels tap delivery.")),
			explorer.keyed("stage", Stack([
				StackChild("draggable-card", detector, gestures.dragCardX, gestures.dragCardY, 1,
					LayoutAxis.fixed(CARD_WIDTH), LayoutAxis.fixed(48.0))
			], stageStyle)),
			explorer.keyed("gesture-actions",
			Row([explorer.keyed("reset-position", explorer.button("Reset position", "gesture-reset-position", () -> {
				gestures.dragCardX = DEFAULT_CARD_X;
				gestures.dragCardY = DEFAULT_CARD_Y;
				gestures.dragOriginX = DEFAULT_CARD_X;
				gestures.dragOriginY = DEFAULT_CARD_Y;
				gestures.message = "Card position reset.";
			})),
				explorer.keyed("gesture-status",
				explorer.text(gestures.message, explorer.context.buildContext.theme.tokens.success))],
				explorer.rowStyle(12.0))),
				explorer.keyed("gesture-counts",
				explorer.caption('Tap ${gestures.tapCount}  ·  Double tap ${gestures.doubleTapCount}  ·  Long press ${gestures.longPressCount}  ·  Drag ${gestures.dragCount}'))])));

		var motionStyle = explorer.panelStyle();
		motionStyle.height = LayoutAxis.fixed(132.0);
		var tweenX = 8.0 + gestures.tweenValue * 150.0;
		var springX = 8.0 + gestures.springValue * 150.0;
		var presetSummary = springPresetSummary(gestures.springPreset);

		items.push(explorer.keyed("motion-playground", explorer.panel("motion-playground-card",
			[explorer.keyed("heading", explorer.heading("Animated properties")),
			explorer.keyed("copy",
			explorer.caption("These cards move by rebuilding positioned layout from Haxeon-owned tween and spring values.")),
			explorer.keyed("stage", Stack([
				StackChild("tween-marker", motionMarker("Tween", UiExplorer.color(0.20, 0.52, 0.82)), tweenX, 12.0, 1),
				StackChild("spring-marker", motionMarker("Spring", UiExplorer.color(0.24, 0.58, 0.48)), springX, 66.0,
					1)
			], motionStyle)),
			explorer.keyed("actions",
			Row([explorer.keyed("tween", explorer.button("Replay tween", "gesture-replay-tween", () -> {
				explorer.tweenController.play(gestures.tweenValue,
					gestures.tweenValue < 0.5 ? 1.0 : 0.0, 0.7);
			})),
				explorer.keyed("spring", explorer.button("Retarget spring", "gesture-retarget-spring", () -> {
			retargetSpring(explorer, gestures.springPreset);
		}))], explorer.rowStyle(10.0))),
			explorer.keyed("spring-presets", Row([explorer.keyed("preset-label", explorer.caption("Spring preset:")),
			explorer.keyed("snappy", explorer.button("Snappy", "spring-preset-snappy", () -> {
			gestures.springPreset = "snappy";
			retargetSpring(explorer, "snappy");
		}, gestures.springPreset == "snappy")),
			explorer.keyed("bouncy", explorer.button("Bouncy", "spring-preset-bouncy", () -> {
			gestures.springPreset = "bouncy";
			retargetSpring(explorer, "bouncy");
		}, gestures.springPreset == "bouncy")),
			explorer.keyed("gentle", explorer.button("Gentle", "spring-preset-gentle", () -> {
			gestures.springPreset = "gentle";
			retargetSpring(explorer, "gentle");
		}, gestures.springPreset == "gentle"))], explorer.rowStyle(8.0))),
			explorer.keyed("motion-values",
			explorer.caption('Tween ${(gestures.tweenValue * 100).toInt()}%  ·  Spring ${(gestures.springValue * 100).toInt()}% ($presetSummary)'))])));
	}

	static function retargetSpring(explorer:UiExplorer, preset:String):Void {
		var gestures = explorer.state.gestures;
		explorer.springController.stop();
		var previous = gestures.activeSpring;
		if (previous != null)
			previous.stop();
		var stiffness = switch preset {
			case "bouncy": 220.0;
			case "gentle": 90.0;
			case _: 320.0;
		};
		var damping = switch preset {
			case "bouncy": 10.0;
			case "gentle": 18.0;
			case _: 28.0;
		};
		var controller = SpringController(gestures.springValue, stiffness, damping, 1.0, 0.001,
			explorer.context.animations, value -> {
				gestures.springValue = value;
			});
		gestures.activeSpring = controller;
		controller.setTarget(gestures.springValue < 0.5 ? 1.0 : 0.18);
	}

	static function springPresetSummary(preset:String):String {
		return switch preset {
			case "bouncy": "Bouncy · k=220, d=10";
			case "gentle": "Gentle · k=90, d=18";
			case _: "Snappy · k=320, d=28";
		};
	}

	static function motionMarker(label:String, background:Color):View {
		var style = LayoutStyle {
			width = LayoutAxis.fixed(112.0),
			height = LayoutAxis.fixed(34.0),
			padding = Insets(9.0, 6.0, 9.0, 6.0),
			background = background
		};
		style.radius = CornerRadii.all(5.0);
		return Padding(Text(label, null, UiExplorer.color(1.0, 1.0, 1.0)), style.padding, style);
	}
}
