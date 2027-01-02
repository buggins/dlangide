/**
    The HTTP transport of the MCP server (#807): agents connect to an IDE that is already open. Only what the protocol
    needs: one request per connection, POST and DELETE at one address, plain HTTP for programs on this computer.

    Each connection has a thread for itself as long as it is open, which reads the request, checks it and writes the answer, so that a slow or
    broken client can't block the IDE. What the messages mean is decided elsewhere, see httpclients.d.
*/
module dlangide.mcp.http;

import core.atomic : atomicLoad, atomicStore;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import dlangide.mcp.address : isIPv4, MCP_PATH, McpAddress;
import dlangide.mcp.server;
import std.json;
import std.socket;

/// a longer request line with headers is refused
private enum size_t MAX_HEAD = 16 * 1024;
/// a longer message is refused
private enum size_t MAX_BODY = 4 * 1024 * 1024;
/// more connections at the same time are refused
private enum size_t MAX_CONNECTIONS = 64;
/// each serves one connection after the other; if all are busy, the next connections wait
private enum size_t THREADS = 24;

/// if other computers can connect: so many connections from one of them that haven't shown the token yet. Otherwise it could take all
/// threads without knowing it
private enum size_t MAX_UNKNOWN = 8;
/// the time for the whole request line with headers, and the whole message
private enum Duration HEAD_TIME = 10.seconds;
/// ditto
private enum Duration BODY_TIME = 30.seconds;
/// a client that reads nothing of the answer for so long is gone
private enum Duration SEND_TIME = 30.seconds;

/// a request that can't be answered normally: the HTTP status, and the text for the client
class HttpException : Exception {
    /// 0: the client is gone, nothing is sent
    int status;

    this(int status, string message, string file = __FILE__, size_t line = __LINE__) {
        super(message, file, line);
        this.status = status;
    }
}

///
struct HttpRequest {
    string method;
    /// without the part from `?` on
    string path;
    /// by their names in lower case
    private string[][string] _headers;

    /// null if it is missing; throws if there are several
    string header(string lowerCaseName) const {
        if (const(string[])* values = lowerCaseName in _headers) {
            if (values.length > 1)
                throw new HttpException(400, "The header " ~ lowerCaseName ~ " is there more than once");
            return (*values)[0];
        }
        return null;
    }

    /// also if it is empty
    bool has(string lowerCaseName) const {
        return (lowerCaseName in _headers) !is null;
    }

    /// a list in one or several headers has `value`, also with parameters
    bool lists(string lowerCaseName, string value) const {
        import std.algorithm : findSplit, splitter;
        import std.string : strip;
        import std.uni : icmp;
        if (const(string[])* values = lowerCaseName in _headers)
            foreach (list; *values)
                foreach (item; list.splitter(','))
                    if (icmp(item.findSplit(";")[0].strip, value) == 0)
                        return true;
        return false;
    }
}

/// Reads one request. The input comes in parts of any size
struct HttpReader {
    /// returns the number of bytes read; 0 or less at the end
    private ptrdiff_t delegate(ubyte[] buffer) _read;
    private const(char)[] _pending;

    this(ptrdiff_t delegate(ubyte[] buffer) read) {
        _read = read;
    }

    private void readMore() {
        ubyte[4096] buffer = void;
        immutable ptrdiff_t count = _read(buffer[]);
        if (count <= 0)
            throw new HttpException(0, "The connection was closed");
        _pending ~= cast(const(char)[])buffer[0 .. count];
    }

    /// up to the next line end, without it
    private string readLine(ref size_t left) {
        import std.string : indexOf;
        size_t searched;
        for (;;) {
            immutable ptrdiff_t found = _pending[searched .. $].indexOf("\r\n");
            immutable size_t length = found >= 0 ? searched + found + 2 : _pending.length;
            if (length > left)
                throw new HttpException(431, "The headers are too long");
            if (found >= 0) {
                string line = _pending[0 .. length - 2].idup;
                _pending = _pending[length .. $];
                left -= length;
                return line;
            }
            searched = _pending.length ? _pending.length - 1 : 0; // the line end can be divided
            readMore();
        }
    }

    /// the request line and the headers
    HttpRequest readHead() {
        import std.algorithm : all, startsWith;
        import std.array : split;
        import std.string : indexOf, strip, toLower;
        HttpRequest res;
        size_t left = MAX_HEAD;
        string line = readLine(left);
        if (!line.length) // one empty line before a request is allowed
            line = readLine(left);
        string[] parts = line.split(' ');
        if (parts.length != 3 || !isToken(parts[0]) || !parts[1].length)
            throw new HttpException(400, "The request line isn't valid");
        if (!parts[2].startsWith("HTTP/1."))
            throw new HttpException(505, "Only HTTP/1.1 is supported");
        res.method = parts[0];
        immutable ptrdiff_t query = parts[1].indexOf('?');
        res.path = query >= 0 ? parts[1][0 .. query] : parts[1];
        for (;;) {
            line = readLine(left);
            if (!line.length)
                return res;
            immutable ptrdiff_t colon = line.indexOf(':');
            if (colon <= 0 || !isToken(line[0 .. colon]))
                throw new HttpException(400, "A header isn't valid");
            string value = line[colon + 1 .. $].strip(" \t");
            if (!value.all!(c => c == '\t' || (c >= ' ' && c != 0x7F)))
                throw new HttpException(400, "A header has invalid characters");
            res._headers[line[0 .. colon].toLower] ~= value;
        }
    }

