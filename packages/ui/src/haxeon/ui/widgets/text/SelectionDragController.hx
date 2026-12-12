package haxeon.ui.widgets.text;

import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildCallbacks;

/** Keeps selection scrolling while a captured pointer remains near a viewport edge. */
internal class SelectionDragController implements Animation implements Disposable implements BuildCallbacks {
	var scheduler:Null<AnimationScheduler> = null;
	var active:Void->Bool = inactive;
	var geometry:Void->Null<ResolvedLayoutItem> = noGeometry;
	var selectAt:(Float, Float) -> Void = noSelection;
	var scroll:Float->Bool = noScroll;
	var handle:Null<AnimationHandle>;
	var selectionPending:Bool = false;
	var x:Float = 0.0;
	var y:Float = 0.0;

	public function new() {}

	public function configure(scheduler:AnimationScheduler, editor:TextEditorState,
			@:escaping geometry:Void->Null<ResolvedLayoutItem>, @:escaping selectAt:(Float, Float) -> Void,
			@:escaping scroll:Float->Bool):Void {
		configureAdapter(scheduler, () -> !editor.isDisposed() && editor.draggingSelection, geometry,
			selectAt, scroll);
	}

	public function configureAdapter(scheduler:AnimationScheduler, @:escaping active:Void->Bool,
			@:escaping geometry:Void->Null<ResolvedLayoutItem>, @:escaping selectAt:(Float, Float) -> Void,
			@:escaping scroll:Float->Bool):Void {
		this.scheduler = scheduler;
		this.active = active;
		this.geometry = geometry;
		this.selectAt = selectAt;
		this.scroll = scroll;
	}

	public function update(x:Float, y:Float):Void {
		this.x = x;
		this.y = y;
		var s = scheduler;
		if (velocity() == 0.0) stop();
		else if (s != null && (handle == null || !handle.active)) handle = s.track(this);
	}

	function velocity():Float {
		var bounds = geometry();
		if (bounds == null || bounds.clipBounds.height <= 0.0) return 0.0;
		var clip = bounds.clipBounds;
		var margin = (clip.height / 4.0).min(16.0);
		var distance = y < clip.y + margin ? y - clip.y - margin : y > clip.y + clip.height - margin
			? y - clip.y - clip.height + margin : 0.0;
		return (distance * 12.0).clamp(-600.0, 600.0);
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active()) return false;
		var speed = velocity();
		if (speed == 0.0) return false;
		if (deltaSeconds <= 0.0) return true;
		if (!scroll(speed * deltaSeconds.min(0.1))) {
			// Re-hit-test even at the scroll limit: the previous frame may have
			// moved the document underneath a stationary pointer.
			selectAt(x, y);
			return false;
		}
		selectionPending = true;
		return true;
	}

	/** Scroll transforms are authoritative only after layout resolves. */
	public function layoutResolved():Void {
		if (!selectionPending) return;
		selectionPending = false;
		if (active()) selectAt(x, y);
	}

	/** Stops and lets go of the text field's callbacks; the next build configures them again. */
	public function releaseBuild():Void {
		stop();
		active = inactive;
		geometry = noGeometry;
		selectAt = noSelection;
		scroll = noScroll;
	}

	static function inactive():Bool
		return false;

	static function noGeometry():Null<ResolvedLayoutItem>
		return null;

	static function noSelection(_:Float, _:Float):Void {}

	static function noScroll(_:Float):Bool
		return false;

	public function stop():Void {
		selectionPending = false;
		if (handle != null) handle.cancel();
		handle = null;
	}

	public function dispose():Void stop();
}
