using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json.Nodes;
using CoderBroker;
using Xunit;

/// <summary>
/// The published binary against a real browser, with a stub docker that answers `inspect NAME` from
/// NAME.json. Run by dep/scripts/check-macos-broker.sh, which sets CODER_BROKER_BIN and CODER_TEST_BROWSER.
/// Containers with the same hash share one browser window, as two containers of one project would.
/// </summary>
public sealed class LiveBroker : IDisposable
{
    public readonly string Root = Directory.CreateTempSubdirectory("coder-live-").FullName;
    public readonly Process Broker;
    public readonly int Port;
    public readonly string Master;
    public string Dir => Path.Combine(Root, "state");
    static string Bin => Environment.GetEnvironmentVariable("CODER_BROKER_BIN") ?? Path.Combine(AppContext.BaseDirectory, "coder-browser-broker");
    readonly HttpClient http = new(new SocketsHttpHandler { UseProxy = false });

    public LiveBroker()
    {
        string docker = Path.Combine(Root, "docker");
        File.WriteAllText(docker, "#!/bin/sh\n[ \"$1\" = inspect ] && cat \"" + Root + "/$2.json\" 2>/dev/null\n");
        File.SetUnixFileMode(docker, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        var l = new TcpListener(IPAddress.Loopback, 0); l.Start(); int port = ((IPEndPoint)l.LocalEndpoint).Port; l.Stop();
        var psi = Psi("run", "--port", port.ToString(), "--docker", docker, "--cleanup-seconds", "1", "--browser",
            Environment.GetEnvironmentVariable("CODER_TEST_BROWSER") ?? throw new InvalidOperationException("run dep/scripts/check-macos-broker.sh"));
        // A proxy nobody answers on: nothing the broker does on loopback may go through it.
        foreach (var v in new[] { "http_proxy", "https_proxy", "all_proxy" }) psi.Environment[v] = "http://127.0.0.1:9";
        Broker = Process.Start(psi);
        Broker.BeginOutputReadLine(); Broker.BeginErrorReadLine();
        for (int i = 0; HostState.Read(Dir)?.pid != Broker.Id; i++) { if (i > 200 || Broker.HasExited) throw new Exception("the broker did not start"); Thread.Sleep(50); }
        Port = HostState.Read(Dir).port.Value; Master = HostState.Read(Dir).masterToken;
    }

    public void Dispose()
    {
        try { if (!Broker.HasExited) { Verb("stop"); if (!Broker.WaitForExit(10000)) Broker.Kill(true); } } catch (InvalidOperationException) { }
        // Edge's helpers may still be writing their last files.
        for (int i = 0; i < 20; i++) try { Directory.Delete(Root, true); return; } catch (IOException) { Thread.Sleep(100); }
    }

    ProcessStartInfo Psi(string verb, params string[] args)
    {
        var psi = new ProcessStartInfo(Bin) { RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true };
        foreach (var a in new[] { verb, "--state-dir", Dir }.Concat(args)) psi.ArgumentList.Add(a);
        return psi;
    }

    public (int Exit, string Out, string Err) Verb(string verb, params string[] args) => VerbIn("", verb, args);
    public (int Exit, string Out, string Err) VerbIn(string stdin, string verb, params string[] args)
    {
        using var p = Process.Start(Psi(verb, args));
        try { p.StandardInput.Write(stdin); p.StandardInput.Close(); } catch (IOException) { }
        var err = p.StandardError.ReadToEndAsync();
        string o = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        return (p.ExitCode, o, err.Result);
    }

    public void Container(string name, string hash = "shared", int harness = 3991, bool running = true)
    {
        File.WriteAllText(Path.Combine(Root, name + ".json"), new JsonArray(new JsonObject {
            ["State"] = new JsonObject { ["Running"] = running },
            ["Config"] = new JsonObject { ["Labels"] = new JsonObject { ["coder.managed"] = "1", ["coder.hash"] = hash, ["coder.harness.port"] = harness.ToString() } } }).ToJsonString());
    }

    public (int Status, JsonNode Json) Call(string method, string path, string container = null, string body = null, string host = null)
    {
        var r = new HttpRequestMessage(new HttpMethod(method), "http://127.0.0.1:" + Port + path);
        r.Headers.Add("Authorization", "Bearer " + (container == null ? Master : Tokens.ForContainer(Master, container)));
        if (container != null) r.Headers.Add("X-Coder-Container", container);
        if (host != null) r.Headers.Host = host;
        if (body != null) r.Content = new StringContent(body, Encoding.UTF8, "application/json");
        using var resp = http.Send(r);
        // The checks together make more admin calls than one user would: wait out that limit, never a container's.
        if (container == null && (int)resp.StatusCode == 429) { Thread.Sleep(1000); return Call(method, path, container, body, host); }
        string text = new StreamReader(resp.Content.ReadAsStream()).ReadToEnd();
        return ((int)resp.StatusCode, JsonNode.Parse(text));
    }
    public JsonNode Open(string container, string body = "{}")
    {
        var r = Call("POST", "/v1/sessions", container, body);
        Assert.True(r.Status == 200, r.Json.ToJsonString());
        return r.Json;
    }
    public JsonNode Instance(string hash) => Call("GET", "/v1/admin/status").Json["instances"].AsArray().Single(i => (string)i["key"] == hash);
    readonly Dictionary<string, int> ports = new();
    public JsonArray EdgePages(string hash)
    {
        if (!ports.TryGetValue(hash, out int port)) ports[hash] = port = (int)Instance(hash)["edgePort"];
        using var s = http.Send(new HttpRequestMessage(HttpMethod.Get, "http://127.0.0.1:" + port + "/json/list")).Content.ReadAsStream();
        return new JsonArray(JsonNode.Parse(s).AsArray().Where(t => (string)t["type"] == "page").Select(t => t.DeepClone()).ToArray());
    }

    /// <summary>One browser-level command over the container's own proxied connection.</summary>
    public JsonNode Cdp(string container, params (string Method, JsonObject Params)[] calls)
    {
        using var ws = new ClientWebSocket();
        ws.Options.Proxy = null;
        ws.Options.SetRequestHeader("Authorization", "Bearer " + Tokens.ForContainer(Master, container));
        ws.Options.SetRequestHeader("X-Coder-Container", container);
        using var cts = new CancellationTokenSource(10000);
        ws.ConnectAsync(new Uri((string)Call("GET", "/cdp/" + container + "/json/version", container).Json["webSocketDebuggerUrl"]), cts.Token).Wait();
        JsonNode last = null; int id = 0;
        foreach (var c in calls)
        {
            id++;
            ws.SendAsync(Encoding.UTF8.GetBytes(new JsonObject { ["id"] = id, ["method"] = c.Method, ["params"] = c.Params }.ToJsonString()), WebSocketMessageType.Text, true, cts.Token).Wait();
            do
            {
                var ms = new MemoryStream(); var buf = new byte[65536]; WebSocketReceiveResult r;
                do { r = ws.ReceiveAsync(new ArraySegment<byte>(buf), cts.Token).Result; ms.Write(buf, 0, r.Count); } while (!r.EndOfMessage);
                last = JsonNode.Parse(ms.ToArray());
            } while ((int?)last["id"] != id);
        }
        return last;
    }
}

[Trait("Category", "Live")]
public sealed class LiveTests : IClassFixture<LiveBroker>
{
    readonly LiveBroker b;
    public LiveTests(LiveBroker broker) { b = broker; }