    /// the message. `goOn` is called first if the client waits for that
    string readBody(ref const HttpRequest request, scope void delegate() goOn) {
        import std.algorithm : all;
        import std.ascii : isDigit;
        import std.conv : to;
        import std.uni : icmp;
        string coding = request.header("transfer-encoding");
        string lengthText = request.header("content-length");
        if (request.has("transfer-encoding") && (request.has("content-length") || icmp(coding, "chunked") != 0))
            throw new HttpException(400, "Only the transfer encoding chunked is supported, without a length");
        size_t length;
        if (request.has("content-length")) {
            if (!lengthText.length || !lengthText.all!isDigit)
                throw new HttpException(400, "The content length isn't valid");
            if (lengthText.length > 9 || lengthText.to!size_t > MAX_BODY)
                throw new HttpException(413, "The message is too long");
            length = lengthText.to!size_t;
        }
        if (request.has("expect")) {
            if (icmp(request.header("expect"), "100-continue") != 0)
                throw new HttpException(417, "Only 100-continue can be expected");
            goOn();
        }
        return coding ? readChunks() : readBytes(length);
    }

    private string readBytes(size_t length) {
        while (_pending.length < length)
            readMore();
        string res = _pending[0 .. length].idup;
        _pending = _pending[length .. $];
        return res;
    }

    private string readChunks() {
        import std.algorithm : all, findSplit;
        import std.ascii : isHexDigit;
        import std.conv : to;
        import std.string : strip;
        string res;
        size_t left = MAX_HEAD + MAX_BODY / 16; // for the lines with the lengths
        for (;;) {
            string length = readLine(left).findSplit(";")[0].strip;
            if (!length.length || !length.all!isHexDigit)
                throw new HttpException(400, "The length of a chunk isn't valid");
            if (length.length > 7 || res.length + length.to!size_t(16) > MAX_BODY)
                throw new HttpException(413, "The message is too long");
            immutable size_t count = length.to!size_t(16);
            if (!count)
                break;
            res ~= readBytes(count);
            if (readBytes(2) != "\r\n")
                throw new HttpException(400, "A chunk doesn't end where it should");
        }
        while (readLine(left).length) { // headers after the message: they aren't needed
        }
        return res;
    }
}

/// a name as HTTP allows it for methods and headers
private bool isToken(string text) {
    import std.algorithm : all, canFind;
    import std.ascii : isAlphaNum;
    return text.length && text.all!(c => isAlphaNum(c) || "!#$%&'*+-.^_`|~".canFind(c));
}

/// both are the same. The time doesn't tell where they differ
private bool sameSecret(const(char)[] a, const(char)[] b) {
    if (a.length != b.length)
        return false;
    uint difference;
    foreach (i; 0 .. a.length)
        difference |= a[i] ^ b[i];
    return difference == 0;
}

/// Who may connect: only programs that know the token, and no web page. `isLocal`: only from this computer. Throws if it isn't one
void checkClient(ref const HttpRequest request, bool isLocal, lazy string currentToken) {
    import std.string : strip;
    import std.uni : icmp;
    // a web page can use its own name for this computer's address (DNS rebinding), and then read the answers. From elsewhere the
    // computer can have any name; the token and the check below are left then
    if (isLocal && !isLocalHost(request.header("host")))
        throw new HttpException(403, "Only localhost is allowed as the host");
    // browsers add it to the requests of web pages
    if (request.has("origin"))
        throw new HttpException(403, "Web pages aren't allowed");
    if (request.path != MCP_PATH)
        throw new HttpException(404, "The address of the MCP server ends with " ~ MCP_PATH);
    string given = request.header("authorization");
    enum SCHEME = "bearer ";
    string token = currentToken;
    if (!token.length || given.length < SCHEME.length || icmp(given[0 .. SCHEME.length], SCHEME) != 0
            || !sameSecret(given[SCHEME.length .. $].strip, token))
        throw new HttpException(401, "The access token is missing or wrong. DlangIDE's log panel says where it is");
}

/// `host`: with any port, as a tunnel can have another one
private bool isLocalHost(string host) {
    import std.algorithm : all, startsWith;
    import std.ascii : isDigit;
    import std.string : lastIndexOf;
    import std.uni : icmp;
    immutable ptrdiff_t colon = host.lastIndexOf(':');
    if (colon >= 0 && host[colon + 1 .. $].all!isDigit)
        host = host[0 .. colon];
    return icmp(host, "localhost") == 0 || host == "[::1]" || (host.startsWith("127.") && isIPv4(host)); // digits only: no name
}

/// A message of an agent, and its answer. The connection's thread waits for it, the UI thread gives it
final class HttpExchange {
    /// the client deletes its session: there is no message
    bool isDelete;
    /// the message, a JSON object
    string message;
    /// it has no id: there is no answer
    bool isNotification;
    /// of the version without handshake and sessions
    bool isModern;
    /// the message starts a session
    bool isInitialize;
    /// null if the client gives none
    string sessionId;

    private Mutex _mutex;
    private Condition _changed;
    private McpReply[] _replies;
    private int _status;
    private string _newSession;
    private bool _started;

    private this() {
        _mutex = new Mutex();
        _changed = new Condition(_mutex);
    }

    version (unittest) static HttpExchange forTest() {
        return new HttpExchange();
    }

    /// the answer to an `isInitialize`; before the first `reply`
    @property void newSession(string id) {
        synchronized (_mutex)
            _newSession = id;
    }

    /// the message is a request that can take long: from now on the client can get signs of life. Before that, the answer can still be
    /// an HTTP status or have the header with a new session, which isn't possible after them
    void started() {
        synchronized (_mutex)
            _started = true;
    }

    /// as McpServer gives it
    void reply(McpReply r) {
        synchronized (_mutex) {
            _replies ~= r;
            _changed.notify();
        }
    }

    /// instead of `reply`: an HTTP status without a message
    void finish(int status) {
        synchronized (_mutex) {
            _status = status;
            _changed.notify();
        }
    }

    version (unittest) {
        @property McpReply[] replies() { return _replies; }
        @property int status() { return _status; }
        @property string startedSession() { return _newSession; }
    }

    private struct Answer {
        McpReply[] replies;
        int status;
        string newSession;
        bool started;
    }

