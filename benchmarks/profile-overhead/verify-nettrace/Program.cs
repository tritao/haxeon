// Counts what a .nettrace capture holds, for run.py to check: CPU stack samples and allocation ticks.
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Parsers;

var samples = 0L;
var allocations = 0L;
using var source = new EventPipeEventSource(args[0]);
source.Clr.GCAllocationTick += _ => allocations++;
source.Dynamic.All += e =>
{
    if (e.ProviderName == "Microsoft-DotNETCore-SampleProfiler")
        samples++;
};
source.Process();
Console.WriteLine($"{{\"samples\":{samples},\"alloc_samples\":{allocations}}}");
