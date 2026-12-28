import NativeKitGpuBenchmark;
import std.time.Instant;

class Benchmark {
	/** Milliseconds since `start`. */
	static function elapsed(start:Instant):Float
		return start.elapsed() * 1000.0;

	static function main():Int {
		var warmup = 0;
		for (_ in 0...10000)
			warmup = NativeKitGpuBenchmark.nkgpu_benchmark_call(warmup);

		var iterations = 1000000;
		var direct = 0;
		var directStart = Instant.now();
		for (_ in 0...iterations)
			direct = NativeKitGpuBenchmark.nkgpu_benchmark_call(direct);
		var directMs = elapsed(directStart);

		var batchStart = Instant.now();
		var batched = NativeKitGpuBenchmark.nkgpu_benchmark_batch(iterations, 0);
		var batchMs = elapsed(batchStart);

		println("iterations=" + iterations);
		println("direct_ms=" + directMs);
		println("direct_ns_per_call=" + (directMs * 1000000.0 / iterations));
		println("batched_native_loop_ms=" + batchMs);
		println("result_match=" + (direct == batched));

		var draws = 10000;
		var commands = std.bytes.Bytes.alloc(draws * 20);
		for (index in 0...draws) {
			var at = index * 20;
			commands.setInt32(at, 7);
			commands.setInt32(at + 4, 20);
			commands.setInt32(at + 8, index);
			commands.setInt32(at + 12, 6);
			commands.setInt32(at + 16, 1);
		}
		var commandDirect = 0;
		var commandDirectStart = Instant.now();
		for (index in 0...draws)
			commandDirect = NativeKitGpuBenchmark.nkgpu_benchmark_call(commandDirect ^ index ^ 6 ^ 1);
		var commandDirectMs = elapsed(commandDirectStart);
		var commandBatchStart = Instant.now();
		var commandBatch = NativeKitGpuBenchmark.nkgpu_benchmark_commands(commands,
			commands.length, 0);
		var commandBatchMs = elapsed(commandBatchStart);
		println("draw_commands=" + draws);
		println("per_draw_ffi_ms=" + commandDirectMs);
		println("packed_command_submit_ms=" + commandBatchMs);
		println("command_result_match=" + (commandDirect == commandBatch));
		return direct == batched && commandDirect == commandBatch ? 42 : 1;
	}
}