    /// what came since the last call, after waiting for it at most `time`
    private Answer wait(Duration time) {
        synchronized (_mutex) {
            if (!_replies.length && !_status)
                _changed.wait(time);
            auto res = Answer(_replies, _status, _newSession, _started);
            _replies = null;
            return res;
        }
    }
}

/// Fills `exchange` with the message, after checking that the headers say the same. Throws an HttpException if it can't be used;
/// `error`: what the client gets then
void readMessage(ref const HttpRequest request, string text, HttpExchange exchange, out JSONValue error) {
    import std.algorithm : canFind;
    import std.utf : validate;
    void refuse(const(JSONValue)* id, McpError code, string message) {
        error = errorJson(id, code, message);
        throw new HttpException(400, message);
    }
    JSONValue message;
    try {
        validate(text);
        message = parseJSON(text, 200);
    } catch (Exception e) { // the client gets it
        refuse(null, McpError.Parse, "The message isn't valid JSON: " ~ e.msg);
    }
    if (message.type != JSONType.object)
        refuse(null, McpError.InvalidRequest, "The message isn't a JSON object");
    const(JSONValue)* id = "id" in message;
    string method = text_("method" in message);
    exchange.message = text;
    exchange.isNotification = !id || !method; // also an answer of the client
    exchange.sessionId = request.header("mcp-session-id");

    const(JSONValue)* params = "params" in message;
    const(JSONValue)* meta = member(params, "_meta");
    string bodyVersion = text_(member(meta, "io.modelcontextprotocol/protocolVersion"));
    string headerVersion = request.header("mcp-protocol-version");
    if (!bodyVersion && !MCP_VERSIONS.canFind(headerVersion)) {
        // with handshake
        if (headerVersion && !MCP_HANDSHAKE_VERSIONS.canFind(headerVersion) && method != "initialize")
            refuse(id, McpError.InvalidRequest, "Unsupported protocol version: " ~ headerVersion);
        exchange.isInitialize = method == "initialize" && id;
        return;
    }
    exchange.isModern = true;
    if (exchange.isNotification)
        return; // the version has none that matters here
    void compare(string header, string inHeader, string inMessage) {
        if (inHeader is null || inHeader != inMessage)
            refuse(id, McpError.HeaderMismatch, "Header mismatch: " ~ header ~ (inHeader is null ? " is missing" : " isn't as in the message"));
    }
    compare("MCP-Protocol-Version", headerVersion, bodyVersion);
    compare("Mcp-Method", request.header("mcp-method"), method);
    if (method == "tools/call")
        compare("Mcp-Name", decodedHeader(request.header("mcp-name")), text_(member(params, "name")));
}

/// null if `object` isn't one or has no such member
private const(JSONValue)* member(const(JSONValue)* object, string name) {
    return object && object.type == JSONType.object ? name in *object : null;
}

/// null if it isn't a string
private string text_(const(JSONValue)* value) {
    return value && value.type == JSONType.string ? value.str : null;
}

/// a header's value that can be in the form `=?base64?...?=`; null if that is damaged
private string decodedHeader(string value) {
    import std.algorithm : endsWith, startsWith;
    import std.base64 : Base64, Base64Exception;
    enum START = "=?base64?", END = "?=";
    if (value.length < START.length + END.length || !value.startsWith(START) || !value.endsWith(END))
        return value;
    try
        return cast(string)Base64.decode(value[START.length .. $ - END.length]).idup;
    catch (Base64Exception e) // the caller refuses it
        return null;
}

/// Accepts connections from this computer
final class HttpListener {
    private Socket[] _sockets;
    private bool _isLocal;
    private string delegate() _token;
    private void delegate(HttpExchange) _onExchange;
    private void delegate(HttpExchange) _onGone;
    private Thread _thread;
    private Mutex _mutex;
    private bool _stopped;
    private Connection[] _connections;
    /// those without a thread yet
    private Connection[] _waiting;
    private Condition _hasWaiting;

    /// `token` returns the one that is valid now, null if there is none. `onExchange` gets the messages, `onGone` those whose clients didn't wait for the answer. All are called in the connections'
    /// threads. Throws a SocketException if the port can't be used
    this(McpAddress address, string delegate() token, void delegate(HttpExchange) onExchange, void delegate(HttpExchange) onGone) {
        _isLocal = address.isLocal;
        _token = token;
        _onExchange = onExchange;
        _onGone = onGone;
        _mutex = new Mutex();
        _hasWaiting = new Condition(_mutex);
        scope(failure) closeSockets();
        version (OSX) { // there, a port can be used for one address and by another program for all: agents would get the wrong one
            if (!address.isIPv6 && answers(new InternetAddress("127.0.0.1", address.port)))
                throw new SocketException("The port is used already");
        }
        if (address.host != "localhost") {
            _sockets ~= listen(address.isIPv6 ? new Internet6Address(address.host, address.port) : new InternetAddress(address.host, address.port));
            return;
        }
        // both: programs use the one or the other for localhost, and another program could wait at the second one for the token
        _sockets ~= listen(new InternetAddress("127.0.0.1", address.port));
        try
            _sockets ~= listen(new Internet6Address("::1", address.port));
        catch (SocketOSException e) {
            if (!isMissingAddress(e.errorCode))
                throw e;
            // no IPv6 on this computer
        }
    }

    private static bool isMissingAddress(int error) {
        version (Windows) {
            import core.sys.windows.winsock2 : WSAEADDRNOTAVAIL, WSAEAFNOSUPPORT;
            return error == WSAEADDRNOTAVAIL || error == WSAEAFNOSUPPORT;
        } else {
            import core.stdc.errno : EADDRNOTAVAIL, EAFNOSUPPORT;
            return error == EADDRNOTAVAIL || error == EAFNOSUPPORT;
        }
    }

    version (OSX)
    private static bool answers(Address address) {
        try {
            auto socket = new TcpSocket(address);
            socket.close();
            return true;
        } catch (SocketException e) { // nobody is there
            return false;
        }
    }

