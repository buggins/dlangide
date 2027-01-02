/// The agents that use the IDE over HTTP (#807): which messages belong to the same one
module dlangide.mcp.httpclients;

import core.time : MonoTime;
import dlangide.mcp.http : HttpExchange;
import dlangide.mcp.server;
import dlangui.core.logger : Log;

/// more sessions aren't kept: many clients don't say when they are done
private enum size_t MAX_SESSIONS = 50;

/// Clients with handshake have a session; each message of the others stands for itself. Not thread safe
final class McpHttpClients {
    private static final class Session {
        string id;
        McpServer server;
        MonoTime used;
    }

    private McpServer delegate() _newServer;
    private Session[] _sessions;
    /// a server for each message without a session that isn't answered yet
    private McpServer[HttpExchange] _single;

    private string delegate() _newId;

    /// `newServer`: for a new client; `newId`: a random text for a new session
    this(McpServer delegate() newServer, string delegate() newId) {
        _newServer = newServer;
        _newId = newId;
    }

    void receive(HttpExchange exchange) {
        if (exchange.isModern) {
            if (exchange.isNotification)
                exchange.finish(202);
            else
                receiveSingle(exchange);
            return;
        }
        if (exchange.isInitialize) {
            startSession(exchange);
            return;
        }
        Session session;
        foreach (s; _sessions)
            if (exchange.sessionId && s.id == exchange.sessionId)
                session = s;
        if (!session) {
            exchange.finish(exchange.sessionId ? 404 : 400); // 404: the client starts a new one
        } else if (exchange.isDelete) {
            end(session);
            exchange.finish(204);
        } else {
            session.used = MonoTime.currTime;
            if (exchange.isNotification) {
                session.server.receive(exchange.message, (McpReply r) {}); // nothing is sent for it
                exchange.finish(202);
            } else {
                exchange.started();
                session.server.receive(exchange.message, &exchange.reply);
            }
        }
    }

    /// the client didn't wait for the answer
    void gone(HttpExchange exchange) {
        // in a session that can also be a bad connection: the client has to cancel the call
        if (McpServer* server = exchange in _single) {
            McpServer s = *server;
            _single.remove(exchange);
            s.close();
        }
    }

    /// cancels all calls
    void close() {
        foreach (session; _sessions.dup)
            end(session);
        McpServer[] single = _single.values;
        _single = null;
        foreach (server; single)
            server.close();
    }

    private void receiveSingle(HttpExchange exchange) {
        McpServer server = _newServer();
        _single[exchange] = server;
        exchange.started();
        server.receive(exchange.message, (McpReply r) {
            if (r.last)
                _single.remove(exchange);
            exchange.reply(r);
        });
    }

    private void startSession(HttpExchange exchange) {
        string id;
        try
            id = _newId();
        catch (Exception e) { // this is the UI thread: the IDE would end
            Log.e("MCP: no id for a session: ", e.msg);
            exchange.finish(500);
            return;
        }
        auto session = new Session();
        session.server = _newServer();
        session.server.canNotify = false;
        session.used = MonoTime.currTime;
        session.server.receive(exchange.message, (McpReply r) {
            if (!r.error) {
                session.id = id;
                exchange.newSession = session.id;
            }
            exchange.reply(r);
        });
        if (!session.id)
            return;
        if (_sessions.length >= MAX_SESSIONS)
            endOldest();
        _sessions ~= session;
    }

    private void endOldest() {
        Session oldest;
        foreach (s; _sessions)
            if (!s.server.busy && (!oldest || s.used < oldest.used))
                oldest = s;
        if (oldest)
            end(oldest);
    }

    private void end(Session session) {
        import std.algorithm : filter;
        import std.array : array;
        _sessions = _sessions.filter!(s => s !is session).array;
        session.server.close();
    }
}