    [Fact]
    public void Health_prints_the_port() { Assert.Equal((0, b.Port + "\n"), (b.Verb("health").Exit, b.Verb("health").Out)); }

    [Fact]
    public void Verbs_exit_3_when_no_broker_answers()
    {
        string empty = Path.Combine(b.Root, "empty");
        foreach (var v in new[] { new[] { "health" }, new[] { "status" }, new[] { "stop" }, new[] { "open", "c" }, new[] { "container-json", "c" } })
            Assert.Equal(3, b.Verb(v[0], v.Skip(1).Concat(new[] { "--state-dir", empty }).ToArray()).Exit);
        Assert.Equal(0, b.Verb("forget", "c", "--state-dir", empty).Exit);
        Assert.False(Directory.Exists(empty), "a client verb created the state folder");
    }

    [Fact]
    public void Container_json_opens_a_session_the_way_a_container_does()
    {
        b.Container("cj");
        var v = b.Verb("container-json", "cj");
        Assert.Equal(0, v.Exit);
        Assert.Equal("{\"url\":\"http://host.docker.internal:" + b.Port + "\",\"container\":\"cj\",\"token\":\"" + Tokens.ForContainer(b.Master, "cj") + "\",\"version\":1}\n", v.Out);
        var r = b.Call("POST", "/v1/sessions", "cj", "{}", "host.docker.internal:" + b.Port);
        Assert.Equal(200, r.Status);
        Assert.Equal("http://host.docker.internal:" + b.Port + "/cdp/cj", (string)r.Json["cdpEndpoint"]);
        Assert.Equal(2, b.Verb("container-json", "../x").Exit);
    }