    private static Socket listen(Address address) {
        auto socket = new TcpSocket(address.addressFamily);
        scope(failure) socket.close();
        keepForThisProcess(socket);
        version (Windows) // there, another program could use the same port
            socket.setOption(SocketOptionLevel.SOCKET, cast(SocketOption)~4, 1); // SO_EXCLUSIVEADDRUSE
        else // the port can be used again right after the last IDE has closed
            socket.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
        if (address.addressFamily == AddressFamily.INET6) // the same on all systems: `::` is without IPv4
            socket.setOption(SocketOptionLevel.IPV6, SocketOption.IPV6_V6ONLY, 1);
        socket.bind(address);
        socket.listen(16);
        socket.blocking = false; // a client can leave before it is accepted
        return socket;
    }

    void start() {
        // All now, and used again and again: later the system may not give any more, and the stack of a thread that has ended stays
        // until the garbage collector finds it
        foreach (i; 0 .. THREADS)
            startThread(&serveConnections);
        _thread = startThread(&acceptAll);
    }

    private static Thread startThread(void delegate() run) {
        auto thread = new Thread(run);
        thread.isDaemon = true;
        thread.start();
        return thread;
    }

    /// closes the port and all connections; unfinished answers are lost. Waits a moment for the thread
    void stop() {
        synchronized (_mutex) {
            _stopped = true;
            foreach (connection; _connections)
                connection.stop();
            foreach (connection; _waiting)
                connection.close(); // no thread does it
            _waiting = null;
            _hasWaiting.notifyAll();
        }
        if (_thread)
            _thread.join();
        else
            closeSockets();
    }

    private void closeSockets() {
        foreach (socket; _sockets)
            socket.close();
        _sockets = null;
    }

    private void acceptAll() {
        scope(exit) closeSockets();
        auto set = new SocketSet();
        for (;;) {
            synchronized (_mutex)
                if (_stopped)
                    return;
            set.reset();
            foreach (socket; _sockets)
                set.add(socket);
            if (Socket.select(set, null, null, 100.msecs) <= 0)
                continue;
            foreach (socket; _sockets) {
                if (!set.isSet(socket))
                    continue;
                try
                    accept(socket.accept());
                catch (Exception e) { // the client is gone already, or there are too many open files: others can still come
                    Thread.sleep(50.msecs);
                }
            }
        }
    }

    private void accept(Socket client) {
        import std.algorithm.searching : count;
        scope(failure) client.close();
        keepForThisProcess(client);
        client.blocking = true;
        auto connection = new Connection(_isLocal, _token, _onExchange, _onGone, client);
        bool refused;
        synchronized (_mutex) {
            refused = _stopped || _connections.length >= MAX_CONNECTIONS
                || (!_isLocal && _connections.count!(c => !atomicLoad(c._isKnown) && c._from == connection._from) >= MAX_UNKNOWN);
            if (!refused) {
                _connections ~= connection;
                _waiting ~= connection;
                _hasWaiting.notify();
            }
        }
        if (refused) {
            client.close();
        }
    }

    private void serveConnections() {
        for (;;) {
            Connection connection;
            synchronized (_mutex) {
                while (!_waiting.length && !_stopped)
                    _hasWaiting.wait();
                if (_stopped)
                    return; // stop() has ended the connections
                connection = _waiting[0];
                _waiting = _waiting[1 .. $];
            }
            connection.run();
            remove_(connection);
        }
    }

    private void remove_(Connection connection) {
        import std.algorithm : filter;
        import std.array : array;
        synchronized (_mutex)
            _connections = _connections.filter!(c => c !is connection).array;
        connection.close();
    }
}

/// programs started by the IDE don't get it: they would keep the connection or the port open
private void keepForThisProcess(Socket socket) {
    version (Windows) {
        import core.sys.windows.winbase : HANDLE_FLAG_INHERIT, SetHandleInformation;
        import core.sys.windows.winnt : HANDLE;
        SetHandleInformation(cast(HANDLE)socket.handle, HANDLE_FLAG_INHERIT, 0);
    } else {
        import core.sys.posix.fcntl : F_SETFD, FD_CLOEXEC, fcntl;
        fcntl(socket.handle, F_SETFD, FD_CLOEXEC);
    }
}

/// The last socket function failed only because of a signal. The garbage collector stops the threads with one, and functions with a
/// time limit aren't continued after it
private bool wasInterrupted() {
    version (Windows) {
        return false; // there are no signals
    } else {
        import core.stdc.errno : EINTR, errno;
        return errno == EINTR;
    }
}

private final class Connection {
    private bool _isLocal;
    private string delegate() _token;
    private void delegate(HttpExchange) _onExchange;
    private void delegate(HttpExchange) _onGone;
    private Socket _socket;
    private Mutex _mutex;
    private bool _stopped;
    private bool _closed;
    /// the client's computer
    private string _from;
    /// the client has shown the token
    private shared bool _isKnown;

    /// how often a client that waits is looked after, and how long an answer may take until the client gets a sign of life
    version (unittest)
        private enum Duration CHECK_TIME = 20.msecs, STREAM_TIME = 100.msecs;
    else
        private enum Duration CHECK_TIME = 250.msecs, STREAM_TIME = 3.seconds;
    /// then again after this time
    private enum Duration ALIVE_TIME = 15.seconds;

    this(bool isLocal, string delegate() token, void delegate(HttpExchange) onExchange, void delegate(HttpExchange) onGone, Socket socket) {
        _isLocal = isLocal;
        _token = token;
        _onExchange = onExchange;
        _onGone = onGone;
        _socket = socket;
        _from = computerOf(socket.remoteAddress);
        _mutex = new Mutex();
    }

    /// without the port; of an IPv6 address only the network, in which a computer can have any number of addresses
    private static string computerOf(Address address) {
        import std.conv : to;
        if (auto a = cast(Internet6Address)address)
            return to!string(a.addr[0 .. 8]);
        return address.toAddrString;
    }

