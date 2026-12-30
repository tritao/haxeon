using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

/** Numeric records need only owned byte storage, including inside pointer-bearing parents. */
class HxiNumericStorageMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.addFfiInterface("numeric-storage.hxi",
			'
interface NumericStorage @target("x86_64-linux-gnu") @library("unused_numeric_storage") {
 struct Point { x: i32; y: i32; }
 type PointAlias = Point;
 struct PointList {
  values: ptr<const<PointAlias>> @borrowed @length_field("count");
  count: u32;
 }
 struct Sized { struct_size: u32 @struct_size; x: i32; }
 struct Batch { points: array<PointAlias,2>; }
 struct Mixed {
  point: PointAlias;
  points: array<PointAlias,2>;
  data: ptr<const<u8>> @borrowed @length_field("size");
  size: u32;
 }
}');
		var programSource =
			'
import NumericStorage;
import std.bytes.Bytes;
extern class CopyNative {
 @:hlNative("haxeon_runtime", "structCopy")
 static function copy(destination:Bytes, offset:Int, source:Bytes, length:Int):Void;
 @:hlNative("haxeon_runtime", "structCopyPointer")
 static function copyPointer(source:Bytes, pointerOffset:Int, lengthOffset:Int, lengthBytes:Int):Bytes;
 @:hlNative("haxeon_runtime", "structGetRoots")
 static function roots(source:Bytes):Array<Bytes>;
}
function point(x:Int, y:Int):Point { var p = new Point(); p.set_x(x); p.set_y(y); return p; }
function packedList():PointList {
 var packed = new PointBuffer(2);
 packed.set_x(0,20); packed.set_y(0,22);
 packed.set(1,point(7,9));
 var independent = packed.copy(0);
 independent.set_x(999);
 var holder = new PointList();
 holder.set_values_packed(packed);
 return holder;
}
function mixed():Mixed {
 var m = new Mixed();
 var p = point(20,22);
 m.set_point(p);
 m.set_points(0,p);
 m.set_points(1,point(7,9));
 m.set_data_bytes(Bytes.ofString("retained"));
 p.set_x(999);
 return m;
}
function main():Int {
 var overlap = Bytes.ofString("abcdefgh");
 CopyNative.copy(overlap,2,overlap,6);
 if (overlap.toString() != "ababcdef") return 8;
 var tail = Bytes.view(overlap,2,6);
 CopyNative.copy(overlap,0,tail,6);
 if (overlap.toString() != "abcdefef") return 9;
 var empty = Bytes.alloc(0);
 CopyNative.copy(empty,0,empty,0);
 var copyBounds = 0;
 try CopyNative.copy(overlap,3,tail,6) catch (error:Dynamic) copyBounds++;
 try CopyNative.copy(overlap,0,tail,7) catch (error:Dynamic) copyBounds++;
 if (copyBounds != 2) return 10;
 var copySource = Bytes.ofString("12345678");
 var allocatedBefore = std.memory.Collector.allocatedBytes();
 for (i in 0...10000) CopyNative.copy(overlap,0,copySource,8);
 if (std.memory.Collector.allocatedBytes() - allocatedBefore > 1024) return 11;
 if (overlap.toString() != "12345678") return 12;
 var numericBuffer = new PointBuffer(2);
 numericBuffer.set_x(0,20); numericBuffer.set_y(0,22);
 numericBuffer.set(1,point(7,9));
 var packedBounds = 0;
 try numericBuffer.set_x(-1,1) catch (error:Dynamic) packedBounds++;
 try numericBuffer.set_y(2,1) catch (error:Dynamic) packedBounds++;
 try numericBuffer.copy(2) catch (error:Dynamic) packedBounds++;
 try new PointBuffer(-1) catch (error:Dynamic) packedBounds++;
 try new PointBuffer(33554433) catch (error:Dynamic) packedBounds++;
 if (packedBounds != 5) return 13;
 var zeroBuffer = new PointBuffer(0);
 var emptyHolder = new PointList(); emptyHolder.set_values_packed(zeroBuffer);
 if (emptyHolder.get_count() != 0) return 14;
 var sizedBuffer = new SizedBuffer(2);
 if (sizedBuffer.copy(0).get_struct_size() != 8 || sizedBuffer.copy(1).get_struct_size() != 8) return 15;
 var retainedList = packedList();
 var zero = new Point();
 if (zero.get_x() != 0 || zero.get_y() != 0) return 1;
 var source = point(20,22);
 var batch = new Batch();
 batch.set_points(0,source);
 batch.set_points(1,point(7,9));
 var packed:Bytes = Point.arrayOf([source,point(7,9)]);
 var attached = Point.__hxi_attach(packed);
 var retained = mixed();
 source.set_x(999);
 var extracted = batch.get_points(0);
 extracted.set_x(555);
 for (round in 0...4) {
  for (i in 0...10000) { var garbage = [i,i+1]; if (garbage.length != 2) return 2; }
  std.memory.Collector.collectFully();
  if (batch.get_points(0).get_x() != 20 || batch.get_points(1).get_y() != 9) return 3;
  if (attached.get_x() != 20 || attached.get_y() != 22 || packed.getInt32(8) != 7) return 4;
  if (retained.get_point().get_x() != 20 || retained.get_points(1).get_y() != 9) return 5;
  if (retained.get_data_bytes().toString() != "retained") return 6;
  // Verify both the native pointer and the full retained storage after collection.
  var retainedPacked = CopyNative.copyPointer(cast retainedList,0,8,4);
  var retainedStorage = CopyNative.roots(cast retainedList)[1];
  if (retainedList.get_count() != 2 || retainedPacked.get(0) != 20
   || retainedStorage.getInt32(0) != 20 || retainedStorage.getInt32(12) != 9) return 16;
 }
 var bounds = 0;
 try batch.get_points(-1) catch (error:Dynamic) bounds++;
 try batch.set_points(2,source) catch (error:Dynamic) bounds++;
 if (bounds != 2) return 7;
 return 42;
}';
		compiler.update("Main.hx", programSource);
		var result = compiler.compile("Main");
		for (object in result.ir.objects)
			if (object.name.endsWith("PointBuffer") || object.name.endsWith("BatchBuffer"))
				throw "Typed buffers must not introduce per-record runtime object types";
		for (fn in result.ir.functions)
			if (fn.name.contains("BatchBuffer."))
				throw "Unused buffer helpers must not reach the final program";
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
		// A later compile can demand a previously unused buffer and its methods.
		var replacement = Environment.arguments().indexOf("--replace-program") >= 0;
		// The replacement adds a static variable, which a running module cannot take, so it reloads: added methods alone
		// would patch.
		compiler.update("Main.hx", replacement
			? 'import NumericStorage;
class Expected { public static var x:Int = 42; }
function main():Int {
 var point = new Point(); point.set_x(Expected.x);
 var batch = new Batch(); batch.set_points(0,point);
 var buffer = new BatchBuffer(1); buffer.set(0,batch);
 return buffer.copy(0).get_points(0).get_x();
}'
			: programSource.replace(" if (bounds != 2) return 7;",
			'
 if (bounds != 2) return 7;
 var batchBuffer = new BatchBuffer(1); batchBuffer.set(0,batch);
 if (batchBuffer.copy(0).get_points(0).get_x() != 20) return 17;
'));
		var incremental = compiler.compile("Main");
		if (replacement
			&& (!incremental.requiresReload || incremental.artifact.hashLink().module.natives.length
			>= result.artifact.hashLink().module.natives.length))
			throw "Program replacement must exercise a reload with fewer runtime imports (reasons: "
				+ incremental.reloadReasons.join(", ") + ")";
		if (!incremental.ir.functions.exists(fn -> fn.name.contains("BatchBuffer.")))
			throw "A previously unused buffer must become available on demand";
		// Reloads can remove runtime imports, moving every user-function slot.
		// Check the method tables as well as executing the replacement artifact.
		var functionSlots = [for (fn in incremental.artifact.hashLink().module.functions) fn.functionIndex => true];
		for (type in incremental.artifact.hashLink().module.types)
			switch type {
				case Object(_, _, _, _, methods, _, _, _), Structure(_, _, _, methods, _, _):
					for (method in methods)
						if (!functionSlots.exists(method.functionIndex))
							throw "Reload retained a stale object method slot";
				default:
			}
		HostFiles.writeBytes(Environment.arguments()[0] + ".incremental.hl",
			incremental.artifact.hashLink().hashLinkBytes().toBytes());
		if (replacement)
			HostFiles.writeBytes(Environment.arguments()[0], incremental.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
