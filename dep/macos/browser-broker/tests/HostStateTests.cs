using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using CoderBroker;
using Xunit;

public sealed class HostStateTests : IDisposable
{
    readonly string root = Directory.CreateTempSubdirectory("coder-broker-").FullName;
    readonly List<Process> started = new();
    string Dir => Path.Combine(root, "state");

    public void Dispose()
    {
        foreach (var p in started) { if (!p.HasExited) p.Kill(true); p.Dispose(); }
        Directory.Delete(root, true);
    }

    const UnixFileMode OwnerFile = UnixFileMode.UserRead | UnixFileMode.UserWrite, OwnerDir = OwnerFile | UnixFileMode.UserExecute;
    static UnixFileMode Mode(string path) => File.GetUnixFileMode(path);

    Process Start(params string[] args)
    {
        var psi = new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "coder-browser-broker")) { RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in args) psi.ArgumentList.Add(a);
        var p = Process.Start(psi);
        started.Add(p);
        return p;
    }
    static int Exit(Process p) { Assert.True(p.WaitForExit(15000), "still running"); return p.ExitCode; }

    static string FreePort()
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try { return ((IPEndPoint)l.LocalEndpoint).Port.ToString(); } finally { l.Stop(); }
    }

    /// <summary>Starts `run` and waits until it has recorded its port.</summary>
    Process StartBroker(params string[] more)
    {
        var p = Start(new[] { "run", "--state-dir", Dir, "--port", FreePort() }.Concat(more).ToArray());
        var until = DateTime.UtcNow.AddSeconds(15);
        while (HostState.Read(Dir)?.pid != p.Id)
        {
            Assert.False(p.HasExited, "exited: " + (p.HasExited ? p.StandardError.ReadToEnd() : ""));
            Assert.True(DateTime.UtcNow < until, "no pid recorded");
            Thread.Sleep(50);
        }
        return p;
    }

    [Fact]
    public void First_start_creates_a_64_hex_token_in_a_0600_file()
    {
        var s = HostState.Initialize(Dir);
        Assert.Matches("^[0-9a-f]{64}$", s.masterToken);
        Assert.Equal(1, s.version);
        Assert.Equal(OwnerFile, Mode(Path.Combine(Dir, "broker.json")));
        Assert.Equal(OwnerDir, Mode(Dir));
    }

    [Fact]
    public void Existing_folder_is_tightened_to_0700()
    {
        Directory.CreateDirectory(Dir, OwnerDir | UnixFileMode.GroupRead | UnixFileMode.OtherRead | UnixFileMode.OtherExecute);
        HostState.Initialize(Dir);
        Assert.Equal(OwnerDir, Mode(Dir));
    }

    [Fact]
    public void Token_survives_a_second_initialize() { Assert.Equal(HostState.Initialize(Dir).masterToken, HostState.Initialize(Dir).masterToken); }

    [Fact]
    public void Rotate_replaces_the_token()
    {
        string old = HostState.Initialize(Dir).masterToken;
        Assert.Equal(0, Exit(Start("rotate", "--state-dir", Dir)));
        Assert.NotEqual(old, HostState.Read(Dir).masterToken);
    }

    [Theory]
    [InlineData("{")]
    [InlineData("null")]
    [InlineData("{\"masterToken\":\"short\"}")]
    public void A_damaged_state_file_is_replaced(string text)
    {
        Directory.CreateDirectory(Dir);
        File.WriteAllText(Path.Combine(Dir, "broker.json"), text);
        Assert.Null(HostState.Read(Dir));
        Assert.Equal(64, HostState.Initialize(Dir).masterToken.Length);
    }

    [Fact]
    public void SetRuntime_keeps_the_token()
    {
        string token = HostState.Initialize(Dir).masterToken;
        HostState.SetRuntime(Dir, 42, 19221);
        var s = HostState.Read(Dir);
        Assert.Equal((token, 42, 19221), (s.masterToken, s.pid, s.port));
        Assert.NotNull(s.startedAt);
    }

    [Fact]
    public void Eight_parallel_first_starts_agree_on_one_token()
    {
        var tokens = new string[8];
        var threads = Enumerable.Range(0, 8).Select(i => new Thread(() => tokens[i] = HostState.Initialize(Dir).masterToken)).ToList();
        threads.ForEach(t => t.Start());
        threads.ForEach(t => t.Join());
        Assert.Single(tokens.Distinct());
        Assert.Equal(tokens[0], HostState.Read(Dir).masterToken);
    }

    [Fact]
    public void Second_run_exits_3()
    {
        StartBroker();
        Assert.Equal(3, Exit(Start("run", "--state-dir", Dir, "--port", FreePort())));
    }

    [Fact]
    public void Rotate_exits_3_while_running_and_keeps_the_token()
    {
        StartBroker();
        string token = HostState.Read(Dir).masterToken;
        Assert.Equal(3, Exit(Start("rotate", "--state-dir", Dir)));
        Assert.Equal(token, HostState.Read(Dir).masterToken);
    }

    [Fact]
    public void Sigterm_stops_the_broker_with_exit_0()
    {
        var p = StartBroker();
        using (var kill = Process.Start("/bin/kill", new[] { "-TERM", p.Id.ToString() })) kill.WaitForExit();
        Assert.Equal(0, Exit(p));
        Assert.Contains("shutting down", File.ReadAllText(Path.Combine(Dir, "broker.log")));
    }

    [Fact]
    public async Task Log_and_profiles_are_owner_only()
    {
        // The browser exits at once, so opening a session fails, but only after its profile folder was made.
        string docker = Path.Combine(root, "docker");
        File.WriteAllText(docker, "#!/bin/sh\necho '[{\"State\":{\"Running\":true},\"Config\":{\"Labels\":{\"coder.managed\":\"1\",\"coder.hash\":\"h\"}}}]'\n");
        File.SetUnixFileMode(docker, OwnerDir);
        StartBroker("--browser", "/usr/bin/false", "--docker", docker);
        var s = HostState.Read(Dir);
        using var http = new HttpClient();
        var req = new HttpRequestMessage(HttpMethod.Post, "http://127.0.0.1:" + s.port + "/v1/sessions") { Content = new StringContent("{}", Encoding.UTF8, "application/json") };
        req.Headers.Add("Authorization", "Bearer " + Tokens.ForContainer(s.masterToken, "c"));
        req.Headers.Add("X-Coder-Container", "c");
        Assert.Equal(HttpStatusCode.Conflict, (await http.SendAsync(req)).StatusCode);
        Assert.Equal(OwnerFile, Mode(Path.Combine(Dir, "broker.log")));
        Assert.Equal(OwnerDir, Mode(Path.Combine(Dir, "profiles")));
        Assert.Equal(OwnerDir, Mode(Path.Combine(Dir, "profiles", "h")));
    }

    [Theory]
    [InlineData()]
    [InlineData("nonsense", "--state-dir", "x")]
    [InlineData("run")]
    [InlineData("run", "--state-dir")]
    [InlineData("run", "--state-dir", "x", "--port", "abc")]
    [InlineData("run", "--state-dir", "x", "--mode", "other")]
    [InlineData("run", "--state-dir", "x", "--what", "1")]
    public void Bad_arguments_exit_2_without_starting(params string[] args) { Assert.Equal(2, Exit(Start(args))); }
}
