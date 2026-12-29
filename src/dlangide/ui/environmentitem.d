/// Project settings > Run/Debug: the table of environment variables (#852)
module dlangide.ui.environmentitem;

import ddebug.common.programenv : EnvironmentVariable;
import dlangide.workspace.projectsettings : readEnvironment, writeEnvironment;
import dlangui;
import dlangui.core.settings : Setting, SettingType;
import dlangui.dialogs.settingsdialog : SettingsItem;
import dlangui.widgets.scroll : ScrollWidget;

/// The setting is an array of names and values, changed while the user types
class EnvironmentItem : SettingsItem {
    this(string id, UIString label) {
        super(id, label);
    }

    override Widget[] createWidgets(Setting settings) {
        return [new EnvironmentTable(_id, _label, settings.settingByPath(_id, SettingType.ARRAY))];
    }
}

/// the rows are as wide as the space for them
private class RowsScroll : ScrollWidget {
    this(Widget rows) {
        super(null, ScrollBarMode.Invisible, ScrollBarMode.Auto);
        contentWidget = rows;
    }

    override protected void layoutContent() {
        immutable int height = fullContentSize().y;
        immutable int top = _clientRect.top - scrollPos.y;
        contentWidget.layout(Rect(_clientRect.left, top, _clientRect.right, top + height));
    }
}

private class EnvironmentTable : VerticalLayout {
    private Setting _setting;
    private VerticalLayout _rows;
    private RowsScroll _scroll;
    private int _lastRow; // for the ids

    this(string id, UIString label, Setting setting) {
        super(id);
        _setting = setting;
        layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        addChild(new TextWidget(null, label));
        _rows = new VerticalLayout();
        _rows.layoutWidth = FILL_PARENT;
        _scroll = new RowsScroll(_rows);
        _scroll.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _scroll.minHeight = makePointSize(60);
        addChild(_scroll);
        foreach (ref variable; readEnvironment(setting))
            addRow(variable);
        auto bottom = new HorizontalLayout();
        bottom.layoutWidth = FILL_PARENT;
        auto add = new Button("environment-add", UIString.fromId("ENVIRONMENT_ADD"c));
        add.click = delegate(Widget source) {
            addRow(EnvironmentVariable()).setFocus();
            return true;
        };
        bottom.addChild(add);
        addChild(bottom);
        addChild(new TextWidget(null, UIString.fromId("ENVIRONMENT_NOT_ENCRYPTED"c)));
    }

    /// returns the field for the name
    private Widget addRow(EnvironmentVariable variable) {
        immutable string id = "environment-" ~ to!string(++_lastRow);
        auto row = new HorizontalLayout(id);
        row.layoutWidth = FILL_PARENT;
        EditLine addField(string name, string text, int weight) {
            auto field = new EditLine(id ~ name, text.toUTF32);
            field.layoutWidth(FILL_PARENT).layoutWeight(weight);
            field.minWidth = makePointSize(40);
            field.contentChange = delegate(EditableContent content) { save(); };
            // also a new row, and with Tab
            field.focusChange = delegate(Widget source, bool focused) {
                if (focused)
                    _scroll.makeWidgetVisible(row);
                return true;
            };
            row.addChild(field);
            return field;
        }
        auto name = addField("-name", variable.name, 1);
        row.addChild(new TextWidget(null, "="d));
        addField("-value", variable.value, 2);
        auto remove = new Button(id ~ "-remove", UIString.fromId("ENVIRONMENT_REMOVE"c));
        remove.click = delegate(Widget source) {
            // not here: the button is destroyed with its row
            window.executeInUiThread(delegate() {
                immutable int index = _rows.childIndex(row);
                if (index < 0)
                    return; // clicked twice
                destroy(_rows.removeChild(index));
                save();
                requestLayout();
            });
            return true;
        };
        row.addChild(remove);
        _rows.addChild(row);
        requestLayout();
        return name;
    }

    private void save() {
        EnvironmentVariable[] variables;
        foreach (i; 0 .. _rows.childCount) {
            Widget row = _rows.child(i);
            variables ~= EnvironmentVariable(row.childById(row.id ~ "-name").text.toUTF8, row.childById(row.id ~ "-value").text.toUTF8);
        }
        writeEnvironment(_setting, variables);
    }
}
