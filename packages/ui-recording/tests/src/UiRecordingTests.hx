import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiContext;
import haxeon.ui.recording.ScreencastHud;
import haxeon.ui.recording.UiJourneyHarness;
import haxeon.ui.recording.UiJourneyHarness.JourneyMeta;
import haxeon.ui.recording.VisualRecorder;
import haxeon.ui.recording.VisualRecorder.UiTestDriverTarget;
import haxeon.ui.recording.VisualRecorder.VisualOptions;
import haxeon.ui.testing.UiTestDriver;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.bytes.Bytes;
import std.fs.Files;
import std.json.Json;
import std.json.JsonValue;
import std.process.Environment;
import std.test.Expect;

function countChangedPixels(a:Bytes, b:Bytes, width:Int, height:Int):Int {
	var changed = 0;
	final total = width * height * 4;
	var i = 0;
	while (i < total) {
		if (a.get(i) != b.get(i) || a.get(i + 1) != b.get(i + 1) || a.get(i + 2) != b.get(i + 2)
			|| a.get(i + 3) != b.get(i + 3)) {
			changed++;
		}
		i += 4;
	}
	return changed;
}

function makeTempDir(prefix:String):String {
	final dir = '/tmp/$prefix-${Environment.id()}-${Math.round(Math.random() * 1000000)}';
	Files.createDirectory(dir).unwrap();
	return dir;
}

@:test function screencastHudMeasureAndDraw():Void {
	final empty = ScreencastHud.measure(1.0, "key", "   ");
	Expect.equal(empty.width, 0);
	Expect.equal(empty.height, 0);

	final keySize = ScreencastHud.measure(1.0, "key", "Ctrl+S");
	final typeSize = ScreencastHud.measure(1.0, "type", "Ctrl+S");
	Expect.that(keySize.width > 0 && keySize.height > 0);
	Expect.that(typeSize.width > keySize.width);
	Expect.equal(typeSize.height, keySize.height);

	// Truncation caps rendered width at MAX_TEXT_CHARS.
	final capped = ScreencastHud.measure(1.0, "key", "A".repeat(80));
	final exact40 = ScreencastHud.measure(1.0, "key", "A".repeat(ScreencastHud.MAX_TEXT_CHARS));
	Expect.equal(capped.width, exact40.width);

	// Drawing onto a normal frame modifies pixels inside the bottom pill region.
	final w = 640;
	final h = 360;
	final base = Bytes.alloc(w * h * 4);
	final keyCanvas = Bytes.alloc(w * h * 4);
	final typeCanvas = Bytes.alloc(w * h * 4);
	ScreencastHud.draw(keyCanvas, w, h, 1.0, "key", "Ctrl+S");
	ScreencastHud.draw(typeCanvas, w, h, 1.0, "type", "Hello");
	Expect.that(countChangedPixels(base, keyCanvas, w, h) > 200);
	Expect.that(countChangedPixels(base, typeCanvas, w, h) > 200);
	Expect.that(countChangedPixels(keyCanvas, typeCanvas, w, h) > 50);

	// Empty text and undersized buffers leave pixels untouched.
	final blankCanvas = Bytes.alloc(w * h * 4);
	ScreencastHud.draw(blankCanvas, w, h, 1.0, "key", "");
	Expect.equal(countChangedPixels(base, blankCanvas, w, h), 0);

	final tiny = Bytes.alloc(40 * 40 * 4);
	final tinyRef = Bytes.alloc(40 * 40 * 4);
	ScreencastHud.draw(tiny, 40, 40, 1.0, "key", "Ctrl+S");
	Expect.equal(countChangedPixels(tinyRef, tiny, 40, 40), 0);
}

@:test function journeyHarnessParsesFlagsAndFilters():Void {
	final known = ["alpha", "beta", "gamma"];

	final listed = UiJourneyHarness.parseArgs(["--list-journeys", "--only=alpha,gamma"], known).unwrap();
	Expect.that(listed.listJourneys);
	Expect.equal(listed.wanted.length, 2);
	Expect.equal(listed.wanted[0], "alpha");
	Expect.equal(listed.wanted[1], "gamma");

	final metas:Array<JourneyMeta> = [
		{name: "alpha", domain: "Core", title: "Alpha", tier: "walkthrough", flagship: true},
		{name: "beta", domain: "Core", title: "Beta", tier: "qa"},
		{name: "gamma", domain: "Extra", title: "Gamma", tier: "walkthrough"}
	];
	final filtered = UiJourneyHarness.filterJourneys(metas, listed.wanted);
	Expect.equal(filtered.length, 2);
	Expect.equal(filtered[0].name, "alpha");
	Expect.equal(filtered[1].name, "gamma");

	final full = UiJourneyHarness.parseArgs([
		"--strict",
		"--video",
		"--out=/tmp/rec-out",
		"--dark",
		"--scale=2.0",
		"--fps=24",
		"--pace=0.75",
		"--burn-hud",
		"--only",
		"beta"
	], known).unwrap();
	Expect.that(full.strict);
	Expect.that(full.recordVideo);
	Expect.equal(full.outputDir ?? "", "/tmp/rec-out");
	Expect.that(full.darkTheme);
	Expect.equal(full.pixelScale, 2.0);
	Expect.equal(full.fps, 24);
	Expect.equal(full.pace, 0.75);
	Expect.that(full.burnHud);
	Expect.equal(full.wanted.length, 1);
	Expect.equal(full.wanted[0], "beta");

	// Validation errors are surfaced as Err.
	Expect.that(UiJourneyHarness.parseArgs(["--scale=9.0"], known).isErr());
	Expect.that(UiJourneyHarness.parseArgs(["--fps=2"], known).isErr());
	Expect.that(UiJourneyHarness.parseArgs(["--pace=0.0"], known).isErr());
	Expect.that(UiJourneyHarness.parseArgs(["--only=missing"], known).isErr());
	Expect.that(UiJourneyHarness.parseArgs(["--bogus"], known).isErr());
}

