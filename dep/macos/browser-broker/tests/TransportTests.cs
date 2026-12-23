using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json.Nodes;
using CoderBroker;
using Xunit;

/// <summary>Raw sockets on purpose: an HTTP client would never send what these check.</summary>
public sealed class TransportTests : IDisposable
{
    static readonly string Master = new string('a', 64);
    readonly BrokerServer server;
    readonly int port;
    readonly Task run;

    public TransportTests()
    {
        server = new BrokerServer(new BrokerOptions { Port = FreePort(), Master = Master, StateDirectory = Path.GetTempPath(), Inspect = _ => null });
        port = server.Start();
        run = Task.Run(server.Run);
    }

    public void Dispose() { server.Stop(); run.Wait(5000); }

    static int FreePort()
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try { return ((IPEndPoint)l.LocalEndpoint).Port; } finally { l.Stop(); }
    }

    static TcpClient Open(int port)
    {
        var c = new TcpClient();
        c.Connect(IPAddress.Loopback, port);
        c.ReceiveTimeout = 5000;
        return c;
    }

    static (int Status, string Text) Send(int port, string request)
    {
        using var c = Open(port);
        var s = c.GetStream();
        s.Write(Encoding.ASCII.GetBytes(request));
        var text = new StreamReader(s, Encoding.UTF8).ReadToEnd();   // the server closes: one request per connection
        return (text.Length == 0 ? 0 : int.Parse(text.Split(' ')[1]), text);
    }

    (int Status, string Text) Get(string headers, string path = "/health") { return Send(port, "GET " + path + " HTTP/1.1\r\n" + headers + "\r\n"); }
    string Host(string name = "127.0.0.1") { return "Host: " + name + ":" + port + "\r\n"; }
    static string Body(string response) { return response.Substring(response.IndexOf("\r\n\r\n", StringComparison.Ordinal) + 4); }

    [Theory]
    [InlineData("127.0.0.1")]
    [InlineData("localhost")]
    [InlineData("host.docker.internal")]
    public void Health_accepts_each_allowed_host(string host) { Assert.Equal(200, Get(Host(host)).Status); }

    [Fact]
    public void Health_refuses_other_hosts()
    {
        Assert.Equal(421, Get(Host("evil.example")).Status);
        Assert.Equal(421, Get("").Status);
    }

    [Fact]
    public void Origin_is_refused() { Assert.Equal(403, Get(Host() + "Origin: null\r\n").Status); }

    [Fact]
    public void Post_without_length_is_an_empty_body()
    {
        var r = Send(port, "POST /v1/admin/shutdown HTTP/1.1\r\n" + Host() + "Authorization: Bearer " + Master + "\r\n\r\n");
        Assert.Equal(200, r.Status);
        Assert.True(run.Wait(5000), "Run() did not return after shutdown");
    }

    [Theory]
    [InlineData("Host")]
    [InlineData("Origin")]
    [InlineData("Authorization")]
    [InlineData("X-Coder-Container")]
    [InlineData("Content-Length")]
    public void Repeated_security_headers_are_refused(string name)
    {
        string value = name == "Host" ? "127.0.0.1:" + port : name == "Content-Length" ? "0" : "x";
        string line = name + ": " + value + "\r\n";
        Assert.Equal(400, Get((name == "Host" ? "" : Host()) + line + line.ToLowerInvariant()).Status);
    }

    [Theory]
    [InlineData("GET /health\r\n\r\n")]
    [InlineData("GET http://127.0.0.1/health HTTP/1.1\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nNoColon\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nHost : x\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nHost: x\r\n folded\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nContent-Length: -1\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nContent-Length: +1\r\n\r\n")]
    [InlineData("GET /health HTTP/1.1\r\nHost: a\nX: b\r\n\r\n")]
    public void Malformed_requests_are_refused(string request) { Assert.Equal(400, Send(port, request).Status); }

    // The CDP proxy appends this path to Edge's URL, where "browser/../page/<hidden id>" would resolve.
    [Theory]
    [InlineData("/cdp/c/devtools/browser/../page/X")]
    [InlineData("/cdp/c/devtools/browser/%2e%2e/page/X")]
    [InlineData("/cdp/c/devtools/browser/..\\page/X")]
    [InlineData("/./health")]
    public void Paths_that_could_resolve_elsewhere_are_refused(string path) { Assert.Equal(400, Get(Host(), path).Status); }

    [Fact]
    public void Chunked_is_refused() { Assert.Equal(501, Get(Host() + "Transfer-Encoding: chunked\r\n").Status); }

    [Fact]
    public void Large_header_block_is_refused() { Assert.Equal(431, Get(Host() + "X-Pad: " + new string('x', 17 * 1024) + "\r\n").Status); }

    [Fact]
    public void Large_body_is_refused_with_a_readable_response()
    {
        var r = Send(port, "POST /v1/admin/open HTTP/1.1\r\n" + Host() + "Authorization: Bearer " + Master + "\r\nContent-Length: 17408\r\n\r\n" + new string('x', 17408));
        Assert.Equal(413, r.Status);
        Assert.Equal("too-large", (string)JsonNode.Parse(Body(r.Text))["error"]);
    }

    [Fact]
    public void Bound_to_loopback_only()
    {
        var bound = System.Net.NetworkInformation.IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners().Where(e => e.Port == port).ToList();
        Assert.Equal(new[] { IPAddress.Loopback }, bound.Select(e => e.Address));
    }

    [Fact]
    public void A_taken_port_is_skipped()
    {
        var second = new BrokerServer(new BrokerOptions { Port = port, Master = Master, StateDirectory = Path.GetTempPath(), Inspect = _ => null });
        int other = second.Start();
        var r = Task.Run(second.Run);
        try { Assert.True(other > port); } finally { second.Stop(); r.Wait(5000); }
    }

    [Fact]
    public void A_silent_connection_does_not_block_others()
    {
        using var idle = Open(port);
        Assert.Equal(200, Get(Host()).Status);
    }

    [Fact]
    public void Frame_sent_with_the_handshake_is_not_lost()
    {
        int p = FreePort();
        var echo = new LoopbackServer(async x =>
        {
            Assert.True(x.IsWebSocketRequest);
            var ws = await x.AcceptWebSocketAsync(TimeSpan.FromSeconds(30));
            var buf = new byte[1024];
            var r = await ws.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None);
            await ws.SendAsync(new ArraySegment<byte>(buf, 0, r.Count), WebSocketMessageType.Text, true, CancellationToken.None);
        });
        Assert.True(echo.TryStart(p));
        try
        {
            using var c = Open(p);
            var s = c.GetStream();
            var frame = new byte[] { 0x81, 0x82, 0, 0, 0, 0, (byte)'h', (byte)'i' };
            s.Write(Encoding.ASCII.GetBytes("GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").Concat(frame).ToArray());
            var got = new MemoryStream(); var b = new byte[512];
            while (!Encoding.ASCII.GetString(got.ToArray()).EndsWith("hi", StringComparison.Ordinal)) { int n = s.Read(b); Assert.True(n > 0, "closed before the echo"); got.Write(b, 0, n); }
            string text = Encoding.ASCII.GetString(got.ToArray());
            Assert.StartsWith("HTTP/1.1 101 ", text);
            Assert.Contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n", text);   // RFC 6455's own example
        }
        finally { echo.Stop(); }
    }
}
