# Offline. Only temporary loopback sockets on OS-assigned ports. No external lookups.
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

    static UdpClient LocalDns()
    {
        var u = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        u.Client.ReceiveTimeout = 4000;
        return u;
    }

    static void Respond(UdpClient udp, byte[] answer)
    {
        var client = new IPEndPoint(IPAddress.Any, 0);
        byte[] question = udp.Receive(ref client);
        Check(BitConverter.ToString(question) == BitConverter.ToString(query), "original query forwarded");
        if (answer != null) udp.Send(answer, answer.Length, client);
    }

    static Task<byte[]> Resolve(UdpClient primary, UdpClient backup, int budget, CancellationToken cancel)
    {
        string key;
        int end = DshDnsCache.Question(query, out key);
        var endpoints = new List<IPEndPoint> { (IPEndPoint)primary.Client.LocalEndPoint };
        if (backup != null) endpoints.Add((IPEndPoint)backup.Client.LocalEndPoint);
        return DshDnsFwd.Resolve(endpoints.ToArray(), query, end, key, new DshDnsCache(), cancel, budget);
    }

    static void DnsSessions()
    {
        using (var primary = LocalDns())
        using (var backup = LocalDns())
        using (var cancel = new CancellationTokenSource())
        {
            var result = Resolve(primary, backup, 3000, cancel.Token);
            Respond(primary, Reply());
            Check(result.Result[7] == 1 && backup.Available == 0, "primary alone on success");
            byte[] negative = (byte[])query.Clone();
            negative[2] = 129; negative[3] = 131;
            result = Resolve(primary, backup, 3000, cancel.Token);
            Respond(primary, negative);
            Check(result.Result[3] == 131 && backup.Available == 0, "NXDOMAIN is authoritative");
            byte[] truncated = (byte[])negative.Clone(); truncated[2] |= 2; truncated[3] = 130;
            result = Resolve(primary, backup, 3000, cancel.Token);
            Respond(primary, truncated);
            Check(result.Result[2] == truncated[2] && backup.Available == 0, "preserve TC without failover");
            var invalid = Reply(); invalid[0]++;
            byte[] failed = (byte[])negative.Clone(); failed[3] = 130;
            byte[] refused = (byte[])negative.Clone(); refused[3] = 133;
            foreach (var failure in new byte[][] { invalid, failed, refused, null })
            {
                result = Resolve(primary, backup, 1500, cancel.Token);
                Respond(primary, failure);
                Respond(backup, Reply());
                Check(result.Result[7] == 1, "validated fallback after primary failure");
            }
            result = Resolve(primary, null, 1500, cancel.Token);
            Respond(primary, failed);
            Check(result.Result[3] == 130, "one configured server, no implicit alternative");
            var watch = Stopwatch.StartNew();
            result = Resolve(primary, backup, 500, cancel.Token);
            Respond(primary, null);
            Respond(backup, null);
            Check(result.Result == null && watch.ElapsedMilliseconds < 1300, "shared timeout budget");
            result = Resolve(primary, backup, 3000, cancel.Token);
            Respond(primary, null);
            cancel.Cancel();
            Check(result.Wait(1200) && result.Result == null && backup.Available == 0, "stop cancels retry");
        }
    }
    static void InvalidRequest(string fields)
    {
        using (var stream = new MemoryStream(Encoding.ASCII.GetBytes(
            "POST http://example.org/path HTTP/1.1\r\nHost: example.org\r\n" + fields + "\r\n")))
        {
            try { DshProxy.ReadRequest(stream).GetAwaiter().GetResult(); }
            catch (InvalidDataException) { checks++; return; }
            catch (NotSupportedException) { checks++; return; }
            throw new Exception("Ambiguous HTTP request accepted");
        }
    }
    static TcpClient LocalClient(TcpListener listener)
    {
        return new TcpClient(IPAddress.Loopback.ToString(), ((IPEndPoint)listener.LocalEndpoint).Port)
            { ReceiveTimeout = 4000, SendTimeout = 4000 };
    }
    static void Write(TcpClient socket, string value)
    {
        byte[] b = Encoding.ASCII.GetBytes(value);
        socket.GetStream().Write(b, 0, b.Length);
    }
    static string ReadToEof(TcpClient socket)
    {
        var buffer = new byte[4096];
        var text = new StringBuilder();
        for (int n; (n = socket.Client.Receive(buffer)) > 0; )
            text.Append(Encoding.ASCII.GetString(buffer, 0, n));
        return text.ToString();
    }

    static void ProxySessions()
    {
        InvalidRequest("Content-Length: 0\r\nContent-Length: 1\r\n");
        InvalidRequest("Content-Length: 0\r\nTransfer-Encoding: chunked\r\n");
        InvalidRequest("Content-Length: +7\r\n");
        InvalidRequest("Host: other.example\r\n");
        InvalidRequest("Host : other.example\r\n");
        InvalidRequest("X-Old: value\r\n continuation\r\n");
        InvalidRequest("X-Old: one\nX-New: two\r\n");
        InvalidRequest("Upgrade: websocket\r\n");
        InvalidRequest("Transfer-Encoding: unknown\r\n");
        InvalidRequest("Transfer-Encoding: chunked\r\n");

        var local = new TcpListener(IPAddress.Loopback, 0);
        local.Start();
        try
        {
            // Exercise the actual parser and both pumps without relaxing the
            // production address checks or resolving even a test hostname.
            for (int mode = 0; mode < 5; mode++)
            using (var phone = LocalClient(local))
            using (var ingress = local.AcceptTcpClient())
            using (var egress = LocalClient(local))
            using (var origin = local.AcceptTcpClient())
            {
                origin.ReceiveTimeout = origin.SendTimeout = 4000;
                var session = new DshProxy.Session(ingress, egress);
                try
                {
                    string more = "GET http://other.example/ HTTP/1.1\r\nHost: other.example\r\n\r\n";
                    string open = "CONNECT example.org:443 HTTP/1.1\r\nHost: example.org:443\r\n\r\n";
                    string post = "POST http://example.org/a?b HTTP/1.1\r\nHost: wrong.example\r\n" +
                        "Connection: keep-alive, X-Private\r\nX-Private: hidden\r\nProxy-Authorization: hidden\r\n" +
                        "Content-Length: 4\r\n\r\n";
                    var read = DshProxy.ReadRequest(ingress.GetStream());
                    string get = "GET http://example.org/ HTTP/1.1\r\nHost: example.org\r\n\r\n";
                    if (mode == 4) Write(phone, get + more);
                    else Write(phone, mode == 0 ? post + "body" + more : mode == 1 ? post + "b" : open + "abc");
                    Check(read.Wait(4000), "request read time");
                    var request = read.Result;
                    Check(request.Host == "example.org" && request.Port == (mode == 2 || mode == 3 ? 443 : 80), "target from request URI");
                    var pumping = session.Relay(request);
                    if (mode == 1) Write(phone, "ody" + more);
                    string response = new string('R', 48000);
                    string ok = "HTTP/1.1 200 Connection Established\r\n\r\n";
                    if (mode == 3)
                    {
                        Write(origin, response);
                        origin.Client.Shutdown(SocketShutdown.Send);
                        Check(ReadToEof(phone) == ok + response, "CONNECT download closes first");
                        Write(phone, "def");
                        phone.Client.Shutdown(SocketShutdown.Send);
                        Check(ReadToEof(origin) == "abcdef", "last upload after download EOF");
                    }
                    else
                    {
                        if (mode == 2) phone.Client.Shutdown(SocketShutdown.Send);
                        string upstream = ReadToEof(origin);
                        if (mode == 4)
                        {
                            Check(upstream == "GET / HTTP/1.1\r\nHost: example.org\r\nConnection: close\r\n\r\n",
                                "pipelined bytes are never a GET body");
                            response = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n";
                        }
                        else if (mode < 2)
                        {
                            Check(upstream.StartsWith("POST /a?b HTTP/1.1\r\nHost: example.org\r\n") &&
                                upstream.Contains("Connection: close\r\n") && upstream.EndsWith("\r\n\r\nbody"),
                                "one framed HTTP request");
                            Check(!upstream.Contains("hidden") && !upstream.Contains("other.example") &&
                                !upstream.Contains("wrong.example"), "no hop-by-hop data or second request");
                            response = "HTTP/1.1 200 OK\r\nContent-Length: 48000\r\n\r\n" + response;
                        }
                        else Check(upstream == "abc", "CONNECT sends buffered bytes");
                        Write(origin, response);
                        origin.Client.Shutdown(SocketShutdown.Send);
                        Check(ReadToEof(phone) == (mode == 2 ? ok : "") + response, "complete response after upload EOF");
                    }
                    Check(pumping.Wait(4000), "both pumps finish");
                }
                finally { session.Close(); }
            }
        }
        finally { local.Stop(); }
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
        DnsSessions();
        ProxySessions();
        DshDnsFwd.Stop(); DshProxy.Stop();
        Check(!DshProxy.IsRunning && !DshDnsFwd.IsRunning, "idempotent stop");
        return "NetAux offline checks passed: " + checks;
    }
}
"@
Add-Type -TypeDefinition ($source + [Environment]::NewLine + $tests)
[NetAuxTests]::Run()
