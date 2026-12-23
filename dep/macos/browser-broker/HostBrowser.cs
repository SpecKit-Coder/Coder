using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Xml;
using System.Xml.Linq;

namespace CoderBroker
{
    public sealed class BrowserChoice { public string Path, PolicyDomain; }

    /// <summary>Blocked is null when CDP can work, else the policies that forbid it. SiteBlocklist only warns.</summary>
    public sealed class PolicyFinding { public string Blocked; public string[] SiteBlocklist = new string[0]; }

    /// <summary>The macOS half of BrokerCore.ps1's Find-CoderBrowser and Edge policy functions.</summary>
    public static class HostBrowser
    {
        static readonly string[][] Known = {
            new[] { "Microsoft Edge", "com.microsoft.Edge" },
            new[] { "Google Chrome", "com.google.Chrome" } };

        public static string[] AppRoots()
        {
            return new[] { "/Applications", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Applications") };
        }

        public static string[] ManagedRoots()
        {
            return new[] { "/Library/Managed Preferences", "/Library/Managed Preferences/" + Environment.UserName };
        }

        /// <summary>Edge from any root, then Chrome; null without either.</summary>
        public static BrowserChoice Find(string[] roots)
        {
            foreach (var k in Known)
                foreach (var root in roots)
                {
                    string f = Path.Combine(root, k[0] + ".app", "Contents", "MacOS", k[0]);
                    if (File.Exists(f)) return new BrowserChoice { Path = f, PolicyDomain = k[1] };
                }
            return null;
        }

        /// <summary>Managed preferences for the machine and the user. Either one blocking is enough.</summary>
        public static PolicyFinding ReadPolicy(string domain, string[] managedRoots)
        {
            var blocked = new List<string>();
            var sites = new List<string>();
            foreach (var root in managedRoots)
            {
                var p = ReadPlist(Path.Combine(root, domain + ".plist"));
                XElement v;
                if (p.TryGetValue("RemoteDebuggingAllowed", out v) && (v.Name == "false" || v.Value.Trim() == "0"))
                    blocked.Add("RemoteDebuggingAllowed = 0 (Edge refuses remote debugging)");
                if (p.TryGetValue("DeveloperToolsAvailability", out v) && v.Value.Trim() == "2")
                    blocked.Add("DeveloperToolsAvailability = 2 (DevTools and CDP are disallowed)");
                if (p.TryGetValue("DeveloperToolsAvailabilityBlocklist", out v))
                    sites.AddRange(v.Elements("string").Select(e => e.Value));
            }
            return new PolicyFinding { Blocked = blocked.Count == 0 ? null : string.Join("; ", blocked.Distinct()), SiteBlocklist = sites.Distinct().ToArray() };
        }

        /// <summary>The top-level keys of a plist in any format, or none when it is missing or unreadable.</summary>
        static Dictionary<string, XElement> ReadPlist(string file)
        {
            var found = new Dictionary<string, XElement>();
            if (!File.Exists(file)) return found;
            try
            {
                var psi = new ProcessStartInfo("/usr/bin/plutil") { RedirectStandardOutput = true, RedirectStandardError = true };
                foreach (var a in new[] { "-convert", "xml1", "-o", "-", file }) psi.ArgumentList.Add(a);
                using (var p = Process.Start(psi))
                {
                    p.ErrorDataReceived += (s, e) => { };
                    p.BeginErrorReadLine();
                    string xml = p.StandardOutput.ReadToEnd();
                    p.WaitForExit();
                    if (p.ExitCode != 0) return found;
                    using (var r = XmlReader.Create(new StringReader(xml), new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore }))
                    {
                        var dict = XDocument.Load(r).Root.Element("dict");
                        if (dict != null) foreach (var k in dict.Elements("key")) found[k.Value] = k.ElementsAfterSelf().First();
                    }
                }
            }
            catch (Exception e) when (e is XmlException || e is System.ComponentModel.Win32Exception || e is IOException) { }
            return found;
        }
    }
}