    /// from another thread: reading and writing end
    void stop() {
        synchronized (_mutex) {
            _stopped = true;
            if (!_closed)
                _socket.shutdown(SocketShutdown.BOTH);
        }
    }

    private void close() {
        synchronized (_mutex) {
            if (!_closed)
                _socket.close();
            _closed = true;
        }
    }

    private void run() {
        try {
            _socket.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, SEND_TIME);
            _socket.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, 1);
            JSONValue error = JSONValue(null);
            try
                serve(error);
            catch (HttpException e) {
                if (!e.status)
                    return;
                string[] headers;
                if (e.status == 401)
                    headers ~= "WWW-Authenticate: Bearer";
                if (e.status == 405)
                    headers ~= "Allow: POST, DELETE";
                if (error.isNull)
                    sendAnswer(e.status, "text/plain; charset=utf-8", e.msg ~ "\n", headers);
                else
                    sendAnswer(e.status, "application/json", error.toString(JSONOptions.doNotEscapeSlashes), headers);
            }
            end();
        } catch (Exception e) { // the client is gone: nobody to tell it
            return;
        }
    }

    /// the client gets all of the answer: closing with unread input would throw it away
    private void end() {
        _socket.shutdown(SocketShutdown.SEND);
        ubyte[4096] rest = void;
        immutable MonoTime until = MonoTime.currTime + 2.seconds;
        while (receive(rest[], until) > 0) {
        }
    }

    private ptrdiff_t receive(ubyte[] buffer, MonoTime until) {
        for (;;) {
            immutable Duration left = until - MonoTime.currTime;
            if (left < 1.msecs)
                return 0;
            _socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, left);
            immutable ptrdiff_t count = _socket.receive(buffer);
            if (count >= 0 || !wasInterrupted)
                return count;
        }
    }

    private void serve(out JSONValue error) {
        error = JSONValue(null);
        MonoTime until = MonoTime.currTime + HEAD_TIME;
        auto reader = HttpReader((ubyte[] buffer) => receive(buffer, until));
        HttpRequest request = reader.readHead();
        checkClient(request, _isLocal, _token());
        atomicStore(_isKnown, true);
        auto exchange = new HttpExchange();
        if (request.method == "DELETE") {
            exchange.isDelete = true;
            exchange.sessionId = request.header("mcp-session-id");
        } else if (request.method == "POST") {
            until = MonoTime.currTime + BODY_TIME;
            string text = reader.readBody(request, () { send("HTTP/1.1 100 Continue\r\n\r\n"); });
            readMessage(request, text, exchange, error);
        } else {
            throw new HttpException(405, "Only POST and DELETE are supported");
        }
        _onExchange(exchange);
        bool answered;
        scope(exit) if (!answered)
            _onGone(exchange);
        answered = answer(exchange, request.lists("accept", "text/event-stream"));
    }

    /// waits for the answer and sends it. `canStream`: the client accepts several messages as events. Returns false if the client
    /// didn't wait
    private bool answer(HttpExchange exchange, bool canStream) {
        bool streams, started;
        MonoTime next;
        for (;;) {
            HttpExchange.Answer a = exchange.wait(CHECK_TIME);
            synchronized (_mutex)
                if (_stopped)
                    return false;
            if (a.status) {
                sendAnswer(a.status, null, null, null);
                return true;
            }
            foreach (r; a.replies) {
                if (!streams && r.last && r.line) {
                    string[] headers = a.newSession ? ["Mcp-Session-Id: " ~ a.newSession] : null;
                    sendAnswer(statusOf(r, exchange.isModern), "application/json", r.line, headers);
                    return true;
                }
                if (!canStream && !r.last)
                    continue;
                if (!streams)
                    startStream();
                streams = true;
                if (r.line)
                    send("data: " ~ r.line ~ "\n\n");
                if (r.last)
                    return true;
                next = MonoTime.currTime + ALIVE_TIME;
            }
            if (isGone())
                return false;
            if (a.started && !started) {
                started = true;
                next = MonoTime.currTime + STREAM_TIME;
            }
            if (canStream && started && MonoTime.currTime >= next) {
                if (!streams)
                    startStream();
                else
                    send(":\n\n"); // a comment
                streams = true;
                next = MonoTime.currTime + ALIVE_TIME;
            }
        }
    }

    private static int statusOf(McpReply r, bool modern) {
        switch (r.error) {
            case McpError.Parse:
            case McpError.InvalidRequest:
            case McpError.UnsupportedProtocolVersion:
                return 400;
            case McpError.MethodNotFound:
                return modern ? 404 : 200; // for clients with handshake, 404 means that their session has ended
            default:
                return 200;
        }
    }

    /// the client has closed the connection
    private bool isGone() {
        auto set = new SocketSet(1);
        set.add(_socket);
        if (Socket.select(set, null, null, Duration.zero) <= 0)
            return false;
        ubyte[1] next;
        immutable ptrdiff_t count = _socket.receive(next[], SocketFlags.PEEK);
        return count == 0 || (count < 0 && !wasInterrupted);
    }

    private void startStream() {
        send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\n"
            ~ "Connection: close\r\n\r\n");
    }

    private void sendAnswer(int status, string type, string content, string[] headers) {
        import std.conv : to;
        string head = "HTTP/1.1 " ~ to!string(status) ~ " " ~ statusText(status) ~ "\r\n";
        if (type)
            head ~= "Content-Type: " ~ type ~ "\r\n";
        if (status != 204)
            head ~= "Content-Length: " ~ to!string(content.length) ~ "\r\n";
        foreach (header; headers)
            head ~= header ~ "\r\n";
        send(head ~ "Cache-Control: no-store\r\nConnection: close\r\n\r\n" ~ content);
    }

    private void send(const(char)[] text) {
        while (text.length) {
            immutable ptrdiff_t count = _socket.send(text);
            if (count < 0 && wasInterrupted)
                continue;
            if (count <= 0)
                throw new HttpException(0, "The connection was closed");
            text = text[count .. $];
        }
    }
}