@:test function manifestJsonMatchesSchema():Void {
	final options:VisualOptions = {
		outputDir: "/tmp/example",
		recordVideo: true,
		darkTheme: true,
		pixelScale: 2.0,
		fps: 30,
		pace: 1.0,
		cleanOverlay: false,
		burnHud: false
	};
	final manifest = UiJourneyHarness.manifestJson(options, []);
	final text = Json.print(manifest, "  ");
	final parsed:JsonValue = Json.parse(text).unwrap();
	Expect.that(parsed.field("version")?.asInteger() == 1);
	Expect.equal(parsed.field("theme")?.asText() ?? "", "dark");
	Expect.equal(parsed.field("pixelScale")?.asNumber() ?? -1.0, 2.0);
	Expect.equal(parsed.field("recordVideo")?.asBool() ?? false, true);
	Expect.that(parsed.field("fps")?.asInteger() == 30);
	Expect.equal(parsed.field("pace")?.asNumber() ?? -1.0, 1.0);
	Expect.equal(parsed.field("journeys")?.asList()?.length ?? -1, 0);
}

@:test @:access(haxeon.ui.recording.VisualRecorder) function visualRecorderPauseRestoresStateAndPreventsLeaks():Void {
	final dir = makeTempDir("hx-ui-rec-test");
	defer {
		_ = Files.removeTree(dir);
	}
	final runtime = Runtime.start();
	defer runtime.dispose();
	final fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();

	final recorder = VisualRecorder(fonts, runtime.events, {
		outputDir: dir,
		recordVideo: true,
		darkTheme: false,
		pixelScale: 1.0,
		fps: 30,
		pace: 1.0,
		cleanOverlay: false,
		burnHud: false
	});
	defer recorder.dispose();

	final harness = UiJourneyHarness(recorder);
	final ui = UiContext(null, fonts);
	defer ui.dispose();
	final frame = LayoutFrame(320.0, 200.0);
	final view = Column([
		Keyed("title", Text("Hello")),
		Keyed("save", Button("Save", LayoutStyle {
			width = LayoutAxis.fixed(80.0),
			height = LayoutAxis.fixed(28.0)
		}))
	]);
	final driver = UiTestDriver(ui, frame, fonts, () -> ui.submit(view, frame));
	final target = UiTestDriverTarget(driver);
	driver.settle();

	harness.assertCleanLayout(target, fonts);

	recorder.beginJourney("pauseCheck", "Core", "QA", "Pause Check", "qa", false);
	recorder.pointerX = 123.0;
	recorder.pointerY = 45.0;
	recorder.hasPointer = true;
	recorder.activeHudKind = "key";
	recorder.activeHudText = "Ctrl+K";
	recorder.pendingPreActionCue = true;

	// While paused, cues, HUD/pointer mutations, and input events must not leak or survive restore.
	harness.qaCheck(() -> {
		Expect.that(recorder.isVideoPaused());
		recorder.narrate("should never appear in events.json");
		recorder.onPointerGlide(target, 9.0, 9.0);
		recorder.onClickComplete(target, 9.0, 9.0, "Click Save", 0);
		recorder.onActionComplete(target, "Key: Ctrl+Z", "key");
		recorder.pointerX = 999.0;
		recorder.pointerY = 888.0;
		recorder.hasPointer = false;
		recorder.activeHudKind = "type";
		recorder.activeHudText = "leak";
		recorder.pendingPreActionCue = false;
	});

	Expect.that(!recorder.isVideoPaused());
	Expect.equal(recorder.pointerX, 123.0);
	Expect.equal(recorder.pointerY, 45.0);
	Expect.that(recorder.hasPointer);
	Expect.equal(recorder.activeHudKind ?? "", "key");
	Expect.equal(recorder.activeHudText ?? "", "Ctrl+K");
	Expect.that(recorder.pendingPreActionCue);
	Expect.equal(recorder.currentCues.length, 0);
	Expect.equal(recorder.currentInputs.length, 0);

	// Also verify exception safety of defer restore.
	var caught = false;
	try {
		recorder.withVideoPaused(() -> {
			recorder.pointerX = 1.0;
			recorder.activeHudText = "boom";
			throw Exception("expected");
		});
	} catch (_:Exception) {
		caught = true;
	}
	Expect.that(caught);
	Expect.that(!recorder.isVideoPaused());
	Expect.equal(recorder.pointerX, 123.0);
	Expect.equal(recorder.activeHudText ?? "", "Ctrl+K");

	recorder.endJourney(true, null, 12);
	Expect.that(Files.metadata(dir + "/pauseCheck/inputs.json").isErr());
	Expect.that(Files.metadata(dir + "/pauseCheck/events.json").isErr());
	Expect.that(Files.metadata(dir + "/pauseCheck/journey.json").isOk());
}