unittest {
    import std.algorithm : canFind;
    import std.conv : to;
    import std.json : parseJSON;
    import dlangide.mcp.token : randomText;
    bool noRandom;
    McpCall[] calls;
    auto clients = new McpHttpClients(() {
        auto server = new McpServer("t", "1", "", (string line) { assert(false, line); });
        McpTool tool = {name: "wait", title: "Wait", description: "", access: McpAccess.read};
        tool.run = (McpCall call) { calls ~= call; };
        server.addTool(tool);
        return server;
    }, () {
        if (noRandom)
            throw new Exception("too many open files");
        return randomText();
    });
    HttpExchange send(string message, string session = null, bool modern = false) {
        auto e = HttpExchange.forTest();
        e.message = message;
        e.sessionId = session;
        e.isModern = modern;
        e.isInitialize = message.canFind(`"initialize"`);
        e.isNotification = !message.canFind(`"id"`);
        clients.receive(e);
        return e;
    }
    enum INIT = `{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}`;
    enum WAIT = `{"id": 1, "method": "tools/call", "params": {"name": "wait"}}`;
    enum MODERN = `{"id": 1, "method": "tools/call", "params": {"name": "wait", "_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}}}}`;

    // two sessions with the same ids
    string a = send(INIT).startedSession, b = send(INIT).startedSession;
    assert(a.length >= 32 && a != b);
    HttpExchange inA = send(WAIT, a), inB = send(WAIT, b);
    assert(calls.length == 2);
    assert(send(`{"method": "notifications/cancelled", "params": {"requestId": 1}}`, a).status == 202);
    assert(calls[0].done && !calls[1].done && inA.replies.length == 1 && inA.replies[0].line is null);
    clients.gone(inB); // not cancelled by that
    assert(!calls[1].done);
    calls[1].succeed(emptyJsonObject());
    assert(inB.replies.length == 1 && parseJSON(inB.replies[0].line)["id"].integer == 1);

    assert(send(WAIT).status == 400 && send(WAIT, "x").status == 404 && send(`{"method": "x"}`).status == 400);
    assert(!send(`{"id": 1, "method": "initialize"}`).startedSession); // no version: refused
    send(WAIT, b);
    auto d = HttpExchange.forTest();
    d.isDelete = true;
    d.sessionId = b;
    clients.receive(d);
    assert(d.status == 204 && calls[2].done && send(WAIT, b).status == 404);

    // without sessions, also with the same ids
    calls = null;
    HttpExchange first = send(MODERN, null, true), second = send(MODERN, null, true);
    assert(calls.length == 2 && clients._single.length == 2);
    clients.gone(first);
    assert(calls[0].done && !calls[1].done);
    calls[1].succeed(emptyJsonObject());
    assert(second.replies.length == 1 && second.replies[0].line && !clients._single.length);
    assert(send(`{"method": "x"}`, null, true).status == 202);

    // the sessions used last are kept, and those with a call
    calls = null;
    string busy = send(INIT).startedSession;
    send(WAIT, busy);
    string[] ids;
    foreach (i; 0 .. MAX_SESSIONS + 5)
        ids ~= send(INIT).startedSession;
    assert(clients._sessions.length == MAX_SESSIONS, to!string(clients._sessions.length));
    assert(send(`{"id": 1, "method": "ping"}`, a).status == 404 && send(`{"id": 1, "method": "ping"}`, ids[0]).status == 404);
    assert(send(`{"id": 1, "method": "ping"}`, busy).replies.length == 1 && send(`{"id": 1, "method": "ping"}`, ids[$ - 1]).replies.length == 1);

    noRandom = true;
    HttpExchange failed = send(INIT);
    assert(failed.status == 500 && !failed.startedSession && clients._sessions.length == MAX_SESSIONS);

    HttpExchange last = send(MODERN, null, true);
    clients.close();
    assert(calls[0].done && calls[1].done && last.replies.length == 1 && !clients._sessions.length && !clients._single.length);
}
