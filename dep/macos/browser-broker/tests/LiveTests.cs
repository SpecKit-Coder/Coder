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

    public LiveBroker() : this(null) { }
    internal LiveBroker(string browser)
    {
        string docker = Path.Combine(Root, "docker");
        File.WriteAllText(docker, "#!/bin/sh\n[ \"$1\" = inspect ] && cat \"" + Root + "/$2.json\" 2>/dev/null\n");
        File.SetUnixFileMode(docker, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        var l = new TcpListener(IPAddress.Loopback, 0); l.Start(); int port = ((IPEndPoint)l.LocalEndpoint).Port; l.Stop();
        var psi = Psi("run", "--port", port.ToString(), "--docker", docker, "--cleanup-seconds", "1", "--browser",
            browser ?? Environment.GetEnvironmentVariable("CODER_TEST_BROWSER") ?? throw new InvalidOperationException("run dep/scripts/check-macos-broker.sh"));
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
    public JsonNode Cdp(string container, params (string Method, JsonObject Params)[] calls) => CdpOn(container, null, calls.Select(c => ((string)null, c.Method, c.Params)).ToArray());

    /// <summary>As Cdp, on the socket of one page when given, each call on a session. "$" is the session the last attach returned.</summary>
    public JsonNode CdpOn(string container, string page, params (string Session, string Method, JsonObject Params)[] calls)
    {
        using var ws = new ClientWebSocket();
        ws.Options.Proxy = null;
        ws.Options.SetRequestHeader("Authorization", "Bearer " + Tokens.ForContainer(Master, container));
        ws.Options.SetRequestHeader("X-Coder-Container", container);
        using var cts = new CancellationTokenSource(10000);
        ws.ConnectAsync(new Uri(page != null ? "ws://127.0.0.1:" + Port + "/cdp/" + container + "/devtools/page/" + page
            : (string)Call("GET", "/cdp/" + container + "/json/version", container).Json["webSocketDebuggerUrl"]), cts.Token).Wait();
        JsonNode last = null; int id = 0; string attached = null;
        foreach (var c in calls)
        {
            id++;
            var m = new JsonObject { ["id"] = id, ["method"] = c.Method, ["params"] = c.Params };
            if (c.Session != null) m["sessionId"] = c.Session == "$" ? attached : c.Session;
            ws.SendAsync(Encoding.UTF8.GetBytes(m.ToJsonString()), WebSocketMessageType.Text, true, cts.Token).Wait();
            do
            {
                var ms = new MemoryStream(); var buf = new byte[65536]; WebSocketReceiveResult r;
                do { r = ws.ReceiveAsync(new ArraySegment<byte>(buf), cts.Token).Result; ms.Write(buf, 0, r.Count); } while (!r.EndOfMessage);
                last = JsonNode.Parse(ms.ToArray());
            } while ((int?)last["id"] != id);
            attached = (string)last["result"]?["sessionId"] ?? attached;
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
    public void Health_prints_the_port() { Assert.Equal((0, b.Port + "\n"), (b.Verb("health", "--timeout-ms", "10000").Exit, b.Verb("health", "--timeout-ms", "10000").Out)); }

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
        // A few at a time: one by one is too slow for the 10 s window on a slow machine, and all at once leaves
        // connections there without a thread to send on, which the broker drops after 10 s.
        var seen = new System.Collections.Concurrent.ConcurrentBag<int>();
        Parallel.For(0, 40, new ParallelOptions { MaxDegreeOfParallelism = 6 }, _ => seen.Add(b.Call("GET", "/v1/sessions", "fast").Status));
        Assert.Contains(429, seen);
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

    static JsonObject P(string name, JsonNode value) => new JsonObject { [name] = value };
    static JsonObject Attach(string target) => new JsonObject { ["targetId"] = target, ["flatten"] = true };

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void A_page_session_sees_and_attaches_to_no_other_tab(bool pageSocket)
    {
        string me = "iso" + pageSocket, other = "vic" + pageSocket;
        b.Container(me); b.Container(other);
        string mine = (string)b.Open(me)["targetId"], victim = (string)b.Open(other)["targetId"];
        JsonNode On(string method, JsonObject p) => pageSocket ? b.CdpOn(me, mine, (null, method, p))
            : b.CdpOn(me, null, (null, "Target.attachToTarget", Attach(mine)), ("$", method, p));
        Assert.Equal(new[] { mine }, On("Target.getTargets", new JsonObject())["result"]["targetInfos"].AsArray().Where(t => (string)t["type"] == "page").Select(t => (string)t["targetId"]));
        Assert.NotNull(On("Target.attachToTarget", Attach(victim))["error"]);
        Assert.Equal(2, (int)On("Runtime.evaluate", P("expression", "1+1"))["result"]["result"]["value"]);
    }

    [Fact]
    public void A_container_cannot_open_host_files()
    {
        b.Container("files");
        string secret = "file://" + Path.Combine(b.Dir, "broker.json");
        Assert.Equal(400, b.Call("POST", "/v1/sessions", "files", new JsonObject { ["url"] = secret }.ToJsonString()).Status);
        string mine = (string)b.Open("files")["targetId"];
        Assert.NotNull(b.Cdp("files", ("Target.createTarget", P("url", secret)))["error"]);
        foreach (var url in new[] { secret, "FILE" + secret.Substring(4), " " + secret, "view-source:" + secret, "edge://version" })
            Assert.True(b.CdpOn("files", mine, (null, "Page.navigate", P("url", url)))["error"] != null, url);
        // What a page itself can do: the browser refuses these, and the broker relies on it.
        foreach (var js in new[] { "location.href='" + secret + "'", "window.open('" + secret + "')", "document.body.appendChild(document.createElement('iframe')).src='" + secret + "'" })
            b.CdpOn("files", mine, (null, "Runtime.evaluate", new JsonObject { ["expression"] = js, ["userGesture"] = true }));
        Thread.Sleep(500);
        Assert.DoesNotContain(b.EdgePages("shared"), p => ((string)p["url"]).StartsWith("file:", StringComparison.Ordinal));
        Assert.DoesNotContain(b.Master, b.CdpOn("files", mine, (null, "Page.captureSnapshot", new JsonObject()))["result"]["data"].ToString());
    }

    [Fact]
    public void A_tab_cannot_reach_the_browsers_own_debugging_port()
    {
        b.Container("port");
        string mine = (string)b.Open("port")["targetId"];
        int edge = (int)b.Instance("shared")["edgePort"];
        foreach (var host in new[] { "127.0.0.1", "localhost", "0.0.0.0", "[::ffff:127.0.0.1]" })
        {
            b.CdpOn("port", mine, (null, "Page.navigate", P("url", "http://" + host + ":" + edge + "/json/list")));
            Thread.Sleep(200);
            string text = (string)b.CdpOn("port", mine, (null, "Runtime.evaluate", P("expression", "document.documentElement.innerText")))["result"]["result"]["value"];
            Assert.DoesNotContain("webSocketDebuggerUrl", text);
        }
    }

    [Fact]
    public void Every_port_the_browser_may_debug_on_is_closed_to_its_pages()
    {
        b.Container("ports");
        string mine = (string)b.Open("ports")["targetId"];
        foreach (int p in BrowserInstance.RestrictedPorts)
            Assert.Equal("net::ERR_UNSAFE_PORT", (string)b.CdpOn("ports", mine, (null, "Page.navigate", P("url", "http://127.0.0.1:" + p + "/")))["result"]["errorText"]);
    }

    [Fact]
    public void Two_hundred_and_fifty_six_silent_connections_lock_nobody_out()
    {
        var idle = new List<TcpClient>();
        try
        {
            for (int i = 0; i < 300; i++) { idle.Add(new TcpClient(AddressFamily.InterNetwork)); idle[i].Connect(IPAddress.Loopback, b.Port); Thread.Sleep(1); }
            Assert.Equal(0, b.Verb("health", "--timeout-ms", "10000").Exit);
        }
        finally { idle.ForEach(c => c.Dispose()); }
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
    [Fact]
    public void A_browser_that_is_slow_to_close_is_not_killed()
    {
        using var b = new LiveBroker(Path.Combine(AppContext.BaseDirectory, "slow-browser.py"));
        b.Container("c");
        b.Open("c");
        int browser = (int)b.Instance("shared")["pid"];
        Assert.Equal(0, b.Verb("stop").Exit);
        Assert.False(Runs(browser), "the browser is still running");
        Assert.True(File.Exists(Path.Combine(b.Dir, "profiles", "shared", "closed")), "the browser was killed");
    }

    [Fact]
    public void Nothing_reopens_a_browser_during_shutdown()
    {
        using var b = new LiveBroker();
        var names = Enumerable.Range(0, 3).Select(i => "c" + i).ToList();
        foreach (var n in names) { b.Container(n, n); b.Open(n); }
        bool done = false;
        var pollers = names.Select(n => Task.Run(() => { while (!Volatile.Read(ref done)) { try { b.Call("POST", "/v1/sessions", n, "{\"reuse\":true}"); } catch (Exception) { } Thread.Sleep(20); } })).ToArray();
        Thread.Sleep(100);
        using (var k = Process.Start("/bin/kill", new[] { "-TERM", b.Broker.Id.ToString() })) k.WaitForExit();
        bool exited = b.Broker.WaitForExit(25000);
        Volatile.Write(ref done, true); Task.WaitAll(pollers);
        using var ps = Process.Start(new ProcessStartInfo("/bin/ps", "-axww -o pid=,command=") { RedirectStandardOutput = true });
        var left = ps.StandardOutput.ReadToEnd().Split('\n').Where(l => l.Contains("--user-data-dir=" + b.Dir) && !l.Contains("--type=")).ToList();
        foreach (var l in left) Process.GetProcessById(int.Parse(l.Trim().Split(' ')[0])).Kill(true);
        Assert.True(exited, "the broker is still running");
        Assert.Empty(left);
    }

    [Fact]
    public void A_browser_that_stalls_is_waited_for_not_replaced()
    {
        using var b = new LiveBroker();
        b.Container("c");
        b.Open("c");
        int edge = (int)b.Instance("shared")["pid"];
        void Signal(string s) { using var k = Process.Start("/bin/kill", new[] { s, edge.ToString() }); k.WaitForExit(); }
        Signal("-STOP");
        var wake = Task.Run(() => { Thread.Sleep(3000); Signal("-CONT"); });
        try { b.Open("c"); } finally { wake.Wait(); }
        Assert.Equal(edge, (int)b.Instance("shared")["pid"]);
    }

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
