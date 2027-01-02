/// The page "AI agents (MCP)" of the preferences (#807)
module dlangide.ui.mcppage;

import dlangide.mcp.address : McpAddress;
import dlangide.mcp.token : accessToken, newToken;
import dlangide.mcp.server : validText;
import dlangide.ui.messages : trMsg;
import dlangide.workspace.idesettings : DEFAULT_MCP_PORT;
import dlangui.core.config : BACKEND_GUI;
import dlangui.core.i18n : StringListValue, UIString;
import dlangui.core.settings : Setting;
import dlangui.core.stdaction : ACTION_NO, ACTION_YES;
import dlangui.core.events : Action;
import dlangui.dialogs.settingsdialog : SettingsPage;
import dlangui.platforms.common.platform : Platform;
import dlangui.widgets.controls : Button, MultilineTextWidget, TextWidget;
import dlangui.widgets.layouts : HorizontalLayout;
import dlangui.widgets.widget : FILL_PARENT, Widget;

///
class McpPage : SettingsPage {
    private string _tokenFile;
    private McpAddress _fixedAddress;
    /// says what a button has done
    private TextWidget _result;

    /// `fixedAddress`: the one of the command line, which this window uses whatever the preferences say; port 0 if there is none
    this(string id, UIString label, string tokenFile, McpAddress fixedAddress) {
        super(id, label);
        _tokenFile = tokenFile;
        _fixedAddress = fixedAddress;
        addStringComboBox("mcp/allow", UIString.fromId("OPTION_MCP_ALLOW"c), [
                StringListValue("read", "OPTION_MCP_ALLOW_READ"c),
                StringListValue("build", "OPTION_MCP_ALLOW_BUILD"c),
                StringListValue("edit", "OPTION_MCP_ALLOW_EDIT"c)]);
        addCheckbox("mcp/http", UIString.fromId("OPTION_MCP_HTTP"c));
        addNumberEdit("mcp/port", UIString.fromId("OPTION_MCP_PORT"c), 1, ushort.max, DEFAULT_MCP_PORT);
    }

    override Widget createWidget(Setting settings) {
        Widget res = super.createWidget(settings);
        if (_fixedAddress.port)
            res.addChild(textWidget("mcp-fixed-address", trMsg("MCP_ADDRESS_FIXED", "address", _fixedAddress.toString)));
        auto buttons = new HorizontalLayout();
        void addButton(string id, string label, void delegate() clicked) {
            auto button = new Button(id, UIString.fromId(label));
            button.click = delegate(Widget source) {
                clicked();
                return true;
            };
            buttons.addChild(button);
        }
        static if (BACKEND_GUI)
            addButton("mcp-copy-command", "MCP_COPY_COMMAND", () { copyCommand(settings); });
        else // dlangui's console version doesn't know the system's clipboard
            res.addChild(textWidget("mcp-token-file", trMsg("MCP_TOKEN_FILE", "file", _tokenFile)));
        addButton("mcp-new-token", "MCP_NEW_TOKEN", &askForNewToken);
        res.addChild(buttons);
        _result = textWidget("mcp-result", ""d);
        res.addChild(_result);
        return res;
    }

    private static TextWidget textWidget(string id, dstring text) {
        auto res = new MultilineTextWidget(id, text);
        res.layoutWidth = FILL_PARENT;
        res.maxLines = 4;
        return res;
    }

    static if (BACKEND_GUI)
    private void copyCommand(Setting settings) {
        import std.utf : toUTF32;
        string token;
        try
            token = accessToken(_tokenFile);
        catch (Exception e) { // shown instead
            showNoToken(e);
            return;
        }
        McpAddress address = _fixedAddress;
        if (!address.port)
            address.port = cast(ushort)settings.objectByPath("mcp", true).getInteger("port", DEFAULT_MCP_PORT);
        Platform.instance.setClipboardText(claudeCommand(address, token).toUTF32);
        _result.text = UIString.fromId("MCP_COMMAND_COPIED"c);
    }

    private void askForNewToken() {
        _result.window.showMessageBox(_label, UIString.fromId("MCP_NEW_TOKEN_QUESTION"c), [ACTION_YES, ACTION_NO], 1,
            delegate(const Action a) {
                if (a.id != ACTION_YES.id)
                    return true;
                try {
                    newToken(_tokenFile);
                    _result.text = UIString.fromId("MCP_NEW_TOKEN_DONE"c);
                } catch (Exception e) { // shown instead
                    showNoToken(e);
                }
                return true;
            });
    }

    private void showNoToken(Exception e) {
        _result.text = trMsg("MSG_MCP_NO_TOKEN", "error", validText(e.msg));
    }
}

/// for a terminal on any system: the token has only letters, digits, `-` and `_`
private string claudeCommand(McpAddress address, string token) {
    return "claude mcp add --transport http dlangide " ~ `"` ~ address.url ~ `"` ~ ` --header "Authorization: Bearer ` ~ token ~ `"`;
}

unittest {
    import std.algorithm : canFind;
    assert(claudeCommand(McpAddress("localhost", 8765), "a1") == `claude mcp add --transport http dlangide "http://localhost:8765/mcp" --header "Authorization: Bearer a1"`);
    assert(claudeCommand(McpAddress("::1", 1), "a1").canFind(` "http://[::1]:1/mcp" `)); // for zsh in quotes
}
