# Offline. No listeners, lookups, test traffic or system changes.
$ErrorActionPreference = 'Stop'
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\win\NetAux.cs') -Raw
$tests = @"
public static class NetAuxTests
{
    static int checks;
    static void Check(bool ok, string message)
    {
        if (!ok) throw new Exception("Test failed: " + message);
        checks++;
    }
    static readonly byte[] query = { 0x12,0x34,1,0, 0,1,0,0,0,0,0,0, 1,97,3,99,111,109,0, 0,1,0,1 };
    static readonly byte[] record = { 0xc0,12,0,1,0,1, 0,0,0,5, 0,4, 192,0,2,5 };
    static readonly byte[] opt = { 0,0,41,4,208,0,0,128,0,0,0 };
    static byte[] Join(byte[] a, byte[] b)
    {
        var r = new byte[a.Length + b.Length];
        a.CopyTo(r, 0);
        b.CopyTo(r, a.Length);
        return r;
    }
    static byte[] Reply()
    {
        byte[] a = Join(query, record);
        a[2] = 129; a[3] = 128; a[7] = 1;
        return a;
    }
    static void Uncached(byte[] a, bool valid, string reason)
    {
        string k;
        int end = DshDnsCache.Question(query, out k);
        var c = new DshDnsCache();
        Check(c.Accept(query, end, k, a, 1000) == valid, reason + " validation");
        Check(c.Lookup(k, query, 1001) == null, reason + " not cached");
    }
    static bool Target(string method, string text)
    {
        string host;
        int port;
        Uri uri;
        return DshProxy.Target(method, text, out host, out port, out uri);
    }
    public static string Run()
    {
        Check(!DshProxy.IsRunning && !DshDnsFwd.IsRunning, "no listeners");
        string k, k2;
        int end = DshDnsCache.Question(query, out k);
        Check(end == query.Length && k != null, "ordinary query");
        byte[] q = (byte[])query.Clone();
        q[0] = 31;
        Check(DshDnsCache.Question(q, out k2) == end && k == k2, "ID independent key");
        q[3] = 16;
        Check(DshDnsCache.Question(q, out k2) == end && k != k2, "flags separated");
        q[12] = 64;
        Check(DshDnsCache.Question(q, out k2) == 0, "oversized label");
        Check(DshDnsCache.Question(new byte[4097], out k2) == 0, "oversized message");
        Check(DshDnsCache.Question(new byte[5], out k2) == 0, "short header");

        var c = new DshDnsCache();
        var a = Reply();
        Check(c.Accept(query, end, k, a, 1000), "ordinary answer");
        q = (byte[])query.Clone(); q[0] = 30;
        var hit = c.Lookup(k, q, 3000);
        Check(hit[0] == 30 && hit[end + 9] == 3 && a[end+9] == 5, "age TTL and replace ID on copy");
        Check(c.Lookup(k, query, 6000) == null, "expires at five seconds");
        a = Join(Reply(), record); a[7] = 2; a[a.Length - 7] = 1;
        Check(c.Accept(query, end, k, a, 7000) && c.Lookup(k,query,8000) == null, "minimum TTL");
        a = Reply(); a[end + 8] = 15;
        Check(c.Accept(query, end, k, a, 9000) && c.Lookup(k,query,609000) == null, "ten minute cap");
        a = Reply(); a[end+9] = 0; Uncached(a, true, "zero TTL");
        a = Reply(); a[end+6] = 128; Uncached(a, true, "high bit TTL");
        a = (byte[])query.Clone(); a[2] = 129; Uncached(a, true, "no answers");
        a = Reply(); a[2] |= 2; Uncached(a, true, "truncated");
        a = Reply(); a[3] = 131; Uncached(a, true, "name error");
        a = Reply(); a[1]++; Uncached(a, false, "wrong ID");
        a = Reply(); a[13]++; Uncached(a, false, "wrong question");
        a = Reply(); a[2] = 1; Uncached(a, false, "query instead of reply");
        a = Reply(); a[end+11]++; Uncached(a, false, "RDATA overrun");
        a = Reply(); a[end+1] = (byte)end; Uncached(a, false, "pointer loop");
        a = Reply(); a[7] = 2; Uncached(a, false, "record count mismatch");
        a = Reply(); a[9] = 1; Uncached(a, false, "missing authority");
        a = Reply(); a[11] = 1; Uncached(a, false, "missing additional");
        q = Join(query, opt); q[11] = 1;
        a = Join(Reply(), opt); a[11] = 1;
        Check(DshDnsCache.Question(q, out k2) == end && k2 != null && k2 != k, "EDNS key");
        Check(c.Accept(q, end, k2, a, 610000), "EDNS answer");
        hit = c.Lookup(k2, q, 612000);
        Check(hit != null && hit[hit.Length - 4] == 128 && hit[hit.Length - 3] == 0, "EDNS flags unchanged");
        q = Join(q, new byte[] { 0, 1, 0, 2 }); q[q.Length - 5] = 4;
        Check(DshDnsCache.Question(q, out k2) == 0, "EDNS option overrun");
        a = Join(a, new byte[] { 0, 1, 0, 2 }); a[a.Length - 5] = 4;
        Uncached(a, false, "EDNS option overrun");
        q = (byte[])query.Clone(); q[end-3] = 28;
        Check(DshDnsCache.Question(q, out k2) == end && k2 != k, "AAAA key");
        a = Join(Reply(), new byte[12]);
        a[end-3] = 28; a[end+3] = 28; a[end+11] = 16;
        Check(c.Accept(q, end, k2, a, 620000) && c.Lookup(k2, q, 621000) != null, "AAAA cache");
        a = Join((byte[])query.Clone(), new byte[] { 0xc0,12,0,5,0,1,0,0,0,3,0,4,1,98,0xc0,14 });
        a[2] = 129; a[3] = 128; a[7] = 2;
        a = Join(a, record); a[a.Length - 15] = (byte)(end + 12);
        Check(c.Accept(query, end, k, a, 630000), "CNAME and compressed A record");
        hit = c.Lookup(k, query, 632000);
        Check(hit != null && hit[end + 9] == 1 && hit[hit.Length - 7] == 3, "age every RR independently");
        Check(c.Lookup(k, query, 633000) == null, "CNAME expiry limits whole reply");
        c = new DshDnsCache();
        a = Reply();
        for (int i = 0; i <= DshDnsCache.Capacity; i++) c.Accept(query, end, i.ToString(), a, 0);
        Check(c.Lookup(DshDnsCache.Capacity.ToString(), query, 1) == null, "cache size bound");
        c.Sweep(6000);
        c.Accept(query, end, k, a, 6000);
        Check(c.Lookup(k, query, 6000) != null, "expired entries reclaimed");

        var bind = DshAccess.BindAddress("192.168.137.1");
        Check(DshAccess.ClientAllowed(bind, IPAddress.Parse("192.168.137.20")), "hotspot client");
        foreach (string ip in new string[] { "192.168.137.0", "192.168.137.255", "192.168.137.1", "192.168.0.5", "::1" })
            Check(!DshAccess.ClientAllowed(bind, IPAddress.Parse(ip)), "disallowed client " + ip);
        foreach (string ip in new string[] { "0.0.0.0", "127.0.0.1", "10.1.2.3", "172.31.1.2", "192.168.1.1",
            "169.254.169.254", "100.64.0.1", "198.19.0.1", "224.0.0.1", "255.255.255.255", "::1", "::ffff:127.0.0.1" })
            Check(!DshAccess.PublicIPv4(IPAddress.Parse(ip)), "nonpublic destination " + ip);
        Check(DshAccess.LocalNetwork(IPAddress.Parse("192.0.2.12"), IPAddress.Parse("192.0.2.10"),
            IPAddress.Parse("255.255.255.0")), "directly connected destination");
        Check(Target("GET", "http://example.org/path") && Target("CONNECT", "example.org:443"), "web ports");
        Check(!Target("GET", "file:///data") && !Target("GET", "http://example.org:25/") &&
              !Target("CONNECT", "example.org:22") && !Target("CONNECT", "127.0.0.1:443") &&
              !Target("CONNECT", "localhost:443") && !Target("GET", "http://127.1/"), "blocked targets");
        DshDnsFwd.Stop(); DshProxy.Stop();
        Check(!DshProxy.IsRunning && !DshDnsFwd.IsRunning, "idempotent stop");
        return "NetAux offline checks passed: " + checks;
    }
}
"@
Add-Type -TypeDefinition ($source + [Environment]::NewLine + $tests)
[NetAuxTests]::Run()
