// Host browser broker core: see Coder-Build/docs/superpowers/plans/2026-12-21-host-browser-broker.md.
// Compiled by BrokerCore.ps1 (Import-CoderBrokerCore) with Add-Type.
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace CoderBroker
{
    /// <summary>
    /// The master token lives in broker.json and never leaves the host. Each container gets
    /// HMAC-SHA256(master, "container:" + name), recomputed per request, so a container's token
    /// opens only that container's sessions and nothing needs storing per container.
    /// </summary>
    public static class Tokens
    {
        public static string NewMasterToken()
        {
            var b = new byte[32];
            RandomNumberGenerator.Fill(b);
            return Convert.ToHexString(b).ToLowerInvariant();
        }

        public static string ForContainer(string master, string container)
        {
            using (var h = new HMACSHA256(Encoding.UTF8.GetBytes(master)))
                return Convert.ToHexString(h.ComputeHash(Encoding.UTF8.GetBytes("container:" + container))).ToLowerInvariant();
        }

        /// <summary>Constant-time for equal lengths; a null or empty expected value never matches.</summary>
        public static bool Matches(string expected, string presented)
        {
            if (string.IsNullOrEmpty(expected) || presented == null) return false;
            var a = Encoding.UTF8.GetBytes(expected);
            var b = Encoding.UTF8.GetBytes(presented);
            return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b);
        }
    }

    public sealed class GateResult
    {
        public int Status;          // 200 = let through; anything else is the response code
        public string Role;         // public | admin | container
        public string Container;    // set for Role = container
        public string Reason;
        public static GateResult Fail(int status, string reason) { return new GateResult { Status = status, Reason = reason }; }
    }

    /// <summary>
    /// Request checks, in the plan's order: Host allowlist (DNS rebinding), no Origin (no web page is
    /// a legitimate caller), then the token for the path's role. Tokens are read from the
    /// Authorization header only; the query string is never consulted.
    /// </summary>
    public static class Gate
    {
        static readonly System.Text.RegularExpressions.Regex ContainerName =
            new System.Text.RegularExpressions.Regex("^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$");

        public static bool ValidContainerName(string name) { return name != null && ContainerName.IsMatch(name); }

        static string Bearer(string authorization)
        {
            const string scheme = "Bearer ";
            return authorization != null && authorization.StartsWith(scheme, StringComparison.Ordinal)
                ? authorization.Substring(scheme.Length) : null;
        }

        public static GateResult Check(string method, string path, string host, string origin, string authorization,
                                       string containerHeader, int port, string master)
        {
            string h = (host ?? "").ToLowerInvariant(), p = ":" + port;
            if (h != "127.0.0.1" + p && h != "localhost" + p && h != "host.docker.internal" + p)
                return GateResult.Fail(421, "Host not allowed");
            // Browsers send a value or the literal "null"; an empty header is treated as absent.
            if (!string.IsNullOrEmpty(origin)) return GateResult.Fail(403, "requests from web pages are refused");

            string route = path ?? "";
            int q = route.IndexOf('?');
            if (q >= 0) route = route.Substring(0, q);

            if (route == "/health")
                return method == "GET" ? new GateResult { Status = 200, Role = "public" } : GateResult.Fail(405, "GET only");

            if (route.StartsWith("/v1/admin/", StringComparison.Ordinal))
                return Tokens.Matches(master, Bearer(authorization))
                    ? new GateResult { Status = 200, Role = "admin" } : GateResult.Fail(401, "admin token required");

            bool sessions = route == "/v1/sessions" || route.StartsWith("/v1/sessions/", StringComparison.Ordinal);
            bool cdp = route.StartsWith("/cdp/", StringComparison.Ordinal);
            if (!sessions && !cdp) return GateResult.Fail(404, "not found");

            if (string.IsNullOrEmpty(containerHeader)) return GateResult.Fail(401, "X-Coder-Container required");
            if (!ValidContainerName(containerHeader)) return GateResult.Fail(400, "invalid container name");
            if (string.IsNullOrEmpty(master) || !Tokens.Matches(Tokens.ForContainer(master, containerHeader), Bearer(authorization)))
                return GateResult.Fail(401, "container token required");
            if (cdp)
            {
                int slash = route.IndexOf('/', 5);
                string named = slash < 0 ? route.Substring(5) : route.Substring(5, slash - 5);
                if (named != containerHeader) return GateResult.Fail(403, "token is for another container");
            }
            return new GateResult { Status = 200, Role = "container", Container = containerHeader };
        }
    }

    /// <summary>Sliding window per key (the container name, or "admin").</summary>
    public sealed class RateLimiter
    {
        readonly int max; readonly TimeSpan window;
        readonly Dictionary<string, Queue<DateTime>> hits = new Dictionary<string, Queue<DateTime>>();
        public RateLimiter(int max, TimeSpan window) { this.max = max; this.window = window; }

        public bool Allow(string key, DateTime now)
        {
            lock (hits)
            {
                Queue<DateTime> q;
                if (!hits.TryGetValue(key, out q)) hits[key] = q = new Queue<DateTime>();
                while (q.Count > 0 && now - q.Peek() >= window) q.Dequeue();
                if (q.Count >= max) return false;
                q.Enqueue(now);
                return true;
            }
        }
    }

    /// <summary>What the broker needs to know about a container, from `docker inspect` labels.</summary>
    public sealed class ContainerInfo
    {
        public string Name; public string Hash; public int HarnessPort;

        /// <summary>Null unless the container is running, labelled coder.managed=1 and has a coder.hash.</summary>
        public static ContainerInfo FromInspect(string name, string json)
        {
            if (string.IsNullOrWhiteSpace(json)) return null;
            try
            {
                var arr = JsonNode.Parse(json) as JsonArray;
                if (arr == null || arr.Count == 0) return null;
                var c = arr[0];
                if ((bool?)c["State"]?["Running"] != true) return null;
                var labels = c["Config"]?["Labels"];
                if ((string)labels?["coder.managed"] != "1") return null;
                string hash = (string)labels["coder.hash"];
                if (string.IsNullOrEmpty(hash)) return null;
                int port;
                int.TryParse((string)labels["coder.harness.port"], out port);
                return new ContainerInfo { Name = name, Hash = hash, HarnessPort = port };
            }
            catch (JsonException) { return null; }
        }
    }

    /// <summary>Container name -> ContainerInfo through an injected inspect function, cached for a TTL.</summary>
    public sealed class ContainerResolver
    {
        readonly Func<string, string> inspect; readonly TimeSpan ttl;
        readonly ConcurrentDictionary<string, Tuple<DateTime, ContainerInfo>> cache = new ConcurrentDictionary<string, Tuple<DateTime, ContainerInfo>>();
        public ContainerResolver(Func<string, string> inspect, TimeSpan ttl) { this.inspect = inspect; this.ttl = ttl; }

        public ContainerInfo Resolve(string name, DateTime now) { return Resolve(name, now, false); }

        public ContainerInfo Resolve(string name, DateTime now, bool fresh)
        {
            Tuple<DateTime, ContainerInfo> hit;
            if (!fresh && cache.TryGetValue(name, out hit) && now - hit.Item1 < ttl) return hit.Item2;
            var info = ContainerInfo.FromInspect(name, inspect(name));
            cache[name] = Tuple.Create(now, info);
            return info;
        }

        /// <summary>`docker inspect name` through the given docker executable; stdout, or null on failure.</summary>
        public static Func<string, string> Docker(string dockerPath)
        {
            return name =>
            {
                try
                {
                    var psi = new System.Diagnostics.ProcessStartInfo(dockerPath) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                    psi.ArgumentList.Add("inspect");
                    psi.ArgumentList.Add(name);
                    using (var p = System.Diagnostics.Process.Start(psi))
                    {
                        var stdout = p.StandardOutput.ReadToEndAsync();
                        p.StandardError.ReadToEnd();
                        if (!p.WaitForExit(10000)) { try { p.Kill(); } catch { } return null; }
                        return p.ExitCode == 0 ? stdout.Result : null;
                    }
                }
                catch (Exception) { return null; }
            };
        }
    }

    public enum Dest { Client, Edge }

    public sealed class Outgoing
    {
        public Dest To; public byte[] Data;
        public Outgoing(Dest to, byte[] data) { To = to; Data = data; }
    }

    /// <summary>
    /// Which CDP commands a container may send at all. Edge runs as the user, so a tab on a file: URL, or
    /// a command that takes a path, would read the user's own files, the broker's token among them. A web
    /// page cannot open a file: URL by itself; only the commands here can.
    /// </summary>
    public static class CommandPolicy
    {
        static readonly HashSet<string> TargetMethods = new HashSet<string> {
            "Target.attachToTarget", "Target.activateTarget", "Target.closeTarget", "Target.getTargetInfo", "Target.detachFromTarget",
            "Target.createTarget", "Target.getTargets", "Target.attachToBrowserTarget", "Target.setAutoAttach", "Target.setDiscoverTargets",
            "Target.createBrowserContext", "Target.disposeBrowserContext", "Target.getBrowserContexts" };
        static readonly HashSet<string> Refused = new HashSet<string> {
            "DOM.setFileInputFiles", "Page.handleFileChooser",                 // host files into a page
            "Browser.close", "Browser.crash", "Browser.crashGpuProcess" };     // the window is not only the container's
        static readonly HashSet<string> TakesUrl = new HashSet<string> {
            "Target.createTarget", "Page.navigate", "Fetch.continueRequest", "Network.continueInterceptedRequest", "Network.loadNetworkResource" };
        static readonly System.Text.RegularExpressions.Regex Web = new System.Text.RegularExpressions.Regex(
            "^(https?://|data:|blob:https?://|about:blank(\\z|[?#]))", System.Text.RegularExpressions.RegexOptions.IgnoreCase | System.Text.RegularExpressions.RegexOptions.CultureInvariant);

        /// <summary>Web pages, data: and about:blank. Exact prefixes, so no spelling the browser would tidy up gets by.</summary>
        public static bool AllowedUrl(string url) { return string.IsNullOrEmpty(url) || Web.IsMatch(url); }

        /// <summary>
        /// Throws unless the message is one JSON object that names each of its fields, and each of its
        /// params, once: with two of a name, this filter and the browser could act on different ones.
        /// </summary>
        public static void RequireUnambiguous(byte[] data)
        {
            var r = new Utf8JsonReader(data);
            var top = new HashSet<string>(); var inner = new HashSet<string>();
            string field = null;
            if (!r.Read() || r.TokenType != JsonTokenType.StartObject) throw new JsonException("not an object");
            while (r.Read())
            {
                if (r.TokenType != JsonTokenType.PropertyName || r.CurrentDepth > 2) continue;
                string name = r.GetString();
                if (r.CurrentDepth == 1) field = name;
                if (r.CurrentDepth == 1 ? !top.Add(name) : field == "params" && !inner.Add(name)) throw new JsonException("repeated field " + name);
            }
        }

        /// <summary>Null when the command may go on, perhaps rewritten, else why not.</summary>
        public static string Check(string method, ref byte[] data)
        {
            if (method == null) return "a command needs a method (refused by coder broker)";
            if (Refused.Contains(method) || method.StartsWith("Extensions.", StringComparison.Ordinal) || method.StartsWith("PWA.", StringComparison.Ordinal)
                || (method.StartsWith("Target.", StringComparison.Ordinal) && !TargetMethods.Contains(method)))
                return method + " is refused by coder broker";
            if (TakesUrl.Contains(method))
            {
                var url = JsonNode.Parse(data)["params"]?["url"];
                if (url != null && !AllowedUrl((string)url)) return "only http, https, data and about:blank URLs can be opened (refused by coder broker)";
            }
            else if (method == "Input.dispatchDragEvent")
            {
                var files = JsonNode.Parse(data)["params"]?["data"]?["files"];
                if (files != null) return "dragging host files is refused by coder broker";
            }
            else if (method == "Browser.setDownloadBehavior" || method == "Page.setDownloadBehavior")
            {
                // Playwright sends its own container's folder on every connection. Downloads go where the user's browser puts them.
                var msg = JsonNode.Parse(data);
                var p = msg["params"] as JsonObject;
                if (p != null && p.ContainsKey("downloadPath"))
                {
                    p.Remove("downloadPath");
                    p["behavior"] = "default";
                    data = Encoding.UTF8.GetBytes(msg.ToJsonString());
                }
            }
            return null;
        }
    }

    /// <summary>
    /// The access boundary between one container's CDP connection and a shared Edge instance.
    /// The container sees only page targets in <c>allowed</c> (tabs the broker opened for it), tabs it
    /// creates itself, and popups of those; the harness tab, the user's tabs and extension targets stay
    /// invisible and untouchable. Pure: every call returns the messages to send, in order.
    /// Target.* is checked on every session: a page's session answers it too, for every target there is.
    /// Commands that would read the host's files, or reach past the browser, are refused by CommandPolicy.
    /// Proven against Playwright 1.56 and Edge 159.
    /// </summary>
    public sealed class TargetFilter
    {
        public const long ProxyIdBase = 2000000000;
        static readonly HashSet<string> Guarded = new HashSet<string> {
            "Target.attachToTarget", "Target.activateTarget", "Target.closeTarget", "Target.getTargetInfo" };

        static readonly HashSet<string> OwnParts = new HashSet<string> { "iframe", "worker", "shared_worker", "service_worker", "worklet" };

        readonly ConcurrentDictionary<string, byte> allowed;
        readonly Action<string> onAdopted;
        readonly HashSet<string> hiddenSessions = new HashSet<string>();
        readonly HashSet<string> browserSessions = new HashSet<string>();
        readonly Dictionary<string, string> pending = new Dictionary<string, string>();   // "<sessionId>:<id>" -> method
        readonly List<byte[]> held = new List<byte[]>();
        int pendingCreates;
        long proxyId = ProxyIdBase;
        readonly object gate = new object();

        readonly bool pageSocket;      // the connection is one page's own, not the browser's

        public TargetFilter(ConcurrentDictionary<string, byte> allowed, Action<string> onAdopted) : this(allowed, onAdopted, false) { }
        public TargetFilter(ConcurrentDictionary<string, byte> allowed, Action<string> onAdopted, bool pageSocket)
        {
            this.allowed = allowed; this.onAdopted = onAdopted; this.pageSocket = pageSocket;
        }

        bool BrowserLevel(string sessionId) { return sessionId == null ? !pageSocket : browserSessions.Contains(sessionId); }
        static string Key(string sessionId, long id) { return (sessionId ?? "") + ":" + id; }
        static byte[] Bytes(JsonNode n) { return Encoding.UTF8.GetBytes(n.ToJsonString()); }

        /// <summary>Top-level id / method / sessionId without materialising params or result.</summary>
        public static void Peek(byte[] data, out long id, out string method, out string sessionId)
        {
            id = -1; method = null; sessionId = null;
            var r = new Utf8JsonReader(data);
            if (!r.Read() || r.TokenType != JsonTokenType.StartObject) return;
            while (r.Read() && r.TokenType == JsonTokenType.PropertyName)
            {
                string name = r.GetString();
                r.Read();
                if (name == "id" && r.TokenType == JsonTokenType.Number) id = r.GetInt64();
                else if (name == "method" && r.TokenType == JsonTokenType.String) method = r.GetString();
                else if (name == "sessionId" && r.TokenType == JsonTokenType.String) sessionId = r.GetString();
                else r.Skip();
            }
        }

        bool Visible(JsonNode info)
        {
            string id = (string)info["targetId"], type = (string)info["type"], opener = (string)info["openerId"];
            if (type == "browser") return true;
            if (id != null && allowed.ContainsKey(id)) return true;
            if (type == "page" && opener != null && allowed.ContainsKey(opener)) { Adopt(id); return true; }
            return false;
        }

        void Adopt(string id)
        {
            if (id != null && allowed.TryAdd(id, 0) && onAdopted != null) onAdopted(id);
        }

        // An attach or discovery event for an unknown, opener-less page while a createTarget is in flight
        // may be the tab being created: Edge sends its attach BEFORE the createTarget reply.
        bool MaybeCreated(JsonNode info)
        {
            return pendingCreates > 0 && (string)info["type"] == "page" && info["openerId"] == null;
        }

        public List<Outgoing> FromClient(byte[] data)
        {
            lock (gate)
            {
                var o = new List<Outgoing>();
                CommandPolicy.RequireUnambiguous(data);
                long id; string method, sessionId;
                Peek(data, out id, out method, out sessionId);
                string refused = CommandPolicy.Check(method, ref data);
                if (refused == null && method != null && method.StartsWith("Target.", StringComparison.Ordinal))
                {
                    string target = (string)JsonNode.Parse(data)["params"]?["targetId"];
                    if (Guarded.Contains(method) && target != null && !allowed.ContainsKey(target))
                        refused = "No target with given id found (hidden by coder broker)";
                    else
                    {
                        if (method == "Target.createTarget") pendingCreates++;
                        if (method == "Target.createTarget" || method == "Target.getTargets" || method == "Target.attachToBrowserTarget")
                            pending[Key(sessionId, id)] = method;
                    }
                }
                if (refused != null)
                {
                    var err = new JsonObject { ["id"] = id, ["error"] = new JsonObject { ["code"] = -32000, ["message"] = refused } };
                    if (sessionId != null) err["sessionId"] = sessionId;
                    o.Add(new Outgoing(Dest.Client, Bytes(err)));
                    return o;
                }
                o.Add(new Outgoing(Dest.Edge, data));
                return o;
            }
        }

        public List<Outgoing> FromEdge(byte[] data)
        {
            lock (gate)
            {
                var o = new List<Outgoing>();
                Route(data, o);
                return o;
            }
        }

        void Hide(string sessionId, bool waiting, string parent, List<Outgoing> o)
        {
            hiddenSessions.Add(sessionId);
            if (waiting)
                o.Add(new Outgoing(Dest.Edge, Bytes(new JsonObject {
                    ["id"] = ++proxyId, ["method"] = "Runtime.runIfWaitingForDebugger", ["sessionId"] = sessionId })));
            var detach = new JsonObject { ["id"] = ++proxyId, ["method"] = "Target.detachFromTarget", ["params"] = new JsonObject { ["sessionId"] = sessionId } };
            if (parent != null) detach["sessionId"] = parent;
            o.Add(new Outgoing(Dest.Edge, Bytes(detach)));
        }

        void Route(byte[] data, List<Outgoing> o)
        {
            long id; string method, sessionId;
            Peek(data, out id, out method, out sessionId);

            if (id >= ProxyIdBase) return;                                           // reply to the proxy's own command
            if (sessionId != null && hiddenSessions.Contains(sessionId)) return;     // anything on a hidden session

            bool child = !BrowserLevel(sessionId);
            string m;
            if (id >= 0 && pending.TryGetValue(Key(sessionId, id), out m))
            {
                pending.Remove(Key(sessionId, id));
                var msg = JsonNode.Parse(data);
                if (m == "Target.createTarget")
                {
                    pendingCreates--;
                    Adopt((string)msg["result"]?["targetId"]);
                    var release = held.ToArray();
                    held.Clear();
                    foreach (var h in release) Route(h, o);                         // allowed ones forward, others hide
                }
                else if (m == "Target.attachToBrowserTarget")
                {
                    string bs = (string)msg["result"]?["sessionId"];
                    if (bs != null) browserSessions.Add(bs);
                }
                else if (m == "Target.getTargets" && msg["result"]?["targetInfos"] is JsonArray list)
                {
                    for (int i = list.Count - 1; i >= 0; i--) if (!Visible(list[i])) list.RemoveAt(i);
                    o.Add(new Outgoing(Dest.Client, Bytes(msg)));
                    return;
                }
                o.Add(new Outgoing(Dest.Client, data));
                return;
            }

            if (method != null && method.StartsWith("Target.", StringComparison.Ordinal))
            {
                var msg = JsonNode.Parse(data);
                var p = msg["params"];
                switch (method)
                {
                    case "Target.attachedToTarget":
                        {
                            var info = p["targetInfo"];
                            if ((string)info["type"] == "browser") browserSessions.Add((string)p["sessionId"]);
                            if (Visible(info)) break;
                            // A page's own frames and workers. Its session cannot have attached to anyone else's: that is guarded.
                            if (child && OwnParts.Contains((string)info["type"] ?? "")) break;
                            if (MaybeCreated(info)) { held.Add(data); return; }
                            Hide((string)p["sessionId"], (bool?)p["waitingForDebugger"] == true, child ? sessionId : null, o);
                            return;
                        }
                    case "Target.targetCreated":
                    case "Target.targetInfoChanged":
                        {
                            var info = p["targetInfo"];
                            if (Visible(info)) break;
                            if (MaybeCreated(info)) { held.Add(data); return; }
                            return;
                        }
                    case "Target.targetDestroyed":
                    case "Target.targetCrashed":
                        if (!allowed.ContainsKey((string)p["targetId"] ?? "")) return;
                        break;
                    case "Target.detachedFromTarget":
                        if (p["sessionId"] != null && hiddenSessions.Contains((string)p["sessionId"])) return;
                        break;
                }
            }
            o.Add(new Outgoing(Dest.Client, data));
        }
    }

    // ======================================================================= runtime ==

    public sealed class BrokerError : Exception
    {
        public int Status; public string Code;
        public BrokerError(int status, string code, string message) : base(message) { Status = status; Code = code; }
    }

    // ===================================================================== transport ==

    /// <summary>
    /// One request on its own connection. Strict on purpose: anything two parsers could read
    /// differently (repeated security headers, chunked bodies, folded lines, bare CR or LF, escapes or
    /// dot segments in the path) is refused before the broker's own checks see it.
    /// </summary>
    public sealed class HttpExchange
    {
        static readonly HashSet<string> Single = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
            "Host", "Origin", "Authorization", "X-Coder-Container", "Content-Length" };
        static readonly System.Text.RegularExpressions.Regex Token = new System.Text.RegularExpressions.Regex("^[!#$%&'*+.^_`|~0-9A-Za-z-]+\\z");
        static readonly System.Text.RegularExpressions.Regex PlainPath = new System.Text.RegularExpressions.Regex("^/[A-Za-z0-9/_.-]*\\z");

        readonly Dictionary<string, string> headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        readonly Stream stream;
        long unread;            // body bytes not read yet
        bool answered;

        public string Method { get; private set; }
        public string RawTarget { get; private set; }
        /// <summary>The target without its query string.</summary>
        public string Path { get; private set; }

        internal HttpExchange(Stream stream) { this.stream = stream; }

        static BrokerError Bad(string what) { return new BrokerError(400, "bad-request", what); }

        /// <summary>Request line and headers, without the final blank line. Throws BrokerError on anything irregular.</summary>
        internal void Parse(string head)
        {
            var lines = head.Split(new[] { "\r\n" }, StringSplitOptions.None);
            foreach (var l in lines) if (l.IndexOf('\r') >= 0 || l.IndexOf('\n') >= 0 || l.IndexOf('\0') >= 0) throw Bad("malformed line");
            var first = lines[0].Split(' ');
            if (first.Length != 3 || !Token.IsMatch(first[0]) || first[2] != "HTTP/1.1") throw Bad("malformed request line");
            Method = first[0];
            RawTarget = first[1];
            int q = RawTarget.IndexOf('?');
            Path = q < 0 ? RawTarget : RawTarget.Substring(0, q);
            if (!PlainPath.IsMatch(Path) || Path.Split('/').Any(p => p == "." || p == "..")) throw Bad("malformed path");
            for (int i = 1; i < lines.Length; i++)
            {
                int colon = lines[i].IndexOf(':');
                if (colon < 1 || !Token.IsMatch(lines[i].Substring(0, colon))) throw Bad("malformed header");
                string name = lines[i].Substring(0, colon), value = lines[i].Substring(colon + 1).Trim(' ', '\t'), had;
                if (!headers.TryGetValue(name, out had)) headers[name] = value;
                else if (Single.Contains(name)) throw Bad("repeated " + name + " header");
                else headers[name] = had + ", " + value;
            }
            if (Header("Transfer-Encoding") != null) throw new BrokerError(501, "transfer-encoding", "Transfer-Encoding is not supported; send Content-Length");
            string length = Header("Content-Length");
            if (length != null && (length.Length == 0 || length.Length > 15 || !length.All(c => c >= '0' && c <= '9'))) throw Bad("invalid Content-Length");
            unread = length == null ? 0 : long.Parse(length);
        }

        /// <summary>A header's value, or null. Repeats of a header that may repeat are joined with a comma.</summary>
        public string Header(string name) { string v; return headers.TryGetValue(name, out v) ? v : null; }

        bool Lists(string name, string token)
        {
            return (Header(name) ?? "").Split(',').Any(t => t.Trim().Equals(token, StringComparison.OrdinalIgnoreCase));
        }

        public bool IsWebSocketRequest { get { return Method == "GET" && Lists("Upgrade", "websocket") && Lists("Connection", "Upgrade"); } }

        public string ReadBody(int max)
        {
            if (unread > max) throw new BrokerError(413, "too-large", "request body over " + max / 1024 + " KiB");
            var b = new byte[unread];
            int have = 0;
            while (have < b.Length)
            {
                int n = stream.Read(b, have, b.Length - have);
                if (n <= 0) throw Bad("the body is shorter than Content-Length");
                have += n; unread -= n;
            }
            return Encoding.UTF8.GetString(b);
        }

        /// <summary>Sends the response. Only the first call does anything, and none after a WebSocket upgrade.</summary>
        public void Json(int status, JsonNode body)
        {
            if (answered) return;
            answered = true;
            var b = Encoding.UTF8.GetBytes(body.ToJsonString());
            var head = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + " " + (HttpStatusCode)status +
                "\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: " + b.Length + "\r\nConnection: close\r\n\r\n");
            var all = new byte[head.Length + b.Length];
            head.CopyTo(all, 0); b.CopyTo(all, head.Length);
            try { stream.Write(all, 0, all.Length); stream.Flush(); } catch (Exception) { }
        }

        public async Task<WebSocket> AcceptWebSocketAsync(TimeSpan keepAlive)
        {
            string key = Header("Sec-WebSocket-Key") ?? "";
            var raw = new byte[24]; int n;
            if (!IsWebSocketRequest || Header("Sec-WebSocket-Version") != "13" || !Convert.TryFromBase64String(key, raw, out n) || n != 16)
                throw new BrokerError(400, "websocket-required", "not a valid WebSocket upgrade");
            string accept;
            using (var sha = SHA1.Create())
                accept = Convert.ToBase64String(sha.ComputeHash(Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
            answered = true;
            var b = Encoding.ASCII.GetBytes("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n");
            await stream.WriteAsync(b, 0, b.Length);
            return WebSocket.CreateFromStream(stream, true, null, keepAlive);
        }
    }

    /// <summary>A network stream that first returns the bytes read past the headers: they belong to the body or the WebSocket.</summary>
    sealed class PrefixedStream : Stream
    {
        readonly Stream inner; readonly byte[] prefix; int at;
        public PrefixedStream(byte[] prefix, Stream inner) { this.prefix = prefix; this.inner = inner; }

        int Take(Span<byte> to)
        {
            int n = Math.Min(to.Length, prefix.Length - at);
            prefix.AsSpan(at, n).CopyTo(to);
            at += n;
            return n;
        }
        public override int Read(byte[] buffer, int offset, int count)
        {
            return at < prefix.Length ? Take(buffer.AsSpan(offset, count)) : inner.Read(buffer, offset, count);
        }
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default(CancellationToken))
        {
            return at < prefix.Length ? new ValueTask<int>(Take(buffer.Span)) : inner.ReadAsync(buffer, ct);
        }
        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken ct)
        {
            return ReadAsync(new Memory<byte>(buffer, offset, count), ct).AsTask();
        }
        public override void Write(byte[] buffer, int offset, int count) { inner.Write(buffer, offset, count); }
        public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken ct) { return inner.WriteAsync(buffer, offset, count, ct); }
        public override ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken ct = default(CancellationToken)) { return inner.WriteAsync(buffer, ct); }
        public override void Flush() { inner.Flush(); }
        public override Task FlushAsync(CancellationToken ct) { return inner.FlushAsync(ct); }
        protected override void Dispose(bool disposing) { if (disposing) inner.Dispose(); base.Dispose(disposing); }
        public override bool CanRead { get { return true; } }
        public override bool CanWrite { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }
    }

    /// <summary>
    /// HTTP/1.1 on 127.0.0.1, one request per connection. Not HttpListener: outside Windows that
    /// matches the Host header against its prefix and answers host.docker.internal with its own 404.
    /// </summary>
    public sealed class LoopbackServer
    {
        const int MaxHead = 16 * 1024, MaxSilent = 256, MaxDrain = 64 * 1024;
        static readonly TimeSpan HeadTimeout = TimeSpan.FromSeconds(10);
        readonly Func<HttpExchange, Task> handler;
        TcpListener listener;
        // Connections whose request has not arrived yet, oldest first. Past the limit the oldest is dropped, not
        // the newest: a real request arrives at once, so whoever opens silent ones only crowds out their own.
        readonly LinkedList<TcpClient> silent = new LinkedList<TcpClient>();
        volatile bool stopped;

        public LoopbackServer(Func<HttpExchange, Task> handler) { this.handler = handler; }

        /// <summary>False when the port is taken.</summary>
        public bool TryStart(int port)
        {
            var l = new TcpListener(IPAddress.Loopback, port) { ExclusiveAddressUse = true };
            try { l.Start(); }
            catch (SocketException) { try { l.Stop(); } catch (Exception) { } return false; }
            listener = l;
            _ = Task.Run(AcceptLoop);
            return true;
        }

        public void Stop() { stopped = true; if (listener != null) listener.Stop(); }

        async Task AcceptLoop()
        {
            while (!stopped)
            {
                TcpClient c;
                try { c = await listener.AcceptTcpClientAsync(); }
                catch (Exception) { if (stopped) return; await Task.Delay(50); continue; }   // e.g. out of file handles
                var node = new LinkedListNode<TcpClient>(c);
                TcpClient drop = null;
                lock (silent)
                {
                    silent.AddLast(node);
                    if (silent.Count > MaxSilent) { drop = silent.First.Value; silent.RemoveFirst(); }
                }
                if (drop != null) drop.Dispose();
                _ = Task.Run(async () =>
                {
                    try { await Serve(c, node); }
                    catch (Exception) { }
                    finally { Arrived(node); c.Dispose(); }
                });
            }
        }

        void Arrived(LinkedListNode<TcpClient> node) { lock (silent) if (node.List != null) silent.Remove(node); }

        async Task Serve(TcpClient c, LinkedListNode<TcpClient> node)
        {
            c.NoDelay = true;
            c.ReceiveTimeout = c.SendTimeout = 10000;      // synchronous body reads and responses
            var net = c.GetStream();
            var buf = new byte[MaxHead + 4];
            int have = 0, end = -1;
            using (var cts = new CancellationTokenSource(HeadTimeout))
                while (end < 0 && have < buf.Length)
                {
                    int n = await net.ReadAsync(new Memory<byte>(buf, have, buf.Length - have), cts.Token);
                    if (n == 0) return;
                    int from = Math.Max(0, have - 3);
                    have += n;
                    int i = buf.AsSpan(from, have - from).IndexOf(new byte[] { 13, 10, 13, 10 });
                    if (i >= 0) end = from + i;
                }
            Arrived(node);
            int rest = end < 0 ? have : end + 4;
            var x = new HttpExchange(new PrefixedStream(buf.AsSpan(rest, have - rest).ToArray(), net));
            try
            {
                if (end < 0) throw new BrokerError(431, "headers-too-large", "request headers over 16 KiB");
                x.Parse(Encoding.Latin1.GetString(buf, 0, end));
            }
            catch (BrokerError e)
            {
                x.Json(e.Status, new JsonObject { ["error"] = e.Code, ["message"] = e.Message });
                await Drain(c, net);
                return;
            }
            await handler(x);
            await Drain(c, net);
        }

        // Closing a socket that still holds unread input resets it, and the client may lose the response.
        static async Task Drain(TcpClient c, NetworkStream net)
        {
            c.Client.Shutdown(SocketShutdown.Send);
            var b = new byte[4096];
            int total = 0, n;
            using (var cts = new CancellationTokenSource(1000))
                while (total < MaxDrain && (n = await net.ReadAsync(new Memory<byte>(b), cts.Token)) > 0) total += n;
        }
    }

    public sealed class TargetSummary { public string Id, Type, Url, Title; }

    /// <summary>
    /// One Edge process with a dedicated profile. Its CDP port is one that browsers refuse to load
    /// (Chromium's restricted ports), so no page in it can read the unfiltered /json/list. The broker
    /// talks to it over short-lived browser-level WebSockets; containers reach it only through the
    /// filtering proxy.
    /// </summary>
    public sealed class BrowserInstance
    {
        public readonly string Key, ProfileDir, BrowserPath;
        public Process Proc; public int EdgePort; public string BrowserWsPath; public string Version;
        readonly object launchLock = new object();
        static readonly HttpClient Http = new HttpClient(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(5) };

        public BrowserInstance(string key, string profileDir, string browserPath) { Key = key; ProfileDir = profileDir; BrowserPath = browserPath; }

        // Measured on Edge 159, and checked by LiveTests: ERR_UNSAFE_PORT for any host name. Published lists differ
        // (4190 and 6679 do load). Ports a Mac or PC may serve itself (NFS, X11) are left out.
        public static readonly int[] RestrictedPorts = { 6665, 6666, 6667, 6668, 6669, 6697, 10080, 6566, 4045, 3659, 5060, 5061, 1719, 1720, 1723 };
        static readonly ConcurrentDictionary<int, byte> Reserved = new ConcurrentDictionary<int, byte>();
        volatile bool closed;

        static int Reserve()
        {
            int from = RandomNumberGenerator.GetInt32(RestrictedPorts.Length);
            for (int i = 0; i < RestrictedPorts.Length; i++)
            {
                int p = RestrictedPorts[(from + i) % RestrictedPorts.Length];
                byte _;
                if (!Reserved.TryAdd(p, 0)) continue;
                var l = new TcpListener(IPAddress.Loopback, p) { ExclusiveAddressUse = true };
                try { l.Start(); l.Stop(); return p; }
                catch (SocketException) { Reserved.TryRemove(p, out _); }
            }
            throw new BrokerError(503, "no-debugging-port", "no debugging port is free: " + RestrictedPorts.Length + " browser windows can be open at once");
        }

        void Release() { byte _; Reserved.TryRemove(EdgePort, out _); EdgePort = 0; }

        public bool Alive()
        {
            // Without its process, whatever answers on the port is somebody else's browser.
            if (EdgePort <= 0 || Proc == null || Proc.HasExited) return false;
            try
            {
                using (var cts = new CancellationTokenSource(1500))
                    return Http.GetAsync("http://127.0.0.1:" + EdgePort + "/json/version", cts.Token).Result.IsSuccessStatusCode;
            }
            catch (Exception) { return false; }
        }

        /// <summary>Starts Edge if it is not answering: the user may have closed the window.</summary>
        public void Ensure()
        {
            lock (launchLock)
            {
                if (closed) throw new BrokerError(503, "shutting-down", "the browser broker is shutting down");
                if (Alive()) return;
                // Slow is not gone: a second launch would only hand over to this one, and lose its port.
                if (EdgePort > 0 && !Proc.HasExited)
                {
                    var patience = DateTime.UtcNow.AddSeconds(10);
                    while (!Proc.HasExited)
                    {
                        if (Alive()) return;
                        if (DateTime.UtcNow > patience) throw new BrokerError(503, "browser-not-answering", "the browser is running but does not answer");
                        Thread.Sleep(100);
                    }
                }
                Directory.CreateDirectory(ProfileDir);
                if (EdgePort > 0) Release();
                // Another broker (another user's, say) can take the port between the probe and the launch.
                for (int attempt = 1; !Launch(); attempt++)
                    if (attempt == 4) throw new BrokerError(503, "browser-start-failed", "other programs keep taking the browser's debugging port");
                try { Version = (string)JsonNode.Parse(Http.GetStringAsync("http://127.0.0.1:" + EdgePort + "/json/version").Result)["Browser"]; }
                catch (Exception) { Version = null; }
            }
        }

        /// <summary>Starts the browser on a restricted port. False when something else got that port first.</summary>
        bool Launch()
        {
            int port = Reserve();
            bool ours = false;
            try
            {
                var psi = new ProcessStartInfo(BrowserPath) { UseShellExecute = false };
                foreach (var a in new[] { "--user-data-dir=" + ProfileDir, "--remote-debugging-port=" + port, "--no-first-run", "--no-default-browser-check", "about:blank" })
                    psi.ArgumentList.Add(a);
                Proc = Process.Start(psi);
                string ws = null;
                // A browser's first start on a slow machine takes well over 15 s, and killing it would make the next one as slow.
                var deadline = DateTime.UtcNow.AddSeconds(45);
                while (ws == null && !closed && DateTime.UtcNow < deadline && !Proc.HasExited)
                {
                    try
                    {
                        using (var cts = new CancellationTokenSource(1000))
                            ws = (string)JsonNode.Parse(Http.GetStringAsync("http://127.0.0.1:" + port + "/json/version", cts.Token).Result)["webSocketDebuggerUrl"];
                    }
                    catch (AggregateException) { Thread.Sleep(100); }
                    catch (JsonException) { break; }
                }
                // A process that exits at once handed the profile to an Edge already running on it without CDP.
                if (Proc.HasExited) throw new BrokerError(409, "profile-in-use", "the profile " + ProfileDir + " is open in another browser process without remote debugging");
                if (ws != null)
                {
                    EdgePort = port;
                    BrowserWsPath = new Uri(ws).AbsolutePath;
                    try
                    {
                        foreach (var p in (JsonArray)Cdp("SystemInfo.getProcessInfo", null)["processInfo"])
                            if ((string)p["type"] == "browser" && (int)p["id"] == Proc.Id) ours = true;
                    }
                    catch (Exception e) when (e is AggregateException || e is BrokerError || e is InvalidCastException || e is NullReferenceException) { }
                }
                if (ours) return true;
                try { Proc.Kill(true); Proc.WaitForExit(5000); } catch (Exception) { }
                if (ws == null) throw new BrokerError(503, "browser-start-failed", "the browser did not open its debugging port within 45 s");
                return false;
            }
            finally { if (!ours) { byte _; Reserved.TryRemove(port, out _); EdgePort = 0; } }
        }

        /// <summary>One browser-level CDP command over its own short-lived connection.</summary>
        public JsonNode Cdp(string method, JsonObject parameters, int timeoutMs = 10000)
        {
            using (var ws = new ClientWebSocket())
            using (var cts = new CancellationTokenSource(timeoutMs))
            {
                ws.Options.KeepAliveInterval = TimeSpan.Zero;
                ws.Options.Proxy = null;
                ws.ConnectAsync(new Uri("ws://127.0.0.1:" + EdgePort + BrowserWsPath), cts.Token).Wait();
                var msg = new JsonObject { ["id"] = 1, ["method"] = method, ["params"] = parameters ?? new JsonObject() };
                var b = Encoding.UTF8.GetBytes(msg.ToJsonString());
                ws.SendAsync(new ArraySegment<byte>(b), WebSocketMessageType.Text, true, cts.Token).Wait();
                var buf = new byte[1 << 16];
                while (true)
                {
                    var ms = new MemoryStream();
                    WebSocketReceiveResult r;
                    do { r = ws.ReceiveAsync(new ArraySegment<byte>(buf), cts.Token).Result; ms.Write(buf, 0, r.Count); }
                    while (!r.EndOfMessage);
                    if (r.MessageType == WebSocketMessageType.Close) throw new BrokerError(502, "cdp-closed", method + ": connection closed");
                    var reply = JsonNode.Parse(ms.ToArray());
                    if (reply["id"] != null && (long)reply["id"] == 1)
                    {
                        if (reply["error"] != null) throw new BrokerError(502, "cdp-error", method + ": " + (string)reply["error"]["message"]);
                        try { ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(1000); } catch (Exception) { }
                        return reply["result"];
                    }
                }
            }
        }

        public string CreateTarget(string url) { return (string)Cdp("Target.createTarget", new JsonObject { ["url"] = url })["targetId"]; }
        public void CloseTarget(string id) { Cdp("Target.closeTarget", new JsonObject { ["targetId"] = id }); }
        public void Activate(string id) { Cdp("Target.activateTarget", new JsonObject { ["targetId"] = id }); }

        public List<TargetSummary> PageTargets()
        {
            var list = new List<TargetSummary>();
            foreach (var t in (JsonArray)Cdp("Target.getTargets", null)["targetInfos"])
                if ((string)t["type"] == "page")
                    list.Add(new TargetSummary { Id = (string)t["targetId"], Type = "page", Url = (string)t["url"], Title = (string)t["title"] });
            return list;
        }

        /// <summary>For good: a request that is still being answered cannot start it again.</summary>
        public void Close()
        {
            closed = true;   // before the lock: a launch that holds it gives up
            lock (launchLock)
            {
                // A browser killed while it writes can lose the user's sign-ins, so a slow one gets time, and is
                // asked again. In all less than the 20 s `stop` waits and the 30 s launchd allows.
                try
                {
                    var until = DateTime.UtcNow.AddSeconds(14);
                    while (Proc != null && EdgePort > 0 && !Proc.HasExited && DateTime.UtcNow < until)
                    {
                        try { Cdp("Browser.close", null, 2000); } catch (Exception) { }
                        Proc.WaitForExit(1000);
                    }
                    if (Proc != null && !Proc.HasExited) { Proc.Kill(true); Proc.WaitForExit(3000); }
                }
                catch (Exception) { }
                Release();
            }
        }
    }

    public sealed class BrokerSession { public string SessionId, TargetId, Label; public DateTime CreatedAt; }

    /// <summary>Per container: its allow-list (shared with every filter on its connections), sessions and harness tabs.</summary>
    public sealed class ContainerState
    {
        public string Name, Hash; public int HarnessPort, Sockets;
        public readonly ConcurrentDictionary<string, byte> Allowed = new ConcurrentDictionary<string, byte>();
        public readonly ConcurrentDictionary<string, BrokerSession> Sessions = new ConcurrentDictionary<string, BrokerSession>();
        public readonly ConcurrentDictionary<string, byte> HarnessTargets = new ConcurrentDictionary<string, byte>();
    }

    public sealed class BrokerOptions
    {
        public int Port = 19220; public int PortTries = 20;
        public string Master, StateDirectory, BrowserPath, LogPath;
        public string Mode = "project";                       // project | shared
        public Func<string, string> Inspect;
        public int CleanupSeconds = 60;
        public string PolicyBlocked;                          // detail when Edge policy forbids CDP, else null
        public string[] SiteBlocklist = new string[0];
    }

    public sealed class BrokerServer
    {
        const int MaxBody = 16 * 1024, MaxSockets = 64;
        readonly BrokerOptions o;
        readonly ContainerResolver resolver;
        readonly RateLimiter limiter = new RateLimiter(30, TimeSpan.FromSeconds(10));
        readonly ConcurrentDictionary<string, BrowserInstance> instances = new ConcurrentDictionary<string, BrowserInstance>();
        readonly ConcurrentDictionary<string, ContainerState> containers = new ConcurrentDictionary<string, ContainerState>();
        readonly ManualResetEventSlim stopping = new ManualResetEventSlim(false);
        readonly object logLock = new object();
        static readonly HttpClient Http = new HttpClient(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(10) };
        LoopbackServer listener;
        public int BoundPort { get; private set; }

        public BrokerServer(BrokerOptions options)
        {
            o = options;
            resolver = new ContainerResolver(o.Inspect, TimeSpan.FromSeconds(60));
        }

        // ------------------------------------------------------------------ lifecycle --

        /// <summary>Binds the first free port from options.Port; returns it.</summary>
        public int Start()
        {
            // Requests wait for a browser to start on pool threads; /health must still be answered meanwhile.
            int workers, io;
            ThreadPool.GetMinThreads(out workers, out io);
            ThreadPool.SetMinThreads(Math.Max(workers, 64), io);
            for (int i = 0; i < o.PortTries; i++)
            {
                var l = new LoopbackServer(Handle);
                if (l.TryStart(o.Port + i)) { listener = l; BoundPort = o.Port + i; break; }
            }
            if (listener == null) throw new BrokerError(500, "no-port", "no free port in " + o.Port + "-" + (o.Port + o.PortTries - 1));
            Log("listening 127.0.0.1:" + BoundPort + " mode=" + o.Mode + (o.PolicyBlocked != null ? " policy-blocked" : ""));
            return BoundPort;
        }

        /// <summary>Serves until POST /v1/admin/shutdown, then closes the browsers it started.</summary>
        public void Run()
        {
            var cleanup = new Timer(_ => { try { CleanupOnce(); } catch (Exception e) { Log("cleanup error " + e.GetType().Name + ": " + e.Message); } },
                                    null, o.CleanupSeconds * 1000, o.CleanupSeconds * 1000);
            stopping.Wait();
            cleanup.Dispose();
            Log("shutting down");
            // No new requests, then every browser at once: launchd gives a stopping job limited time.
            try { listener.Stop(); } catch (Exception) { }
            Task.WaitAll(instances.Values.Select(inst => Task.Run(() => inst.Close())).ToArray());
        }

        /// <summary>Makes Run return, as POST /v1/admin/shutdown does.</summary>
        public void Stop() { stopping.Set(); }

        // -------------------------------------------------------------------- helpers --

        void Log(string line)
        {
            if (o.LogPath == null) return;
            lock (logLock)
            {
                try
                {
                    var fi = new FileInfo(o.LogPath);
                    if (fi.Exists && fi.Length > 5 * 1024 * 1024) File.Move(o.LogPath, o.LogPath + ".1", true);
                    File.AppendAllText(o.LogPath, DateTime.UtcNow.ToString("o") + " " + line + Environment.NewLine);
                }
                catch (IOException) { }
            }
        }

        /// <summary>Path with ids replaced, for the log: never a query string, never a token.</summary>
        static string Template(string path)
        {
            var parts = path.Split('/');
            for (int i = 0; i < parts.Length; i++)
            {
                if (i > 0 && (parts[i - 1] == "sessions" || parts[i - 1] == "browser" || parts[i - 1] == "page" || parts[i - 1] == "containers" || parts[i - 1] == "cdp" || parts[i - 1] == "close" || parts[i - 1] == "activate"))
                    parts[i] = "{id}";
            }
            return string.Join("/", parts);
        }

        static JsonObject Err(string code, string message) { return new JsonObject { ["error"] = code, ["message"] = message }; }

        static JsonObject ParseObject(string body)
        {
            if (string.IsNullOrWhiteSpace(body)) return new JsonObject();
            try { return JsonNode.Parse(body) as JsonObject ?? throw new BrokerError(400, "bad-json", "body must be a JSON object"); }
            catch (JsonException) { throw new BrokerError(400, "bad-json", "body is not valid JSON"); }
        }

        BrowserInstance InstanceFor(ContainerState c)
        {
            if (o.BrowserPath == null) throw new BrokerError(503, "no-browser", "neither Edge nor Chrome was found on the host");
            string key = o.Mode == "shared" ? "shared" : c.Hash;
            var inst = instances.GetOrAdd(key, k => new BrowserInstance(k, Path.Combine(o.StateDirectory, "profiles", k), o.BrowserPath));
            // After the add: Run closes every instance that was added before stopping was set.
            if (stopping.IsSet) throw new BrokerError(503, "shutting-down", "the browser broker is shutting down");
            inst.Ensure();
            return inst;
        }

        ContainerState Container(string name, bool fresh)
        {
            var info = resolver.Resolve(name, DateTime.UtcNow, fresh);
            if (info == null) throw new BrokerError(404, "unknown-container", name + " is not a running coder container");
            var c = containers.GetOrAdd(name, n => new ContainerState { Name = n });
            c.Hash = info.Hash; c.HarnessPort = info.HarnessPort;
            return c;
        }

        BrokerSession Register(ContainerState c, string targetId, string label)
        {
            c.Allowed.TryAdd(targetId, 0);
            foreach (var existing in c.Sessions.Values) if (existing.TargetId == targetId) return existing;
            var s = new BrokerSession { SessionId = Tokens.NewMasterToken().Substring(0, 16), TargetId = targetId, Label = label, CreatedAt = DateTime.UtcNow };
            c.Sessions[s.SessionId] = s;
            return s;
        }

        /// <summary>Drops sessions whose tab is gone (closed by the user, or by the agent).</summary>
        void Prune(ContainerState c, BrowserInstance inst)
        {
            var live = new HashSet<string>(inst.PageTargets().Select(t => t.Id));
            foreach (var s in c.Sessions.Values.ToList())
                if (!live.Contains(s.TargetId)) { BrokerSession _; c.Sessions.TryRemove(s.SessionId, out _); byte __; c.Allowed.TryRemove(s.TargetId, out __); }
            foreach (var h in c.HarnessTargets.Keys.ToList()) if (!live.Contains(h)) { byte _; c.HarnessTargets.TryRemove(h, out _); }
        }

        static JsonObject SessionJson(BrokerSession s)
        {
            return new JsonObject { ["sessionId"] = s.SessionId, ["targetId"] = s.TargetId, ["label"] = s.Label, ["createdAt"] = s.CreatedAt.ToString("o") };
        }

        /// <summary>Closes a container's agent tabs and forgets its sessions; the window and harness tab stay.</summary>
        void Forget(ContainerState c)
        {
            BrowserInstance inst;
            string key = o.Mode == "shared" ? "shared" : c.Hash;
            instances.TryGetValue(key ?? "", out inst);
            foreach (var s in c.Sessions.Values.ToList())
            {
                if (inst != null && inst.Alive()) { try { inst.CloseTarget(s.TargetId); } catch (Exception) { } }
                BrokerSession _; c.Sessions.TryRemove(s.SessionId, out _);
            }
            c.Allowed.Clear();
            Log("forgot container " + c.Name);
        }

        public void CleanupOnce()
        {
            foreach (var c in containers.Values.ToList())
            {
                if (c.Sessions.IsEmpty) continue;
                var info = resolver.Resolve(c.Name, DateTime.UtcNow, true);
                if (info == null) { Forget(c); continue; }
                BrowserInstance inst;
                if (instances.TryGetValue(o.Mode == "shared" ? "shared" : c.Hash, out inst) && inst.Alive())
                    try { Prune(c, inst); } catch (Exception) { }
            }
        }

        // ---------------------------------------------------------------------- routing --

        async Task Handle(HttpExchange ctx)
        {
            string path = ctx.Path, method = ctx.Method;
            string host = ctx.Header("Host");
            int status = 500; string who = "-";
            try
            {
                var g = Gate.Check(method, ctx.RawTarget, host, ctx.Header("Origin"), ctx.Header("Authorization"), ctx.Header("X-Coder-Container"), BoundPort, o.Master);
                who = g.Container ?? g.Role ?? "-";
                if (g.Status != 200) { status = g.Status; ctx.Json(status, Err("refused", g.Reason)); return; }
                if (g.Role != "public" && !limiter.Allow(g.Role == "admin" ? "admin" : g.Container, DateTime.UtcNow))
                {
                    status = 429; ctx.Json(status, Err("rate-limited", "more than 30 requests in 10 s")); return;
                }
                if (g.Role == "public") status = Health(ctx);
                else if (g.Role == "admin") status = Admin(ctx, method, path);
                else if (path.StartsWith("/cdp/", StringComparison.Ordinal)) status = await Cdp(ctx, g.Container, path, host);
                else status = Sessions(ctx, g.Container, method, path, host);
            }
            catch (Exception e)
            {
                var be = e as BrokerError ?? (e is AggregateException ae ? ae.Flatten().InnerExceptions.OfType<BrokerError>().FirstOrDefault() : null);
                status = be != null ? be.Status : 500;
                ctx.Json(status, Err(be != null ? be.Code : "internal", be != null ? be.Message : e.GetType().Name + ": " + e.Message));
            }
            finally { Log(method + " " + Template(path) + " " + who + " " + status); }
        }

        int Health(HttpExchange ctx)
        {
            var h = new JsonObject { ["ok"] = true, ["version"] = 1 };
            if (o.PolicyBlocked != null) { h["ok"] = false; h["reason"] = "policy"; h["detail"] = o.PolicyBlocked; }
            else if (o.BrowserPath == null) { h["ok"] = false; h["reason"] = "no-browser"; }
            ctx.Json(200, h);
            return 200;
        }

        void RequireUsable()
        {
            if (o.PolicyBlocked != null) throw new BrokerError(503, "policy", o.PolicyBlocked);
        }

        // The container can read whatever its tab shows.
        static void RequireWebUrl(string url)
        {
            if (!CommandPolicy.AllowedUrl(url)) throw new BrokerError(400, "bad-url", "only http, https, data and about:blank URLs can be opened");
        }

        int Sessions(HttpExchange ctx, string name, string method, string path, string host)
        {
            if (path == "/v1/sessions" && method == "POST")
            {
                RequireUsable();
                var body = ParseObject(ctx.ReadBody(MaxBody));
                RequireWebUrl((string)body["url"]);
                var c = Container(name, false);
                var inst = InstanceFor(c);
                BrokerSession s = null;
                if ((bool?)body["reuse"] == true)
                {
                    Prune(c, inst);
                    s = c.Sessions.Values.OrderByDescending(x => x.CreatedAt).FirstOrDefault();
                }
                if (s == null)
                {
                    string url = (string)body["url"] ?? "about:blank";
                    s = Register(c, inst.CreateTarget(url), (string)body["label"] ?? "session");
                }
                var r = SessionJson(s);
                r["cdpEndpoint"] = "http://" + host + "/cdp/" + name;
                r["browser"] = inst.Version;
                r["mode"] = o.Mode;
                if (o.SiteBlocklist.Length > 0) r["policyWarning"] = "Edge blocks DevTools on: " + string.Join(", ", o.SiteBlocklist);
                ctx.Json(200, r);
                return 200;
            }
            if (path == "/v1/sessions" && method == "GET")
            {
                var c = Container(name, false);
                BrowserInstance inst;
                bool alive = instances.TryGetValue(o.Mode == "shared" ? "shared" : c.Hash, out inst) && inst.Alive();
                if (alive) Prune(c, inst);
                var arr = new JsonArray();
                foreach (var s in c.Sessions.Values.OrderBy(x => x.CreatedAt)) arr.Add(SessionJson(s));
                ctx.Json(200, new JsonObject {
                    ["sessions"] = arr,
                    ["browser"] = new JsonObject { ["alive"] = alive, ["version"] = alive ? inst.Version : null, ["mode"] = o.Mode } });
                return 200;
            }
            if (path.StartsWith("/v1/sessions/", StringComparison.Ordinal) && method == "DELETE")
            {
                var c = Container(name, false);
                string id = path.Substring("/v1/sessions/".Length);
                BrokerSession s;
                if (!c.Sessions.TryGetValue(id, out s)) throw new BrokerError(404, "unknown-session", "no such session for this container");
                BrowserInstance inst;
                if (instances.TryGetValue(o.Mode == "shared" ? "shared" : c.Hash, out inst) && inst.Alive())
                    try { inst.CloseTarget(s.TargetId); } catch (BrokerError) { }
                c.Sessions.TryRemove(id, out s);
                byte _; c.Allowed.TryRemove(s.TargetId, out _);
                ctx.Json(200, new JsonObject { ["closed"] = true });
                return 200;
            }
            throw new BrokerError(405, "method", method + " " + path + " is not supported");
        }

        int Admin(HttpExchange ctx, string method, string path)
        {
            if (path == "/v1/admin/status" && method == "GET")
            {
                var inst = new JsonArray();
                foreach (var i in instances.Values)
                    inst.Add(new JsonObject { ["key"] = i.Key, ["pid"] = i.Proc != null ? i.Proc.Id : 0, ["edgePort"] = i.EdgePort, ["browser"] = i.Version, ["alive"] = i.Alive() });
                var cs = new JsonArray();
                foreach (var c in containers.Values)
                {
                    var ss = new JsonArray(); foreach (var s in c.Sessions.Values) ss.Add(SessionJson(s));
                    var hs = new JsonArray(); foreach (var h in c.HarnessTargets.Keys) hs.Add(h);
                    cs.Add(new JsonObject { ["name"] = c.Name, ["hash"] = c.Hash, ["sessions"] = ss, ["harnessTargets"] = hs });
                }
                ctx.Json(200, new JsonObject { ["mode"] = o.Mode, ["policy"] = o.PolicyBlocked, ["instances"] = inst, ["containers"] = cs });
                return 200;
            }
            if (path == "/v1/admin/open" && method == "POST")
            {
                RequireUsable();
                var body = ParseObject(ctx.ReadBody(MaxBody));
                string name = (string)body["container"];
                if (!Gate.ValidContainerName(name)) throw new BrokerError(400, "bad-container", "container is required");
                RequireWebUrl((string)body["url"]);
                var c = Container(name, true);
                var inst = InstanceFor(c);
                bool harness = (bool?)body["harness"] == true;
                if (harness && c.HarnessPort <= 0) throw new BrokerError(404, "no-harness", name + " has no coder.harness.port label");
                string url = (string)body["url"];
                if (harness)
                {
                    // The wrapper passes the URL cdh web printed, which carries its access token. It must be
                    // this container's harness and nothing else: the tab is tagged as the harness.
                    string root = "http://127.0.0.1:" + c.HarnessPort + "/", alt = "http://localhost:" + c.HarnessPort + "/";
                    if (url == null) url = root;
                    else if (!url.StartsWith(root, StringComparison.OrdinalIgnoreCase) && !url.StartsWith(alt, StringComparison.OrdinalIgnoreCase))
                        throw new BrokerError(400, "not-harness", "a harness URL must start with " + root);
                }
                else if (url == null) url = "about:blank";
                string id = inst.CreateTarget(url);
                var r = new JsonObject { ["targetId"] = id };
                if (harness) c.HarnessTargets.TryAdd(id, 0);
                else r["sessionId"] = Register(c, id, "host").SessionId;
                try { inst.Activate(id); } catch (BrokerError) { }
                ctx.Json(200, r);
                return 200;
            }
            if (path.StartsWith("/v1/admin/containers/", StringComparison.Ordinal) && method == "DELETE")
            {
                ContainerState c;
                if (containers.TryGetValue(path.Substring("/v1/admin/containers/".Length), out c)) Forget(c);
                ctx.Json(200, new JsonObject { ["forgotten"] = c != null });
                return 200;
            }
            if (path == "/v1/admin/shutdown" && method == "POST")
            {
                ctx.Json(200, new JsonObject { ["ok"] = true });
                stopping.Set();
                return 200;
            }
            throw new BrokerError(404, "not-found", method + " " + path);
        }

        // ------------------------------------------------------------------------- cdp --

        async Task<int> Cdp(HttpExchange ctx, string name, string path, string host)
        {
            RequireUsable();
            var c = Container(name, false);
            var inst = InstanceFor(c);
            string prefix = "/cdp/" + name, rest = path.Substring(prefix.Length);
            string publicPrefix = host + prefix;

            if (rest == "/json/version" || rest == "/json/version/")
            {
                string body = await Http.GetStringAsync("http://127.0.0.1:" + inst.EdgePort + "/json/version");
                ctx.Json(200, JsonNode.Parse(Rewrite(body, inst.EdgePort, publicPrefix)));
                return 200;
            }
            if (rest == "/json" || rest == "/json/" || rest == "/json/list" || rest == "/json/list/")
            {
                var all = JsonNode.Parse(await Http.GetStringAsync("http://127.0.0.1:" + inst.EdgePort + "/json/list")) as JsonArray;
                var keep = new JsonArray();
                foreach (var t in all.ToList())
                    if (c.Allowed.ContainsKey((string)t["id"] ?? "")) keep.Add(JsonNode.Parse(Rewrite(t.ToJsonString(), inst.EdgePort, publicPrefix)));
                ctx.Json(200, keep);
                return 200;
            }
            if (rest.StartsWith("/json", StringComparison.Ordinal))
                throw new BrokerError(403, "not-proxied", "only /json/version and /json/list are available; open and close tabs through CDP or /v1/sessions");

            if (rest.StartsWith("/devtools/browser/", StringComparison.Ordinal) || rest.StartsWith("/devtools/page/", StringComparison.Ordinal))
            {
                bool browserLevel = rest.StartsWith("/devtools/browser/", StringComparison.Ordinal);
                if (!browserLevel && !c.Allowed.ContainsKey(rest.Substring("/devtools/page/".Length)))
                    throw new BrokerError(403, "hidden-target", "that page is not one of this container's tabs");
                if (!ctx.IsWebSocketRequest) throw new BrokerError(400, "websocket-required", "CDP endpoints need a WebSocket upgrade");
                if (Interlocked.Increment(ref c.Sockets) > MaxSockets)
                {
                    Interlocked.Decrement(ref c.Sockets);
                    throw new BrokerError(429, "too-many-connections", "more than " + MaxSockets + " open CDP connections");
                }
                try { await Pump(ctx, c, "ws://127.0.0.1:" + inst.EdgePort + rest, browserLevel); }
                finally { Interlocked.Decrement(ref c.Sockets); }
                return 101;
            }
            throw new BrokerError(404, "not-found", path);
        }

        static string Rewrite(string body, int edgePort, string publicPrefix)
        {
            return body.Replace("ws://127.0.0.1:" + edgePort + "/", "ws://" + publicPrefix + "/")
                       .Replace("127.0.0.1:" + edgePort + "/devtools", publicPrefix + "/devtools");
        }

        async Task Pump(HttpExchange ctx, ContainerState c, string upstream, bool browserLevel)
        {
            var edge = new ClientWebSocket();
            edge.Options.KeepAliveInterval = TimeSpan.Zero;
            edge.Options.Proxy = null;
            try { await edge.ConnectAsync(new Uri(upstream), CancellationToken.None); }
            catch (Exception e) { throw new BrokerError(502, "upstream", "browser refused the CDP connection: " + e.Message); }
            WebSocket client;
            try { client = await ctx.AcceptWebSocketAsync(TimeSpan.FromSeconds(30)); }
            catch (Exception) { edge.Abort(); throw; }
            var clientGate = new SemaphoreSlim(1, 1); var edgeGate = new SemaphoreSlim(1, 1);
            var filter = new TargetFilter(c.Allowed, id => Register(c, id, "agent"), !browserLevel);

            Func<List<Outgoing>, Task> send = async outs =>
            {
                foreach (var m in outs)
                {
                    var ws = m.To == Dest.Client ? client : (WebSocket)edge;
                    var g = m.To == Dest.Client ? clientGate : edgeGate;
                    await g.WaitAsync();
                    try { await ws.SendAsync(new ArraySegment<byte>(m.Data), WebSocketMessageType.Text, true, CancellationToken.None); }
                    finally { g.Release(); }
                }
            };
            var up = ReadMessages(client, data => send(filter.FromClient(data)));
            var down = ReadMessages(edge, data => send(filter.FromEdge(data)));
            await Task.WhenAny(up, down);
            try { edge.Abort(); } catch (Exception) { }
            try { client.Abort(); } catch (Exception) { }
        }

        static async Task ReadMessages(WebSocket from, Func<byte[], Task> onMessage)
        {
            var buf = new byte[1 << 16];
            var ms = new MemoryStream();
            try
            {
                while (from.State == WebSocketState.Open)
                {
                    var r = await from.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None);
                    if (r.MessageType == WebSocketMessageType.Close) return;
                    ms.Write(buf, 0, r.Count);
                    if (!r.EndOfMessage) continue;
                    var data = ms.ToArray();
                    ms.SetLength(0);
                    await onMessage(data);
                }
            }
            catch (WebSocketException) { }
            catch (OperationCanceledException) { }
        }
    }
}
