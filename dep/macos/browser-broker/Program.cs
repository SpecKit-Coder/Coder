using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace CoderBroker
{
    /// <summary>
    /// The macOS host browser broker. dep/macos/bin/coder runs it through launchd.
    /// Exit codes: 0 ok, 2 failed or bad arguments, 3 another broker holds the state folder.
    /// </summary>
    public static class Program
    {
        const string Usage =
            "usage: coder-browser-broker run --state-dir D [--port 19220] [--mode project|shared] [--docker PATH] [--browser PATH] [--cleanup-seconds 60]\n" +
            "       coder-browser-broker rotate --state-dir D";

        sealed class UsageError : Exception { public UsageError(string message) : base(message) { } }

        /// <summary>--name value pairs, each of which the verb must know.</summary>
        sealed class Options
        {
            readonly Dictionary<string, string> values = new Dictionary<string, string>();
            public Options(string[] args, params string[] known)
            {
                for (int i = 1; i < args.Length; i += 2)
                {
                    if (Array.IndexOf(known, args[i]) < 0) throw new UsageError("unknown option " + args[i]);
                    if (i + 1 >= args.Length) throw new UsageError(args[i] + " needs a value");
                    values[args[i]] = args[i + 1];
                }
                if (Text("--state-dir", "") == "") throw new UsageError("--state-dir is required");
            }
            public string Text(string name, string fallback) { string v; return values.TryGetValue(name, out v) ? v : fallback; }
            public string StateDir { get { return Path.GetFullPath(Text("--state-dir", null)); } }
            public int Number(string name, int fallback, int min, int max)
            {
                int n;
                string v = Text(name, null);
                if (v == null) return fallback;
                if (!int.TryParse(v, out n) || n < min || n > max) throw new UsageError(name + " must be a number from " + min + " to " + max);
                return n;
            }
        }

        public static int Main(string[] args)
        {
            HostState.OwnerOnly();
            try
            {
                switch (args.Length == 0 ? "" : args[0])
                {
                    case "run": return Run(new Options(args, "--state-dir", "--port", "--mode", "--docker", "--browser", "--cleanup-seconds"));
                    case "rotate": return Rotate(new Options(args, "--state-dir"));
                    default: throw new UsageError("unknown command");
                }
            }
            catch (UsageError e) { Console.Error.WriteLine("coder-browser-broker: " + e.Message + "\n" + Usage); return 2; }
            catch (Exception e) { Console.Error.WriteLine("coder-browser-broker: " + e.Message); return 2; }
        }

        static int Held(string dir) { Console.Error.WriteLine("another broker already uses " + dir); return 3; }

        static int Rotate(Options o)
        {
            string dir = o.StateDir;
            HostState.Prepare(dir);
            // A running broker would go on accepting the old token.
            using (var held = HostState.TryLock(dir, "broker"))
            {
                if (held == null) return Held(dir);
                HostState.Initialize(dir, true);
                return 0;
            }
        }

        static int Run(Options o)
        {
            string dir = o.StateDir, mode = o.Text("--mode", "project");
            if (mode != "project" && mode != "shared") throw new UsageError("--mode must be project or shared");
            int port = o.Number("--port", 19220, 1, 65535 - 20), cleanup = o.Number("--cleanup-seconds", 60, 1, 86400);
            HostState.Prepare(dir);
            using (var held = HostState.TryLock(dir, "broker"))
            {
                if (held == null) return Held(dir);
                // --browser names the program itself, so there is no managed policy to look up for it.
                var browser = o.Text("--browser", null) != null ? new BrowserChoice { Path = o.Text("--browser", null) } : HostBrowser.Find(HostBrowser.AppRoots());
                var policy = browser != null && browser.PolicyDomain != null ? HostBrowser.ReadPolicy(browser.PolicyDomain, HostBrowser.ManagedRoots()) : new PolicyFinding();
                var server = new BrokerServer(new BrokerOptions
                {
                    Port = port,
                    Master = HostState.Initialize(dir).masterToken,
                    StateDirectory = dir,
                    BrowserPath = browser != null ? browser.Path : null,
                    PolicyBlocked = policy.Blocked,
                    SiteBlocklist = policy.SiteBlocklist,
                    LogPath = Path.Combine(dir, "broker.log"),
                    Mode = mode,
                    Inspect = ContainerResolver.Docker(o.Text("--docker", "docker")),
                    CleanupSeconds = cleanup
                });
                // Logout and launchctl bootout send SIGTERM: close the browser properly, or its profile is left damaged.
                Action<PosixSignalContext> stop = c => { c.Cancel = true; server.Stop(); };
                using (PosixSignalRegistration.Create(PosixSignal.SIGTERM, stop))
                using (PosixSignalRegistration.Create(PosixSignal.SIGINT, stop))
                {
                    int bound = server.Start();
                    HostState.SetRuntime(dir, Environment.ProcessId, bound);
                    Console.WriteLine("coder browser broker listening on 127.0.0.1:" + bound + " (pid " + Environment.ProcessId + ")");
                    server.Run();
                }
                return 0;
            }
        }
    }
}
