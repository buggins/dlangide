/// The status line's icon of the MCP server (#843)
module dlangide.ui.mcpstatus;

import core.time : Duration, MonoTime, msecs;
import std.conv : to;
import dlangide.ui.messages : trMsg;
import dlangui.core.types;
import dlangui.core.config : BACKEND_GUI;
import dlangui.widgets.controls : ImageWidget, TextWidget;
import dlangui.widgets.layouts : HorizontalLayout;
import dlangui.widgets.widget;

/// a call is shown this long after its end
private enum Duration SHOWN_TIME = 500.msecs;

/// Shows that an AI agent uses the IDE; another icon while a call of the agent is handled. The tooltip has the agent's name
/// and its last tool, or where agents can connect.
class McpStatusPanel : HorizontalLayout {
    static if (BACKEND_GUI)
        private ImageWidget _icon;
    else
        private TextWidget _icon;
    private Activity _activity;
    private bool _shown;
    private ulong _timer;
    /// where agents can connect; null if an agent has started the IDE
    string address;

    this() {
        super("MCP_STATUS");
        static if (BACKEND_GUI) {
            _icon = new ImageWidget();
            _icon.minWidth = makePointSize(15); // 20 px at 100%, as the status line's other icon
            _icon.minHeight = makePointSize(15);
        } else {
            _icon = new TextWidget();
        }
        _icon.alignment = Align.Center;
        addChild(_icon);
        showIcon();
        setState(null, null, false);
    }

    /// `client`, `tool`: null if they aren't known
    void setState(string client, string tool, bool busy) {
        tooltipText = tooltip(client, tool, address);
        _activity.set(busy, MonoTime.currTime);
        update();
    }

    private void update() {
        immutable bool active = _activity.shown(MonoTime.currTime);
        if (active != _shown) {
            _shown = active;
            showIcon();
        }
        if (active && !_activity.busy && !_timer)
            _timer = setTimer(SHOWN_TIME.total!"msecs");
    }

    private void showIcon() {
        static if (BACKEND_GUI)
            _icon.drawableId = _shown ? "mcp-active" : "mcp";
        else
            _icon.text = _shown ? "MCP*"d : "MCP "d;
    }

    override bool onTimer(ulong id) {
        if (id != _timer)
            return super.onTimer(id);
        _timer = 0;
        update(); // sets another one if a call began and ended in the meantime
        return false;
    }
}

/// Counted from the end of a call: many begin and end without the window being drawn in between, also some that take long
private struct Activity {
    private bool _busy;
    private MonoTime _until;

    @property bool busy() const { return _busy; }

    void set(bool busy, MonoTime now) {
        if (_busy && !busy)
            _until = now + SHOWN_TIME;
        _busy = busy;
    }

    bool shown(MonoTime now) const {
        return _busy || now < _until;
    }
}

private dstring tooltip(string client, string tool, string address) {
    if (address.length && !client.length && !tool.length)
        return trMsg("MCP_STATUS_ADDRESS", "address", address);
    dstring text = trMsg("MCP_STATUS_CLIENT", "client", client.length ? shortName(client)
        : UIString.fromId("MCP_STATUS_UNKNOWN_CLIENT"c).value);
    if (tool.length)
        text ~= ", "d ~ trMsg("MCP_STATUS_LAST_TOOL", "tool", tool);
    return address.length ? text ~ " ("d ~ address.to!dstring ~ ")"d : text;
}

/// the name comes from another program
private dstring shortName(string name) {
    import std.algorithm : map;
    import std.array : array;
    import std.uni : isControl;
    import std.utf : byDchar;
    dstring res = name.byDchar.map!(ch => ch.isControl ? ' ' : ch).array.idup;
    return res.length > 60 ? res[0 .. 60] ~ "…"d : res;
}

unittest {
    import std.array : replicate;
    immutable MonoTime start = MonoTime.currTime;
    Activity a;
    assert(!a.shown(start));
    a.set(true, start);
    a.set(false, start + 1.msecs); // a short call
    assert(a.shown(start + 500.msecs) && !a.shown(start + 501.msecs));
    a.set(true, start + 600.msecs); // a long one
    assert(a.shown(start + 5000.msecs));
    a.set(false, start + 5000.msecs);
    assert(a.shown(start + 5499.msecs) && !a.shown(start + 5500.msecs));
    a.set(false, start + 5600.msecs); // nothing ended
    assert(!a.shown(start + 5600.msecs));

    assert(shortName("a\nb") == "a b"d && shortName("x".replicate(100)).length == 61);
}
