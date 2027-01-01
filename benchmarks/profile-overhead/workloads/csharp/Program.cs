// The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language.
using System.Diagnostics;
using System.Globalization;

var rounds = int.Parse(args[0]);
var depth = int.Parse(args[1]);
var operations = int.Parse(args[2]);
var keys = int.Parse(args[3]);
var retainedDepth = int.Parse(args[4]);
var started = Stopwatch.StartNew();
var workload = new Workload();
var table = new Dictionary<int, int>();
var checksum = 0;
// Alive until the program exits, so a heap profile of live objects has something to show.
Workload.Retained = workload.Build(retainedDepth);
for (var round = 0; round < rounds; round++)
{
    checksum = (checksum * 31 + Workload.Total(workload.Build(depth))) % 1000003;
    workload.Update(table, operations, keys);
    checksum = workload.Lookup(table, operations, keys, checksum);
}
Console.WriteLine($"checksum={(checksum + Workload.Total(Workload.Retained)) % 1000003}");
Console.WriteLine($"work_ms={started.Elapsed.TotalMilliseconds.ToString(CultureInfo.InvariantCulture)}");

sealed class Node(int value, Node? left, Node? right)
{
    public readonly int Value = value;
    public readonly Node? Left = left;
    public readonly Node? Right = right;
}

sealed class Workload
{
    public static Node Retained = null!;
    private int state = 1;

    private int Next()
    {
        state = (state * 75 + 74) % 65537;
        return state;
    }

    public Node Build(int depth)
    {
        var value = Next();
        return depth == 0 ? new Node(value, null, null) : new Node(value, Build(depth - 1), Build(depth - 1));
    }

    public static int Total(Node node)
    {
        var sum = node.Value;
        if (node.Left is { } left && node.Right is { } right)
            sum = (sum + Total(left) + Total(right)) % 1000003;
        return sum;
    }

    public void Update(Dictionary<int, int> table, int count, int keys)
    {
        for (var i = 0; i < count; i++)
        {
            var key = Next() % keys;
            table[key] = table.GetValueOrDefault(key) + 1;
        }
    }

    public int Lookup(Dictionary<int, int> table, int count, int keys, int start)
    {
        var checksum = start;
        for (var i = 0; i < count; i++)
            checksum = (checksum + table.GetValueOrDefault(Next() % keys)) % 1000003;
        return checksum;
    }
}