private string statusText(int status) {
    switch (status) {
        case 200: return "OK";
        case 202: return "Accepted";
        case 204: return "No Content";
        case 400: return "Bad Request";
        case 401: return "Unauthorized";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 413: return "Content Too Large";
        case 417: return "Expectation Failed";
        case 431: return "Request Header Fields Too Large";
        case 500: return "Internal Server Error";
        case 505: return "HTTP Version Not Supported";
        default: return "Error";
    }
}

version (unittest) private HttpReader readerOf(string text, size_t part) {
    size_t at;
    return HttpReader((ubyte[] buffer) {
        import std.algorithm : min;
        immutable size_t count = min(part, buffer.length, text.length - at);
        buffer[0 .. count] = cast(const(ubyte)[])text[at .. at + count];
        at += count;
        return cast(ptrdiff_t)count;
    });
}

/// requests in parts, and such that aren't valid
unittest {
    import std.array : replicate;
    import std.conv : to;
    enum POST = "POST /mcp?x=1 HTTP/1.1\r\nHost: localhost:1\r\n";
    foreach (part; [1, 2, 3, 7, 4096]) {
        HttpReader reader = readerOf("\r\n" ~ POST ~ "ACCEPT: application/json, Text/Event-Stream;q=0.5\r\nA:\t b c \t\r\nContent-Length: 4\r\n\r\nabcdrest", part);
        HttpRequest request = reader.readHead();
        assert(request.method == "POST" && request.path == "/mcp" && request.header("host") == "localhost:1");
        assert(request.header("a") == "b c" && request.header("b") is null && !request.has("b"));
        assert(request.lists("accept", "text/event-stream") && !request.lists("accept", "text"));
        assert(reader.readBody(request, null) == "abcd");

        reader = readerOf(POST ~ "Transfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n3\r\nab\n\r\nA;x=y\r\n0123456789\r\n0\r\nT: 1\r\n\r\nrest", part);
        request = reader.readHead();
        int goOn;
        assert(reader.readBody(request, () { goOn++; }) == "ab\n0123456789" && goOn == 1);
    }

    static int status(string text, size_t part) {
        try {
            HttpReader reader = readerOf(text, part);
            HttpRequest request = reader.readHead();
            reader.readBody(request, () {});
        } catch (HttpException e) {
            return e.status;
        }
        return 200;
    }
    immutable string huge = to!string(MAX_BODY + 1);
    foreach (part; [1, 4096]) {
        int[string] wrong = [
            "": 0,
            "POST /mcp HTTP/1.1\r\nHost: x": 0,
            POST ~ "Content-Length: 3\r\n\r\nab": 0,
            "POST /mcp\r\n\r\n": 400,
            "POST  HTTP/1.1\r\n\r\n": 400,
            "P\x01ST /mcp HTTP/1.1\r\n\r\n": 400,
            "POST /mcp HTTP/2\r\n\r\n": 505,
            POST ~ "no colon\r\n\r\n": 400,
            POST ~ "Name : x\r\n\r\n": 400,
            POST ~ " folded: x\r\n\r\n": 400,
            POST ~ "A: x\ny\r\n\r\n": 400,
            POST ~ "Content-Length: -1\r\n\r\n": 400,
            POST ~ "Content-Length: \r\n\r\n": 400,
            POST ~ "Content-Length: 1\r\nContent-Length: 1\r\n\r\na": 400,
            POST ~ "Content-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\na": 400,
            POST ~ "Transfer-Encoding: gzip\r\n\r\n": 400,
            POST ~ "Transfer-Encoding: chunked\r\n\r\nx\r\n": 400,
            POST ~ "Transfer-Encoding: chunked\r\n\r\n1\r\nabc\r\n": 400,
            POST ~ "Transfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFFFFFF\r\n": 413,
            POST ~ "Content-Length: " ~ huge ~ "\r\n\r\n": 413,
            POST ~ "Content-Length: 99999999999999999999999\r\n\r\n": 413,
            POST ~ "Expect: miracles\r\n\r\n": 417,
            "x".replicate(MAX_HEAD + 1): 431,
            POST ~ ("A: " ~ "x".replicate(100) ~ "\r\n").replicate(MAX_HEAD / 100): 431,
        ];
        foreach (text, expected; wrong)
            assert(status(text, part) == expected, to!string(status(text, part)) ~ " for " ~ text[0 .. text.length < 200 ? $ : 200]);
        assert(status(POST ~ "\r\n", part) == 200);
    }
}

