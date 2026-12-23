using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;

[assembly: SupportedOSPlatform("macos")]

namespace CoderBroker
{
    /// <summary>broker.json: the same fields as the Windows broker's (BrokerCore.ps1).</summary>
    public sealed class BrokerState
    {
        public int version;
        public string masterToken, createdAt;
        public int? pid, port;
        public string startedAt;
    }

    /// <summary>The state folder: broker.json, its locks, and permissions only the owner has.</summary>
    public static class HostState
    {
        const UnixFileMode OwnerFile = UnixFileMode.UserRead | UnixFileMode.UserWrite, OwnerDir = OwnerFile | UnixFileMode.UserExecute;
        static readonly JsonSerializerOptions Json = new JsonSerializerOptions { IncludeFields = true, WriteIndented = true };

        [DllImport("libc")]
        static extern ushort umask(ushort mask);

        /// <summary>Everything this process and the browser it starts create is the owner's alone.</summary>
        public static void OwnerOnly() { umask(Convert.ToUInt16("077", 8)); }

        static string FileIn(string dir) { return Path.Combine(dir, "broker.json"); }
        static string Now() { return DateTime.UtcNow.ToString("o"); }

        /// <summary>Null when the file is missing or holds no valid token. Safe without the lock: writes are a rename.</summary>
        public static BrokerState Read(string dir)
        {
            try
            {
                var s = JsonSerializer.Deserialize<BrokerState>(File.ReadAllText(FileIn(dir)), Json);
                return s != null && s.masterToken != null && Regex.IsMatch(s.masterToken, "^[0-9a-f]{64}\\z") ? s : null;
            }
            catch (Exception e) when (e is IOException || e is JsonException || e is UnauthorizedAccessException) { return null; }
        }

        /// <summary>The state, created on first use. The token is kept across restarts; rotate replaces it.</summary>
        public static BrokerState Initialize(string dir, bool rotate = false)
        {
            Prepare(dir);
            using (Lock(dir))
            {
                var s = Read(dir);
                if (s != null && !rotate) return s;
                s = new BrokerState { version = 1, masterToken = Tokens.NewMasterToken(), createdAt = Now() };
                Write(dir, s);
                return s;
            }
        }

        public static void SetRuntime(string dir, int pid, int port)
        {
            using (Lock(dir))
            {
                var s = Read(dir) ?? throw new InvalidOperationException("no broker state in " + dir);
                s.pid = pid; s.port = port; s.startedAt = Now();
                Write(dir, s);
            }
        }

        /// <summary>Makes the folder, or takes other users' access to an existing one away.</summary>
        public static void Prepare(string dir)
        {
            Directory.CreateDirectory(dir, OwnerDir);
            File.SetUnixFileMode(dir, OwnerDir);
        }

        /// <summary>Holds name.lock until disposed or the process ends; null when it is held elsewhere. FileShare.None is flock(2) here.</summary>
        public static FileStream TryLock(string dir, string name)
        {
            try { return new FileStream(Path.Combine(dir, name + ".lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (DirectoryNotFoundException) { throw; }
            catch (IOException) { return null; }
        }

        /// <summary>Whether another process holds name.lock. Creates nothing.</summary>
        public static bool IsHeld(string dir, string name)
        {
            if (!File.Exists(Path.Combine(dir, name + ".lock"))) return false;
            using (var l = TryLock(dir, name)) return l == null;
        }

        static FileStream Lock(string dir)
        {
            var until = DateTime.UtcNow.AddSeconds(15);
            while (true)
            {
                var l = TryLock(dir, "state");
                if (l != null) return l;
                if (DateTime.UtcNow > until) throw new TimeoutException("timed out waiting for the broker state lock in " + dir);
                Thread.Sleep(20);
            }
        }

        static void Write(string dir, BrokerState s)
        {
            string tmp = FileIn(dir) + "." + Environment.ProcessId + ".tmp";
            File.Delete(tmp);
            using (var f = new FileStream(tmp, new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, UnixCreateMode = OwnerFile }))
                JsonSerializer.Serialize(f, s, Json);
            File.Move(tmp, FileIn(dir), true);
        }
    }
}
