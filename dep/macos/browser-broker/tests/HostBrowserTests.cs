using System.Diagnostics;
using CoderBroker;
using Xunit;

public sealed class HostBrowserTests : IDisposable
{
    readonly string root = Directory.CreateTempSubdirectory("coder-browser-").FullName;
    string A => Path.Combine(root, "a");
    string B => Path.Combine(root, "b");
    public void Dispose() { Directory.Delete(root, true); }

    static string Install(string appRoot, string name)
    {
        string f = Path.Combine(appRoot, name + ".app", "Contents", "MacOS", name);
        Directory.CreateDirectory(Path.GetDirectoryName(f));
        File.WriteAllText(f, "");
        return f;
    }

    void Policy(string dir, string body, bool binary = false)
    {
        Directory.CreateDirectory(dir);
        string f = Path.Combine(dir, "com.microsoft.Edge.plist");
        File.WriteAllText(f, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict>" + body + "</dict></plist>");
        if (!binary) return;
        using var p = Process.Start("/usr/bin/plutil", new[] { "-convert", "binary1", f });
        p.WaitForExit();
        Assert.StartsWith("bplist", File.ReadAllText(f));
    }
    PolicyFinding Read() => HostBrowser.ReadPolicy("com.microsoft.Edge", new[] { A, B });

    [Fact]
    public void Edge_is_preferred_over_chrome_even_from_the_second_root()
    {
        Install(A, "Google Chrome");
        string edge = Install(B, "Microsoft Edge");
        var c = HostBrowser.Find(new[] { A, B });
        Assert.Equal((edge, "com.microsoft.Edge"), (c.Path, c.PolicyDomain));
    }

    [Fact]
    public void Chrome_is_used_without_edge()
    {
        string chrome = Install(B, "Google Chrome");
        var c = HostBrowser.Find(new[] { A, B });
        Assert.Equal((chrome, "com.google.Chrome"), (c.Path, c.PolicyDomain));
    }

    [Fact]
    public void No_browser_gives_null() { Assert.Null(HostBrowser.Find(new[] { A, B })); }

    [Fact]
    public void No_policy_is_not_blocked()
    {
        Assert.Null(Read().Blocked);
        Assert.Empty(Read().SiteBlocklist);
    }

    [Theory]
    [InlineData("<key>RemoteDebuggingAllowed</key><false/>", "RemoteDebuggingAllowed = 0 (Edge refuses remote debugging)")]
    [InlineData("<key>DeveloperToolsAvailability</key><integer>2</integer>", "DeveloperToolsAvailability = 2 (DevTools and CDP are disallowed)")]
    public void A_blocking_value_names_its_policy(string body, string detail)
    {
        Policy(B, body);
        Assert.Equal(detail, Read().Blocked);
    }

    [Fact]
    public void Permissive_values_do_not_block()
    {
        Policy(A, "<key>RemoteDebuggingAllowed</key><true/><key>DeveloperToolsAvailability</key><integer>1</integer>");
        Assert.Null(Read().Blocked);
    }

    [Fact]
    public void A_binary_plist_is_read()
    {
        Policy(A, "<key>RemoteDebuggingAllowed</key><false/>", binary: true);
        Assert.StartsWith("RemoteDebuggingAllowed", Read().Blocked);
    }

    [Fact]
    public void The_site_list_is_reported_without_blocking()
    {
        Policy(A, "<key>Other</key><dict><key>RemoteDebuggingAllowed</key><false/></dict><key>DeveloperToolsAvailabilityBlocklist</key><array><string>https://a.example</string><string>b.example</string></array>");
        Assert.Null(Read().Blocked);
        Assert.Equal(new[] { "https://a.example", "b.example" }, Read().SiteBlocklist);
    }

    [Fact]
    public void An_unreadable_plist_is_not_blocked()
    {
        Directory.CreateDirectory(A);
        File.WriteAllText(Path.Combine(A, "com.microsoft.Edge.plist"), "not a plist");
        Assert.Null(Read().Blocked);
    }
}