/// who may connect
unittest {
    static int statusAt(bool isLocal, string path, string[] headers...) {
        string text = "POST " ~ path ~ " HTTP/1.1\r\n";
        foreach (h; headers)
            text ~= h ~ "\r\n";
        HttpRequest request = readerOf(text ~ "\r\n", 4096).readHead();
        try
            checkClient(request, isLocal, "secret");
        catch (HttpException e)
            return e.status;
        return 200;
    }
    static int status(string path, string[] headers...) {
        return statusAt(true, path, headers);
    }
    enum TOKEN = "Authorization: Bearer secret";
    foreach (host; ["localhost", "LocalHost:8765", "127.0.0.1:1", "127.0.0.2:8765", "127.0.0.1", "[::1]:1", "[::1]"])
        assert(status("/mcp", "Host: " ~ host, TOKEN) == 200, host);
    foreach (host; ["example.com", "localhost.example.com", "127.0.0.1.example.com", "127.example.com", "127.0.0.example:1", "[::1", "::1", "[::2]", ":1", "localhost:1@example.com", "", "192.168.0.1:8765", "localhost:x"])
        assert(status("/mcp", "Host: " ~ host, TOKEN) == 403, host);
    assert(status("/mcp", TOKEN) == 403);
    // other computers can connect: under any name, but the rest is checked
    foreach (host; ["pc.example.com:1", "192.168.0.1:8765", "localhost"]) {
        assert(statusAt(false, "/mcp", "Host: " ~ host, TOKEN) == 200, host);
        assert(statusAt(false, "/mcp", "Host: " ~ host) == 401 && statusAt(false, "/mcp", "Host: " ~ host, "Authorization: Bearer x") == 401);
        assert(statusAt(false, "/mcp", "Host: " ~ host, TOKEN, "Origin: http://" ~ host) == 403);
    }
    enum HOST = "Host: localhost:1";
    foreach (origin; ["http://localhost:1", "https://example.com", "null", ""])
        assert(status("/mcp", HOST, TOKEN, "Origin: " ~ origin) == 403);
    assert(status("/", HOST, TOKEN) == 404 && status("/mcp/", HOST, TOKEN) == 404);
    assert(status("/mcp", HOST, "authorization: bearer  secret") == 200);
    foreach (wrong; ["", "secret", "Bearer", "Bearer ", "Bearer secre", "Bearer secret2", "Bearer Secret", "Basic secret"])
        assert(status("/mcp", HOST, "Authorization: " ~ wrong) == 401, wrong);
    assert(status("/mcp", HOST) == 401 && status("/mcp", HOST, TOKEN, TOKEN) == 400 && status("/mcp", HOST, HOST, TOKEN) == 400);
    HttpRequest empty = readerOf("POST /mcp HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \r\n\r\n", 9).readHead();
    try {
        checkClient(empty, true, ""); // the IDE has no token
        assert(false);
    } catch (HttpException e) {
        assert(e.status == 401);
    }
}

/// what the message and its headers say
unittest {
    static HttpExchange read(string headers, string message, int expected = 200, int code = 0) {
        import std.conv : to;
        HttpRequest request = readerOf("POST /mcp HTTP/1.1\r\n" ~ headers ~ "\r\n", 4096).readHead();
        auto exchange = new HttpExchange();
        JSONValue error = JSONValue(null);
        int status = 200;
        try
            readMessage(request, message, exchange, error);
        catch (HttpException e)
            status = e.status;
        assert(status == expected, to!string(status) ~ ": " ~ message);
        assert(code ? error["error"]["code"].integer == code : error.isNull, message);
        return exchange;
    }
    HttpExchange e = read("Mcp-Session-Id: s\r\nMCP-Protocol-Version: 2025-11-25\r\n", `{"id": 1, "method": "tools/list"}`);
    assert(!e.isModern && !e.isInitialize && !e.isNotification && e.sessionId == "s");
    e = read("", `{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}`);
    assert(!e.isModern && e.isInitialize && e.sessionId is null);
    assert(read("", `{"method": "notifications/initialized"}`).isNotification && read("", `{"id": 1, "result": {}}`).isNotification);
    read("MCP-Protocol-Version: 2024-11-05\r\n", `{"id": 1, "method": "ping"}`, 400, McpError.InvalidRequest);
    read("", "{", 400, McpError.Parse);
    read("", "", 400, McpError.InvalidRequest);
    read("", "\"\xFF\"", 400, McpError.Parse);
    read("", "[]", 400, McpError.InvalidRequest);

    enum META = `"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}`;
    enum LIST = `{"id": 1, "method": "tools/list", "params": {` ~ META ~ `}}`;
    enum CALL = `{"id": 1, "method": "tools/call", "params": {"name": "build", ` ~ META ~ `}}`;
    enum VERSION = "MCP-Protocol-Version: 2026-07-28\r\n";
    e = read(VERSION ~ "Mcp-Method: tools/list\r\n", LIST);
    assert(e.isModern && !e.isNotification);
    assert(read(VERSION ~ "Mcp-Method: tools/call\r\nMcp-Name: build\r\n", CALL).isModern);
    assert(read(VERSION ~ "Mcp-Method: tools/call\r\nMcp-Name: =?base64?YnVpbGQ=?=\r\n", CALL).isModern);
    foreach (headers; ["", VERSION, "Mcp-Method: tools/list\r\n", VERSION ~ "Mcp-Method: tools/call\r\n", "MCP-Protocol-Version: 2025-11-25\r\nMcp-Method: tools/list\r\n"])
        read(headers, LIST, 400, McpError.HeaderMismatch);
    foreach (name; ["", "Mcp-Name: check\r\n", "Mcp-Name: =?base64?Y2hlY2s=?=\r\n", "Mcp-Name: =?base64?*?=\r\n"])
        read(VERSION ~ "Mcp-Method: tools/call\r\n" ~ name, CALL, 400, McpError.HeaderMismatch);
    read(VERSION ~ "Mcp-Method: tools/list\r\n", `{"id": 1, "method": "tools/list"}`, 400, McpError.HeaderMismatch);
}