    [Fact]
    public void Reuse_returns_the_same_session()
    {
        b.Container("reuse");
        Assert.Equal((string)b.Open("reuse")["sessionId"], (string)b.Open("reuse", "{\"reuse\":true}")["sessionId"]);
    }

    [Fact]
    public void Unknown_container_gets_404() { Assert.Equal(404, b.Call("POST", "/v1/sessions", "nobody", "{}").Status); }

    [Fact]
    public void One_container_cannot_see_or_close_anothers_tab()
    {
        b.Container("own1"); b.Container("own2");
        var s = b.Open("own1"); var t = b.Open("own2");
        Assert.Equal(new[] { (string)t["sessionId"] }, b.Call("GET", "/v1/sessions", "own2").Json["sessions"].AsArray().Select(x => (string)x["sessionId"]));
        Assert.Equal(404, b.Call("DELETE", "/v1/sessions/" + (string)s["sessionId"], "own2").Status);
        Assert.Equal(new[] { (string)t["targetId"] }, b.Call("GET", "/cdp/own2/json/list", "own2").Json.AsArray().Select(x => (string)x["id"]));
        Assert.Equal(403, b.Call("GET", "/cdp/own2/devtools/page/" + (string)s["targetId"], "own2").Status);
        Assert.Equal(200, b.Call("DELETE", "/v1/sessions/" + (string)s["sessionId"], "own1").Status);
    }

    [Fact]
    public void The_harness_tab_is_hidden_and_its_url_comes_from_stdin()
    {
        b.Container("har");
        var mine = b.Open("har");
        var o = b.VerbIn("http://127.0.0.1:3991/?token=abc\n", "open", "har", "--harness", "--url-stdin");
        Assert.True(o.Exit == 0, o.Err);
        string harness = b.Call("GET", "/v1/admin/status").Json["containers"].AsArray().Single(c => (string)c["name"] == "har")["harnessTargets"].AsArray().Select(x => (string)x).Single();
        var pages = b.Cdp("har", ("Target.getTargets", new JsonObject()))["result"]["targetInfos"].AsArray().Where(t => (string)t["type"] == "page").Select(t => (string)t["targetId"]);
        Assert.Equal(new[] { (string)mine["targetId"] }, pages);
        Assert.Contains("coder broker", (string)b.Cdp("har", ("Target.closeTarget", new JsonObject { ["targetId"] = harness }))["error"]["message"]);
        var bad = b.VerbIn("http://127.0.0.1:3992/", "open", "har", "--harness", "--url-stdin");
        Assert.Equal(2, bad.Exit);
        Assert.Contains("a harness URL must start with", bad.Err);
    }

    [Fact]
    public void Each_project_gets_its_own_browser()
    {
        b.Container("p1", "projA"); b.Container("p2", "projB");
        b.Open("p1"); b.Open("p2");
        Assert.NotEqual((int)b.Instance("projA")["pid"], (int)b.Instance("projB")["pid"]);
        var s = b.Verb("status");
        Assert.Equal(0, s.Exit);
        Assert.Contains("projA", s.Out); Assert.Contains("p2", s.Out); Assert.Contains("mode project", s.Out);
        Assert.DoesNotContain(b.Master, s.Out);
    }

    [Fact]
    public void Requests_are_rate_limited_per_container()
    {
        b.Container("fast"); b.Container("calm");
        Assert.Contains(429, Enumerable.Range(0, 32).Select(_ => b.Call("GET", "/v1/sessions", "fast").Status).ToList());
        Assert.Equal(200, b.Call("GET", "/v1/sessions", "calm").Status);
    }

