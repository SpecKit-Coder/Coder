using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;

namespace CoderBroker
{
    /// <summary>
    /// What dep/macos/bin/coder asks of a running broker. Here rather than in bash, where the master
    /// token would have to go through some command's arguments.
    /// </summary>
    public sealed class Client
    {
        public const int Ok = 0, Failed = 2, NotRunning = 3, Busy = 4, Unusable = 5;
        readonly string dir;
        readonly BrokerState state;
        // Loopback only: a proxy from the environment or the system settings must not see it.
        readonly HttpClient http = new HttpClient(new SocketsHttpHandler { UseProxy = false }) { Timeout = Timeout.InfiniteTimeSpan };

        public Client(string dir) { this.dir = dir; state = HostState.Read(dir); }

        static int Fail(int code, string message) { Console.Error.WriteLine(message); return code; }
        static int NoBroker() { return Fail(NotRunning, "the browser broker is not running"); }
        /// <summary>For a request without an answer: the lock says whether there is a broker at all.</summary>
        int NoAnswer() { return HostState.IsHeld(dir, "broker") ? Fail(Busy, "the browser broker is running but does not answer") : NoBroker(); }

        /// <summary>The status and body of one request, or null when nothing answers in time.</summary>
        Tuple<int, JsonNode> Call(string method, string path, JsonNode body, int timeoutMs)
        {
            if (state == null || state.port == null) return null;
            using (var cts = new CancellationTokenSource(timeoutMs))
            using (var r = new HttpRequestMessage(new HttpMethod(method), "http://127.0.0.1:" + state.port + path))
            {
                r.Headers.Add("Authorization", "Bearer " + state.masterToken);
                if (body != null) r.Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json");
                try
                {
                    using (var resp = http.SendAsync(r, cts.Token).GetAwaiter().GetResult())
                        return Tuple.Create((int)resp.StatusCode, JsonNode.Parse(resp.Content.ReadAsStringAsync(cts.Token).GetAwaiter().GetResult()));
                }
                catch (Exception e) when (e is HttpRequestException || e is OperationCanceledException || e is JsonException || e is IOException) { return null; }
            }
        }

        // No token: whatever holds the port of a broker that is gone must not be sent the master token.
        JsonNode HealthOf(int timeoutMs)
        {
            if (state == null || state.port == null) return null;
            using (var cts = new CancellationTokenSource(timeoutMs))
                try
                {
                    var h = JsonNode.Parse(http.GetStringAsync("http://127.0.0.1:" + state.port + "/health", cts.Token).GetAwaiter().GetResult()) as JsonObject;
                    return h != null && h["ok"] != null ? h : null;
                }
                catch (Exception e) when (e is HttpRequestException || e is OperationCanceledException || e is JsonException) { return null; }
        }

        /// <summary>
        /// /health of a broker that is running, however slow the machine; null when none is, or it stays silent.
        /// Without the lock nothing is asked: whatever answers on the port then is not the broker.
        /// </summary>
        JsonNode Running(int patienceMs = 10000)
        {
            var until = DateTime.UtcNow.AddMilliseconds(patienceMs);
            while (HostState.IsHeld(dir, "broker"))
            {
                int left = (int)(until - DateTime.UtcNow).TotalMilliseconds;
                if (left <= 0) break;
                var h = HealthOf(left);
                if (h != null) return h;
                Thread.Sleep(100);
            }
            return null;
        }

        /// <summary>Why a running broker cannot open a browser, or null.</summary>
        static string Problem(JsonNode health)
        {
            if ((bool)health["ok"]) return null;
            string detail = (string)health["detail"];
            return ((string)health["reason"] ?? "unknown") + (detail != null ? " (" + detail + ")" : "");
        }

        public int Health(int timeoutMs)
        {
            var h = HealthOf(timeoutMs);
            if (h == null) return NoAnswer();
            Console.WriteLine(state.port);
            string problem = Problem(h);
            return problem == null ? Ok : Fail(Unusable, problem);
        }

        /// <summary>The container's /run/coder/broker.json, on one line.</summary>
        public int ContainerJson(string name)
        {
            if (!Gate.ValidContainerName(name)) return Fail(Failed, "invalid container name");
            if (state == null || state.port == null) return NoBroker();
            Console.WriteLine(new JsonObject {
                ["url"] = "http://host.docker.internal:" + state.port, ["container"] = name,
                ["token"] = Tokens.ForContainer(state.masterToken, name), ["version"] = 1 }.ToJsonString());
            return Ok;
        }

        public int Status()
        {
            var h = Running();
            var s = h == null ? null : Call("GET", "/v1/admin/status", null, 10000);
            if (s == null) return NoAnswer();
            if (s.Item1 != 200) return Fail(Failed, Message(s));
            Console.WriteLine("broker     127.0.0.1:" + state.port + "  pid " + state.pid + "  mode " + (string)s.Item2["mode"]);
            string problem = Problem(h);
            if (problem != null) Console.WriteLine("problem    " + problem);
            foreach (var i in s.Item2["instances"].AsArray())
                Console.WriteLine("browser    " + (string)i["key"] + "  " + ((bool)i["alive"] ? (string)i["browser"] + "  pid " + (int)i["pid"] : "closed"));
            foreach (var c in s.Item2["containers"].AsArray())
                Console.WriteLine("container  " + (string)c["name"] + "  " + c["sessions"].AsArray().Count + " tab(s)");
            return Ok;
        }

        static string Message(Tuple<int, JsonNode> r) { return (string)r.Item2["message"] ?? "HTTP " + r.Item1; }

        /// <summary>Opens a tab for the container, or its Harness. The URL is null for the default.</summary>
        public int Open(string name, bool harness, string url)
        {
            var body = new JsonObject { ["container"] = name };
            if (harness) body["harness"] = true;
            if (!string.IsNullOrEmpty(url)) body["url"] = url;
            var r = Running() == null ? null : Call("POST", "/v1/admin/open", body, 30000);
            if (r == null) return NoAnswer();
            return r.Item1 == 200 ? Ok : Fail(Failed, Message(r));
        }

        /// <summary>Teardown: closes the containers' tabs. Never fails; the broker notices a stopped container by itself.</summary>
        public int Forget(IEnumerable<string> names)
        {
            if (Running(5000) != null)
                foreach (var n in names.Where(Gate.ValidContainerName)) Call("DELETE", "/v1/admin/containers/" + n, null, 5000);
            return Ok;
        }

        /// <summary>Shuts the broker down and waits until it has let go of its state folder.</summary>
        public int Stop()
        {
            var r = Running() == null ? null : Call("POST", "/v1/admin/shutdown", null, 5000);
            if (r == null) return NoAnswer();
            if (r.Item1 != 200) return Fail(Failed, Message(r));
            var until = DateTime.UtcNow.AddSeconds(20);
            while (DateTime.UtcNow < until)
            {
                using (var free = HostState.TryLock(dir, "broker")) if (free != null) return Ok;
                Thread.Sleep(100);
            }
            return Fail(Failed, "the browser broker did not stop within 20 s");
        }
    }
}