/// over the network: a fast answer, several messages, clients that leave, and a port that is taken
unittest {
    import core.atomic : atomicLoad, atomicOp;
    import std.algorithm : canFind, endsWith, startsWith;
    import std.conv : to;

    shared int gone;
    HttpListener listener;
    void onExchange(HttpExchange e) {
        if (e.isDelete) {
            e.finish(204);
        } else if (e.isNotification) {
            e.finish(202);
        } else if (e.message.canFind("slow")) {
            e.started();
            e.reply(McpReply(`{"n":1}`, false));
            auto thread = new Thread(() {
                Thread.sleep(20.msecs);
                e.reply(McpReply(`{"n":2}`, true));
            });
            thread.isDaemon = true;
            thread.start();
        } else if (e.message.canFind("late")) {
            auto thread = new Thread(() {
                if (e.message.canFind("late work"))
                    e.started();
                Thread.sleep(400.msecs); // longer than STREAM_TIME
                if (e.message.canFind("late status")) {
                    e.finish(404);
                } else {
                    e.newSession = "abc";
                    e.reply(McpReply(`{"ok":1}`, true));
                }
            });
            thread.isDaemon = true;
            thread.start();
        } else if (e.message.canFind("cancelled")) {
            e.reply(McpReply(null, true));
        } else if (!e.message.canFind("never")) {
            e.newSession = "abc";
            e.reply(McpReply(`{"ok":1}`, true));
        }
    }
    // a free port; another program can take it in between
    ushort port;
    foreach (attempt; 0 .. 20) {
        auto probe = new TcpSocket();
        probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        port = to!ushort(probe.localAddress.toPortString);
        probe.close();
        try {
            listener = new HttpListener(McpAddress("localhost", port), () => "secret", &onExchange, (HttpExchange e) { atomicOp!"+="(gone, 1); });
            break;
        } catch (SocketException e) { // tried again
            continue;
        }
    }
    assert(listener);
    listener.start();
    scope(exit) if (listener) listener.stop();

    Socket connect() {
        auto socket = new TcpSocket(new InternetAddress("127.0.0.1", port));
        socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 20.seconds);
        return socket;
    }
    enum HEADERS = " /mcp HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret\r\nAccept: application/json, text/event-stream\r\n";
    string post(string message) {
        return "POST" ~ HEADERS ~ "Content-Length: " ~ to!string(message.length) ~ "\r\n\r\n" ~ message;
    }
    string ask(string request) {
        Socket socket = connect();
        scope(exit) socket.close();
        socket.send(request);
        string res;
        char[1000] buffer;
        for (;;) {
            immutable ptrdiff_t count = socket.receive(buffer[]);
            if (count <= 0)
                return res;
            res ~= buffer[0 .. count];
        }
    }
    string a = ask(post(`{"id": 1, "method": "x"}`));
    assert(a.startsWith("HTTP/1.1 200 OK\r\n") && a.endsWith("\r\n\r\n{\"ok\":1}") && a.canFind("Mcp-Session-Id: abc\r\n"), a);
    a = ask(post(`{"id": 1, "method": "slow"}`));
    assert(a.canFind("text/event-stream") && a.endsWith("\r\n\r\ndata: {\"n\":1}\n\ndata: {\"n\":2}\n\n"), a);
    a = ask(post(`{"id": 1, "method": "cancelled"}`));
    assert(a.canFind("text/event-stream") && a.endsWith("\r\n\r\n"), a);
    assert(ask(post(`{"method": "x"}`)).startsWith("HTTP/1.1 202 "));
    assert(ask("DELETE" ~ HEADERS ~ "\r\n").startsWith("HTTP/1.1 204 "));
    assert(ask("GET" ~ HEADERS ~ "\r\n").canFind("Allow: POST, DELETE\r\n"));
    assert(ask("POST /mcp HTTP/1.1\r\nHost: localhost\r\n\r\n").canFind("WWW-Authenticate: Bearer\r\n"));
    assert(ask(post("{")).canFind("-32700"));
    assert(ask("nonsense\r\n\r\n").startsWith("HTTP/1.1 400 "));
    assert(!atomicLoad(gone));
    foreach (i; 0 .. THREADS + 10) // the threads are used again
        assert(ask(post(`{"method": "x"}`)).startsWith("HTTP/1.1 202 "));
    // the UI thread is busy: nothing is sent that would spoil the status or lose the session
    a = ask(post(`{"id": 1, "method": "late status"}`));
    assert(a.startsWith("HTTP/1.1 404 ") && !a.canFind("event-stream"), a);
    a = ask(post(`{"id": 1, "method": "late session"}`));
    assert(a.canFind("Mcp-Session-Id: abc\r\n") && a.endsWith("\r\n\r\n{\"ok\":1}"), a);
    a = ask(post(`{"id": 1, "method": "late work"}`));
    assert(a.canFind("text/event-stream") && a.endsWith("\r\n\r\ndata: {\"ok\":1}\n\n"), a);

    // the client leaves
    Socket leaves = connect();
    leaves.send(post(`{"id": 1, "method": "never"}`));
    leaves.close();
    immutable MonoTime end = MonoTime.currTime + 20.seconds;
    while (!atomicLoad(gone) && MonoTime.currTime < end)
        Thread.sleep(10.msecs);
    assert(atomicLoad(gone) == 1);

    // other computers can connect: one of them can't take all threads without the token
    listener._isLocal = false;
    Socket[] silent;
    scope(exit) foreach (s; silent) s.close();
    foreach (i; 0 .. MAX_UNKNOWN)
        silent ~= connect();
    Socket refused = connect();
    scope(exit) refused.close();
    char[10] buffer;
    assert(refused.receive(buffer[]) <= 0);
    silent[0].send(post(`{"id": 1, "method": "never"}`)); // has the token: doesn't count any more
    immutable MonoTime known = MonoTime.currTime + 20.seconds;
    while (!ask(post(`{"method": "x"}`)).startsWith("HTTP/1.1 202 "))
        assert(MonoTime.currTime < known);
    listener._isLocal = true;

    bool taken;
    try
        new HttpListener(McpAddress("localhost", port), null, null, null);
    catch (SocketException e)
        taken = true;
    assert(taken);

    // the IDE closes: a client that waits is told, and the port is free
    Socket waits = connect();
    scope(exit) waits.close();
    waits.send(post(`{"id": 1, "method": "never"}`));
    Thread.sleep(50.msecs);
    listener.stop();
    listener = null;
    char[10] nothing;
    assert(waits.receive(nothing[]) <= 0);
    foreach (host; ["127.0.0.1", "::1"]) // one address only
        try
            new HttpListener(McpAddress(host, port), null, null, null).stop();
        catch (SocketException e) // no IPv6 on this computer
            assert(host == "::1", e.msg);
    auto again = new HttpListener(McpAddress("localhost", port), null, null, null);
    again.stop();
}
