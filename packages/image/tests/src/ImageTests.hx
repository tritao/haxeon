import haxeon.image.ImageLimits;
import haxeon.image.ImageTypes.ImageFormat;
import haxeon.image.ImageTypes.PixelFormat;
import haxeon.image.ImageTypes.ResizeFilter;
import haxeon.image.Images;
import haxeon.platform.NativeKitError;
import std.Int64;
import std.bytes.Bytes;
import std.fs.Files;
import std.process.Environment;
import std.random.Random;
import std.test.Expect;

function makeRgbaPattern(width:Int, height:Int):Bytes {
	var pixels = Bytes.alloc(width * height * 4);
	for (y in 0...height) {
		for (x in 0...width) {
			var at = (y * width + x) * 4;
			pixels.set(at + 0, width > 1 ? ((x * 255) / (width - 1)).toInt() : 0);
			pixels.set(at + 1, height > 1 ? ((y * 255) / (height - 1)).toInt() : 0);
			pixels.set(at + 2, (x + y) & 0xff);
			pixels.set(at + 3, ((x ^ y) & 1) != 0 ? 255 : 180);
		}
	}
	return pixels;
}

@:test function pngProbeAndRoundTrip():Void {
	var width = 16;
	var height = 12;
	var original = makeRgbaPattern(width, height);
	var png = Images.encodePng(original, width, height, PixelFormat.Rgba8).unwrap();

	var info = Images.probeBytes(png).unwrap();
	Expect.equal(info.format, ImageFormat.Png);
	Expect.equal(info.width, width);
	Expect.equal(info.height, height);
	Expect.equal(info.channels, 4);

	var decoded = Images.decodeBytes(png, PixelFormat.Rgba8).unwrap();
	Expect.equal(decoded.width, width);
	Expect.equal(decoded.height, height);
	Expect.equal(decoded.sourceFormat, ImageFormat.Png);
	Expect.equal(decoded.pixels.length, original.length);
	Expect.equal(decoded.pixels.compare(original), 0);

	var rgb = Images.decodeBytes(png, PixelFormat.Rgb8).unwrap();
	Expect.equal(rgb.pixels.length, width * height * 3);
	Expect.equal(rgb.pixels.get(0), original.get(0));
	Expect.equal(rgb.pixels.get(1), original.get(1));
	Expect.equal(rgb.pixels.get(2), original.get(2));
}

@:test function jpegRoundTrip():Void {
	var width = 16;
	var height = 16;
	var solid = Bytes.alloc(width * height * 3);
	var i = 0;
	while (i < solid.length) {
		solid.set(i + 0, 200);
		solid.set(i + 1, 100);
		solid.set(i + 2, 50);
		i += 3;
	}
	var jpeg = Images.encodeJpeg(solid, width, height, PixelFormat.Rgb8, 95).unwrap();
	var info = Images.probeBytes(jpeg).unwrap();
	Expect.equal(info.format, ImageFormat.Jpeg);
	Expect.equal(info.width, width);
	Expect.equal(info.height, height);

	var decoded = Images.decodeBytes(jpeg, PixelFormat.Rgb8).unwrap();
	Expect.that(decoded.pixels.get(0) >= 190 && decoded.pixels.get(0) <= 210);
	Expect.that(decoded.pixels.get(1) >= 90 && decoded.pixels.get(1) <= 110);
	Expect.that(decoded.pixels.get(2) >= 40 && decoded.pixels.get(2) <= 60);
}

@:test function limitsAndInvalidData():Void {
	var original = makeRgbaPattern(32, 24);
	var png = Images.encodePng(original, 32, 24).unwrap();

	var tooWide = Images.probeBytes(png, ImageLimits(0, 16, 0, null));
	Expect.that(switch tooWide {
		case Err(NativeKitError.TooLarge): true;
		case _: false;
	});

	var tooManyPixels = Images.decodeBytes(png, PixelFormat.Rgba8, ImageLimits(0, 0, 0, Int64.ofInt(100)));
	Expect.that(switch tooManyPixels {
		case Err(NativeKitError.TooLarge): true;
		case _: false;
	});

	var garbage = Bytes.ofString("not an image at all");
	var invalid = Images.probeBytes(garbage);
	Expect.that(switch invalid {
		case Err(NativeKitError.InvalidData(_)): true;
		case _: false;
	});
}

@:test function resizeAndThumbnail():Void {
	var original = makeRgbaPattern(40, 20);
	var png = Images.encodePng(original, 40, 20).unwrap();

	var thumb = Images.thumbnailBytes(png, 16, 16, PixelFormat.Rgba8, ResizeFilter.Mitchell).unwrap();
	Expect.equal(thumb.width, 16);
	Expect.equal(thumb.height, 8);
	Expect.equal(thumb.pixels.length, 16 * 8 * 4);

	var noUpscale = Images.thumbnailBytes(png, 100, 100).unwrap();
	Expect.equal(noUpscale.width, 40);
	Expect.equal(noUpscale.height, 20);

	var resized = noUpscale.resize(10, 5, ResizeFilter.Box).unwrap();
	Expect.equal(resized.width, 10);
	Expect.equal(resized.height, 5);
	Expect.equal(resized.pixels.length, 10 * 5 * 4);
}

@:test function fileProbeAndDecode():Void {
	var original = makeRgbaPattern(8, 6);
	var png = Images.encodePng(original, 8, 6).unwrap();
	var path = Environment.temporaryDirectory().join("haxeon-image-test-" + Environment.id() + "-"
		+ Random.fromEntropy().int(1000000) + ".png").toString();
	Files.write(path, png).unwrap();
	try {
		var info = Images.probeFile(path).unwrap();
		Expect.equal(info.format, ImageFormat.Png);
		Expect.equal(info.width, 8);
		Expect.equal(info.height, 6);

		var decoded = Images.decodeFile(path, PixelFormat.Rgba8).unwrap();
		Expect.equal(decoded.pixels.compare(original), 0);
	} catch (error:Exception) {
		_ = Files.remove(path);
		throw error;
	}
	_ = Files.remove(path);

	var missing = Images.probeFile(path);
	Expect.that(switch missing {
		case Err(NativeKitError.NotFound): true;
		case _: false;
	});
}
