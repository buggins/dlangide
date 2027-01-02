/// Where the MCP server listens for agents that connect over HTTP (#807)
module dlangide.mcp.address;

import std.conv : to;

///
enum string MCP_PATH = "/mcp";

///
struct McpAddress {
    /// "localhost" (both of its addresses), or an IPv4 or IPv6 address as digits
    string host = "localhost";
    /// 0: none
    ushort port;

    @property bool isIPv6() const {
        import std.algorithm : canFind;
        return host.canFind(':');
    }

    /// only programs on this computer can connect
    @property bool isLocal() const {
        import std.algorithm : startsWith;
        return host == "localhost" || host == "::1" || (!isIPv6 && host.startsWith("127."));
    }

    /// as on the command line
    string toString() const {
        return (isIPv6 ? "[" ~ host ~ "]" : host) ~ ":" ~ port.to!string;
    }

    /// what agents use
    @property string url() const {
        immutable bool all = host == "0.0.0.0" || host == "::";
        return "http://" ~ (all ? McpAddress(ownAddress(isIPv6), port) : this).toString ~ MCP_PATH;
    }
}

/// for the user to replace: 127.0.0.1 would be another computer there, which would get the token
private enum string UNKNOWN_ADDRESS = "your-computer";

/// The computer's address in the network, where it has several ones: that for the way to the internet; UNKNOWN_ADDRESS without one.
/// Not its name: others may not know it, or only with an address of the other kind
private string ownAddress(bool isIPv6) {
    import std.socket : Address, Internet6Address, InternetAddress, SocketException, UdpSocket;
    try {
        // addresses for documentation. Nothing is sent: this only chooses the way
        Address far = isIPv6 ? new Internet6Address("2001:db8::1", 9) : new InternetAddress("192.0.2.1", 9);
        auto socket = new UdpSocket(far.addressFamily);
        scope(exit) socket.close();
        socket.connect(far);
        return socket.localAddress.toAddrString;
    } catch (SocketException e) { // no network, or one that only leads to computers nearby
        return UNKNOWN_ADDRESS;
    }
}

/// `localhost:<port>`, `<IPv4 address>:<port>` or `[<IPv6 address>]:<port>`. No names: they can have any number of addresses
bool parseMcpAddress(string text, out McpAddress address) {
    import std.algorithm : all;
    import std.ascii : isDigit;
    import std.string : lastIndexOf;
    immutable ptrdiff_t colon = text.lastIndexOf(':');
    if (colon < 0)
        return false;
    string number = text[colon + 1 .. $];
    if (!number.length || number.length > 5 || !number.all!isDigit || number.to!uint == 0 || number.to!uint > ushort.max)
        return false;
    string host = text[0 .. colon];
    if (host.length > 2 && host[0] == '[' && host[$ - 1] == ']')
        host = normalIPv6(host[1 .. $ - 1]);
    else if (host != "localhost" && !isIPv4(host))
        return false;
    if (!host)
        return false;
    address = McpAddress(host, number.to!ushort);
    return true;
}

/// four numbers
bool isIPv4(string host) {
    import std.algorithm : all;
    import std.array : split;
    import std.ascii : isDigit;
    string[] parts = host.split('.');
    // no zeros in front: some programs read such numbers as octal ones
    return parts.length == 4 && parts.all!(p => p.length && p.length <= 3 && p.all!isDigit && p.to!uint <= 255 && (p[0] != '0' || p.length == 1));
}

/// the shortest form, null if it isn't one
private string normalIPv6(string host) {
    import std.algorithm : all, canFind;
    import std.ascii : isHexDigit;
    import std.socket : Internet6Address, SocketException;
    if (!host.canFind(':') || !host.all!(ch => ch.isHexDigit || ch == ':' || ch == '.'))
        return null;
    try
        return new Internet6Address(Internet6Address.parse(host), 1).toAddrString;
    catch (SocketException e) // it isn't an address
        return null;
}

unittest {
    import std.algorithm : canFind, endsWith, startsWith;
    McpAddress a;
    foreach (text, local; ["localhost:1": true, "127.0.0.1:8765": true, "127.1.2.3:8765": true, "[::1]:65535": true, "0.0.0.0:1234": false,
            "192.168.1.20:80": false, "[::]:1234": false, "[fe80::1]:1": false, "1.27.0.0:1": false]) {
        assert(parseMcpAddress(text, a) && a.toString == text && a.isLocal == local, text);
        if (!text.canFind("0.0.0.0") && !text.canFind("[::]"))
            assert(a.url == "http://" ~ text ~ "/mcp");
    }
    assert(parseMcpAddress("[0:0:0:0:0:0:0:1]:5", a) && a.host == "::1" && a.isLocal);
    assert(parseMcpAddress("0.0.0.0:1234", a) && a.url.endsWith(":1234/mcp") && (a.url.canFind(UNKNOWN_ADDRESS) || isIPv4(a.url["http://".length .. $ - ":1234/mcp".length])));
    assert(!a.url.startsWith("http://0.0.0.0"));
    assert(parseMcpAddress("[::]:1234", a) && a.url.endsWith(":1234/mcp") && (a.url.canFind(UNKNOWN_ADDRESS) || a.url.startsWith("http://[")) && !a.url.canFind("[::]"));
    foreach (text; ["", ":", "1", ":1", "localhost", "localhost:", "localhost:0", "localhost:65536", "localhost:1x", "localhost:-1", "http", "pc:1", "http://localhost:1",
            "1.2.3:1", "1.2.3.256:1", "1.2.3.4.5:1", "01.2.3.4:1", "1.2.3.:1", "::1:5", "[::1]", "[]:1", "[:]:1", "[1.2.3.4]:1", "[::g]:1", "[::1:1", "*:1", "stdio"])
        assert(!parseMcpAddress(text, a) && !a.port, text);
}
