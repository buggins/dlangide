/// The status line while the IDE waits for the second key of a shortcut like Ctrl+K Ctrl+C
module dlangide.ui.stepstatus;

import dlangide.ui.messages : trMsg;
import dlangui.core.events : Accelerator;
import dlangui.widgets.statusline : StatusLine;

/// Shows the first key of a shortcut with two steps in the status line, and afterwards the text from before
struct ShortcutStepStatus {
    private dstring _textBefore;
    private dstring _shown;

    /// for `Window.shortcutStep`
    void update(StatusLine statusLine, Accelerator firstStep, bool waiting) {
        immutable dstring text = statusLine.childById("STATUS_LINE_TEXT").text;
        statusLine.setStatusText(waiting ? start(text, trMsg("MSG_STATUS_SHORTCUT_STEP", "key", firstStep.label))
            : end(text));
    }

    /// the text to show while waiting
    private dstring start(dstring text, dstring message) {
        _textBefore = text;
        _shown = message;
        return message;
    }

    /// the text to show afterwards: the one from before, but not over a newer one, e.g. of the debugger
    private dstring end(dstring text) {
        immutable dstring res = text == _shown ? _textBefore : text;
        _textBefore = null;
        _shown = null;
        return res;
    }
}

unittest {
    ShortcutStepStatus status;
    assert(status.start("Paused"d, "Ctrl+K"d) == "Ctrl+K"d);
    assert(status.end("Ctrl+K"d) == "Paused"d);
    // a new text while waiting stays
    assert(status.start("Paused"d, "Ctrl+K"d) == "Ctrl+K"d);
    assert(status.end("Stopped"d) == "Stopped"d);
}
