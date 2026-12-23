using System.Net;
using System.Net.Sockets;
using System.Text;
using CoderBroker;
using Xunit;

/// <summary>The client verbs against a stand-in broker that holds the lock but takes its time.</summary>
public sealed class ClientTests : IDisposable
{
    readonly string dir = Directory.CreateTempSubdirectory("coder-client-").FullName;
    readonly TcpListener server = new(IPAddress.Loopback, 0);
    readonly List<string> requests = new();
    FileStream held;

    public void Dispose() { server.Stop(); held?.Dispose(); Directory.Delete(dir, true); }

    /// <summary>Answers every request after the delay; a shutdown also releases the lock.</summary>
    Client SlowBroker(int delayMs)
    {
        server.Start();
        File.WriteAllText(Path.Combine(dir, "broker.json"),
            "{\"masterToken\":\"" + new string('a', 64) + "\",\"port\":" + ((IPEndPoint)server.LocalEndpoint).Port + ",\"pid\":1}");
        held = HostState.TryLock(dir, "broker");
        Task.Run(async () =>
        {
            while (true) { var c = await server.AcceptTcpClientAsync(); _ = Task.Run(() => Answer(c, delayMs)); }
        });
        return new Client(dir);
    }

    void Answer(TcpClient c, int delayMs)
    {
        try
        {
            using (c)
            using (var r = new StreamReader(c.GetStream()))
            {
                string first = r.ReadLine();
                while (!string.IsNullOrEmpty(r.ReadLine())) { }
                Thread.Sleep(delayMs);
                lock (requests) requests.Add(first);
                if (first.Contains("/shutdown")) held.Dispose();
                string body = first.Contains("/status") ? "{\"mode\":\"project\",\"instances\":[],\"containers\":[]}" : "{\"ok\":true}";
                c.GetStream().Write(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: " + body.Length + "\r\nConnection: close\r\n\r\n" + body));
            }
        }
        catch (IOException) { }
    }

    [Theory]
    [InlineData("status")]
    [InlineData("open")]
    [InlineData("stop")]
    [InlineData("forget")]
    public void A_slow_broker_is_waited_for_not_taken_for_a_stopped_one(string verb)
    {
        var client = SlowBroker(1200);
        Assert.Equal(Client.Ok, verb switch
        {
            "status" => client.Status(),
            "open" => client.Open("c", false, null),
            "stop" => client.Stop(),
            _ => client.Forget(new[] { "c" }),
        });
        string want = verb switch { "status" => "GET /v1/admin/status", "open" => "POST /v1/admin/open", "stop" => "POST /v1/admin/shutdown", _ => "DELETE /v1/admin/containers/c" };
        lock (requests) Assert.Contains(requests, r => r.StartsWith(want, StringComparison.Ordinal));
    }

    [Fact]
    public void A_broker_that_never_answers_is_busy_not_stopped()
    {
        Assert.Equal(Client.Busy, SlowBroker(60000).Status());
    }
}