    [Fact]
    public void A_stopped_containers_tabs_are_closed()
    {
        b.Container("halt"); b.Container("stay");
        string gone = (string)b.Open("halt")["targetId"], kept = (string)b.Open("stay")["targetId"];
        b.Container("halt", running: false);
        for (int i = 0; b.EdgePages("shared").Any(p => (string)p["id"] == gone); i++) { Assert.True(i < 20, "the tab is still open"); Thread.Sleep(500); }
        Assert.Contains(b.EdgePages("shared"), p => (string)p["id"] == kept);
    }

    [Fact]
    public void Forget_closes_the_containers_tabs()
    {
        b.Container("forg");
        string id = (string)b.Open("forg")["targetId"];
        Assert.Equal(0, b.Verb("forget", "forg", "never-seen").Exit);
        for (int i = 0; b.EdgePages("shared").Any(p => (string)p["id"] == id); i++) { Assert.True(i < 20, "the tab is still open"); Thread.Sleep(100); }
    }

    // On macOS the browser keeps running after its last window closes.
    void CloseEveryWindow(string container, string hash)
    {
        b.Container(container, hash);
        b.Open(container);
        int pid = (int)b.Instance(hash)["pid"], port = (int)b.Instance(hash)["edgePort"];
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        foreach (var p in b.EdgePages(hash)) http.GetStringAsync("http://127.0.0.1:" + port + "/json/close/" + (string)p["id"]).Wait();
        for (int i = 0; b.EdgePages(hash).Count > 0; i++) { Assert.True(i < 50, "pages still open"); Thread.Sleep(100); }
        Assert.Equal(pid, (int)b.Instance(hash)["pid"]);
    }

    [Fact]
    public void A_session_opens_after_every_window_was_closed()
    {
        CloseEveryWindow("nowin1", "nowin1");
        string id = (string)b.Open("nowin1")["targetId"];
        Assert.Contains(b.EdgePages("nowin1"), p => (string)p["id"] == id);
    }

    [Fact]
    public void A_container_creates_a_tab_after_every_window_was_closed()
    {
        CloseEveryWindow("nowin2", "nowin2");
        var r = b.Cdp("nowin2", ("Target.createTarget", new JsonObject { ["url"] = "about:blank" }));
        Assert.True(r["result"]?["targetId"] != null, r.ToJsonString());
        Assert.Contains(b.EdgePages("nowin2"), p => (string)p["id"] == (string)r["result"]["targetId"]);
    }

    [Fact]
    public void Tokens_are_in_no_command_line_and_no_log()
    {
        b.Container("sec");
        b.Open("sec");
        b.VerbIn("http://127.0.0.1:3991/?token=harness-secret", "open", "sec", "--harness", "--url-stdin");
        using var ps = Process.Start(new ProcessStartInfo("/bin/ps", "-axww -o command") { RedirectStandardOutput = true });
        string all = ps.StandardOutput.ReadToEnd() + File.ReadAllText(Path.Combine(b.Dir, "broker.log"));
        Assert.Contains("sec", all);
        foreach (var secret in new[] { b.Master, Tokens.ForContainer(b.Master, "sec"), "harness-secret" }) Assert.DoesNotContain(secret, all);
    }
}

/// <summary>Its own broker, because it stops it.</summary>
[Trait("Category", "Live")]
public sealed class LiveStopTests
{
    static bool Runs(int pid) { try { using var p = Process.GetProcessById(pid); return !p.HasExited; } catch (ArgumentException) { return false; } }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Stopping_the_broker_closes_its_browser(bool signal)
    {
        using var b = new LiveBroker();
        b.Container("c");
        b.Open("c");
        int edge = (int)b.Instance("shared")["pid"];
        if (signal) using (var k = Process.Start("/bin/kill", new[] { "-TERM", b.Broker.Id.ToString() })) k.WaitForExit();
        else Assert.Equal(0, b.Verb("stop").Exit);
        Assert.True(b.Broker.WaitForExit(15000), "the broker is still running");
        Assert.Equal(0, b.Broker.ExitCode);
        Assert.False(Runs(edge), "the browser is still running");
        // Chromium records a clean exit in the profile; a killed one shows "restore pages" next time.
        Assert.Contains("\"exit_type\":\"Normal\"", File.ReadAllText(Path.Combine(b.Dir, "profiles", "shared", "Default", "Preferences")));
        Assert.Equal(3, b.Verb("health").Exit);
    }
}
