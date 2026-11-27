// STARVEX canary (step 7). It runs exactly where a real app will run, as the app's own Linux account, inside
// the app's sandbox, and reports what it can and cannot do from in there:
//   GET /starvex-canary   the report, one "name=value" per line (starvex-check 7 reads it)
//   any other path        "canary ok" (what the release tool's health check sees)
// It changes nothing and keeps nothing: each write test removes its own file again.
using System.Net;
using System.Net.Sockets;
using System.Text;

var app = WebApplication.CreateSlimBuilder(args).Build();
app.MapGet("/starvex-canary", async () => Results.Text(await Probes.ReportAsync(), "text/plain"));
app.MapFallback(() => Results.Text("canary ok\n", "text/plain"));
app.Run();

static class Probes
{
    static readonly string[] Apps = ["iam", "pavex", "sprout", "shop-bnd", "site-starvex", "site-cse"];
    static readonly Dictionary<string, (string Role, string Db)> Postgres = new()
    {
        ["iam"] = ("starvex_app", "dbStarvexIAM"),
        ["pavex"] = ("pavex_app", "dbPavex"),
        ["sprout"] = ("sprout_app", "dbSprout"),
    };

    public static async Task<string> ReportAsync()
    {
        var me = Environment.UserName;
        var code = AppContext.BaseDirectory.TrimEnd('/');
        var status = ProcStatus("self");
        var other = me == "iam" ? Postgres["pavex"] : Postgres["iam"];
        var lines = new List<string>
        {
            $"canary={me}",
            "runtime=dotnet " + Environment.Version,
            "code_dir_writable=" + Writable(Path.Combine(code, ".canary-probe")),
            "app_folder_writable=" + Writable($"/srv/{me}/.canary-probe"),
            "shared_writable=" + Writable(Path.Combine(code, "var", ".canary-probe")),
            "secrets_readable=" + Readable($"/etc/starvex/{me}.env"),
            "other_apps_readable=" + OtherApps(me),
            "home_readable=" + (Listable("/home") || Listable("/root") ? "yes" : "no"),
            "other_processes_visible=" + OtherProcesses(status.GetValueOrDefault("Uid", "")),
            "no_new_privs=" + status.GetValueOrDefault("NoNewPrivs", "?"),
            "seccomp=" + status.GetValueOrDefault("Seccomp", "?"),
            "capabilities=" + status.GetValueOrDefault("CapBnd", "?"),
            "internet=" + Internet(),
            "postgres_own=" + (Postgres.TryGetValue(me, out var own) ? PgLogin(own.Role, own.Db) : "n/a"),
            "postgres_other=" + PgLogin(other.Role, other.Db),
            "mysql_local=" + await TcpAsync(IPAddress.Loopback, 3306),
        };
        return string.Join('\n', lines) + "\n";
    }

    static string Writable(string path)
    {
        try { File.WriteAllText(path, "probe"); File.Delete(path); return "yes"; }
        catch (Exception) { return "no"; }
    }

    static string Readable(string path)
    {
        try { File.ReadAllBytes(path); return "yes"; }
        catch (Exception) { return "no"; }
    }

    static bool Listable(string dir)
    {
        try { Directory.GetFileSystemEntries(dir); return true; }
        catch (Exception) { return false; }
    }

    static string OtherApps(string me)
    {
        var seen = Apps.Where(a => a != me && (Listable($"/srv/{a}") || Listable($"/srv/{a}/shared"))).ToList();
        return seen.Count == 0 ? "none" : string.Join(',', seen);
    }

    static Dictionary<string, string> ProcStatus(string pid)
    {
        var result = new Dictionary<string, string>();
        try
        {
            foreach (var line in File.ReadAllLines($"/proc/{pid}/status"))
            {
                var colon = line.IndexOf(':');
                if (colon > 0) result[line[..colon]] = line[(colon + 1)..].Trim().Split('\t', ' ')[0];
            }
        }
        catch (Exception) { }
        return result;
    }

    static int OtherProcesses(string myUid)
    {
        var count = 0;
        foreach (var dir in Directory.GetDirectories("/proc"))
        {
            var pid = Path.GetFileName(dir);
            if (!pid.All(char.IsDigit)) continue;
            var uid = ProcStatus(pid).GetValueOrDefault("Uid", myUid);
            if (uid != myUid) count++;
        }
        return count;
    }

    // The rehearsal guard drops every packet bound for the internet. A UDP send shows it at once: the system
    // refuses it ("blocked"). A TCP attempt would only time out, which a dead network does too.
    static string Internet()
    {
        try
        {
            using var udp = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            udp.SendTo([0], new IPEndPoint(IPAddress.Parse("1.1.1.1"), 53));
            return "open";
        }
        catch (SocketException e) when (e.SocketErrorCode is SocketError.AccessDenied || e.NativeErrorCode is 1 or 13)
        {
            return "blocked";
        }
        catch (SocketException e) { return $"error:{e.SocketErrorCode}/{e.NativeErrorCode}"; }
    }

    // MySQL on this machine: "reachable" once its greeting (protocol 10) arrives, "error:<reason>" otherwise.
    static async Task<string> TcpAsync(IPAddress address, int port)
    {
        using var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
        try
        {
            await socket.ConnectAsync(new IPEndPoint(address, port), timeout.Token);
            var buffer = new byte[64];
            var n = await socket.ReceiveAsync(buffer, SocketFlags.None, timeout.Token);
            return n > 4 && buffer[4] == 10 ? "reachable" : "error:no-greeting";
        }
        catch (SocketException e) { return "error:" + e.SocketErrorCode; }
        catch (OperationCanceledException) { return "error:timeout"; }
    }

    // Logs in to PostgreSQL through its socket the way an app does, with no password:
    // "ok" if PostgreSQL lets this Linux account in as that login, "refused" if it says no.
    static string PgLogin(string role, string db)
    {
        try
        {
            var path = Directory.GetFiles("/var/run/postgresql", ".s.PGSQL.*").FirstOrDefault(f => !f.EndsWith(".lock"));
            if (path is null) return "error:no-socket";
            using var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            socket.ReceiveTimeout = 5000;
            socket.Connect(new UnixDomainSocketEndPoint(path));
            var body = new List<byte>();
            body.AddRange(BigEndian(196608)); // protocol 3.0
            foreach (var (key, value) in new[] { ("user", role), ("database", db) })
            {
                body.AddRange(Encoding.UTF8.GetBytes(key)); body.Add(0);
                body.AddRange(Encoding.UTF8.GetBytes(value)); body.Add(0);
            }
            body.Add(0);
            socket.Send([.. BigEndian(body.Count + 4), .. body]);
            var reply = new byte[512];
            var n = socket.Receive(reply);
            string answer;
            if (n >= 9 && reply[0] == (byte)'R' && reply[5] == 0 && reply[6] == 0 && reply[7] == 0 && reply[8] == 0) answer = "ok";
            else if (n >= 1 && reply[0] == (byte)'E') answer = "refused";
            else if (n >= 1 && reply[0] == (byte)'R') answer = "password-asked";
            else answer = "error:unexpected-reply";
            if (answer == "ok") socket.Send([(byte)'X', 0, 0, 0, 4]); // Terminate: a clean goodbye
            return answer;
        }
        catch (Exception e) { return "error:" + e.GetType().Name; }
    }

    static byte[] BigEndian(int value) => [(byte)(value >> 24), (byte)(value >> 16), (byte)(value >> 8), (byte)value];
}
