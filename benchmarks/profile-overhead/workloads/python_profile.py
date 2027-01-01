"""Runs python.py under cProfile, and with a memory path under tracemalloc too, then writes what each recorded.

    python_profile.py CPU.pstats [MEMORY.tracemalloc] -- ROUNDS DEPTH OPERATIONS KEYS RETAINED_DEPTH
"""
import cProfile
import sys
import tracemalloc
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import python as workload  # noqa: E402

split = sys.argv.index("--")
outputs, arguments = sys.argv[1:split], sys.argv[split + 1:]
memory = outputs[1] if len(outputs) > 1 else None
if memory:
    tracemalloc.start()
profiler = cProfile.Profile()
profiler.enable()
workload.main(arguments)
profiler.disable()
profiler.dump_stats(outputs[0])
if memory:
    # The snapshot holds the blocks still alive; the peak covers what was freed before it.
    current, peak = tracemalloc.get_traced_memory()
    tracemalloc.take_snapshot().dump(memory)
    Path(memory + ".peak").write_text(f"{current} {peak}\n")
