// The benchmark's server on Kestrel. The runner pins the process to one core, which sizes its thread pool too.
using System.Text.Json;
using Microsoft.AspNetCore.Hosting.Server.Features;

var file = args[0];
var builder = WebApplication.CreateSlimBuilder();
builder.Logging.ClearProviders();
builder.WebHost.ConfigureKestrel(options => {
    options.Limits.MaxRequestBodySize = null;
    options.Listen(System.Net.IPAddress.Loopback, 0);
});
var app = builder.Build();

app.MapGet("/plaintext", (HttpContext context) => Text(context, "Hello, World!", "text/plain; charset=utf-8"));
app.MapGet("/json", (HttpContext context) => {
    var body = JsonSerializer.SerializeToUtf8Bytes(new Greeting("Hello, World!",
        context.Request.Query["name"].ToString(), context.Request.Headers["X-Request-Id"].ToString()), Json.Options);
    context.Response.ContentType = "application/json";
    context.Response.ContentLength = body.Length;
    return context.Response.Body.WriteAsync(body).AsTask();
});
app.MapPost("/upload", async (HttpContext context) => {
    var buffer = new byte[65536];
    long size = 0;
    var sum = 0;
    int count;
    while ((count = await context.Request.Body.ReadAsync(buffer)) > 0) {
        size += count;
        for (var index = 0; index < count; index++) sum = (sum + buffer[index]) & 0x7fffffff;
    }
    await Text(context, $"{size}:{sum}", "text/plain; charset=utf-8");
});
app.MapGet("/file", () => Results.File(file, "application/octet-stream", enableRangeProcessing: true));
app.MapGet("/events", async (HttpContext context) => {
    context.Response.ContentType = "text/event-stream";
    context.Response.Headers.CacheControl = "no-cache";
    await context.Response.WriteAsync("data: ready\n\n");
    await context.Response.Body.FlushAsync();
    await Task.Delay(Timeout.Infinite, context.RequestAborted).ContinueWith(_ => { });
});

await app.StartAsync();
var address = app.Services.GetRequiredService<Microsoft.AspNetCore.Hosting.Server.IServer>()
    .Features.Get<IServerAddressesFeature>()!.Addresses.First();
Console.WriteLine($"PORT {new Uri(address).Port}");
await app.WaitForShutdownAsync();

static Task Text(HttpContext context, string body, string type) {
    var bytes = System.Text.Encoding.UTF8.GetBytes(body);
    context.Response.ContentType = type;
    context.Response.ContentLength = bytes.Length;
    return context.Response.Body.WriteAsync(bytes).AsTask();
}

record Greeting(string message, string name, string id);

static class Json {
    public static readonly JsonSerializerOptions Options = new();
}
