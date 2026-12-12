/// Translated messages with named placeholders, for the Output panel and similar texts (#600)
module dlangide.ui.messages;

import dlangui.core.i18n : UIString;
import std.array : replace;
import std.conv : to;

/**
    The translation of the string resource `id` with its `{name}` placeholders replaced. The arguments after the id
    are name/value pairs; values can be strings or numbers.

    Example: `trMsg("MSG_PROGRAM_EXIT_CODE", "file", exe, "code", exitCode)` for
    `MSG_PROGRAM_EXIT_CODE=Program {file} finished with exit code {code}`.
*/
dstring trMsg(Args...)(string id, Args args) {
    return fillPlaceholders(UIString.fromId(id).value, args);
}

/// the translation of the string resource `id`, with `\n` in it as a line break (translation files have one line per
/// string), e.g. for multiline descriptions (#684)
dstring trText(string id) {
    return expandLineBreaks(UIString.fromId(id).value);
}

/// `text` with each `\n` (a backslash and n) replaced by a line break
dstring expandLineBreaks(dstring text) pure @safe {
    return text.replace("\\n"d, "\n"d);
}

unittest {
    assert(expandLineBreaks("Hello world application\\nbased on DlangUI library"d)
        == "Hello world application\nbased on DlangUI library"d);
    assert(expandLineBreaks("one line"d) == "one line"d);
    assert(expandLineBreaks("\\n\\n"d) == "\n\n"d);
}

/// `text` with its `{name}` placeholders replaced; the arguments are name/value pairs. The text is scanned once:
/// placeholder names inside inserted values (e.g. a path with "{code}" in it) are not replaced.
dstring fillPlaceholders(Args...)(dstring text, Args args) {
    static assert(Args.length % 2 == 0, "name/value pairs expected");
    static if (Args.length == 0) {
        return text;
    } else {
        dstring[dstring] values;
        static foreach (i; 0 .. Args.length / 2)
            values[to!dstring(args[2 * i])] = to!dstring(args[2 * i + 1]);
        dstring res;
        size_t pos = 0;
        while (pos < text.length) {
            if (text[pos] == '{') {
                size_t end = pos + 1;
                while (end < text.length && text[end] != '}' && text[end] != '{')
                    end++;
                if (end < text.length && text[end] == '}') {
                    if (auto value = text[pos + 1 .. end] in values) {
                        res ~= *value;
                        pos = end + 1;
                        continue;
                    }
                }
            }
            res ~= text[pos];
            pos++;
        }
        return res;
    }
}

unittest {
    assert(fillPlaceholders("Program {file} finished with exit code {code}"d, "file", "app.exe", "code", 3)
        == "Program app.exe finished with exit code 3"d);
    // dstring values, a placeholder used twice, one without a value stays as it is
    assert(fillPlaceholders("{a}-{a} {b}"d, "a", "x"d) == "x-x {b}"d);
    assert(fillPlaceholders("no placeholders"d) == "no placeholders"d);
    // values are inserted as they are, also when they contain placeholder names
    assert(fillPlaceholders("Program {file} finished with exit code {code}"d, "file", "/home/u/{code}/app", "code", 1)
        == "Program /home/u/{code}/app finished with exit code 1"d);
    // braces that are not placeholders
    assert(fillPlaceholders("{ {x} }{"d, "x", 1) == "{ 1 }{"d);
}

/// every message id used with trMsg in the sources is in en.ini, ru.ini and de.ini: a missing one would show
/// "UNTRANSLATED: <id>" in the Output panel (#600)
unittest {
    import std.file : dirEntries, SpanMode, readText, exists;
    import std.regex : matchAll, regex;
    import std.string : splitLines, indexOf, strip;
    import std.algorithm : sort, uniq;
    import std.array : array;
    // dub test runs in the package root; skip elsewhere
    if (!exists("src/dlangide/ui/messages.d") || !exists("views/res/i18n/en.ini"))
        return;
    string[] ids;
    foreach (entry; dirEntries("src", "*.d", SpanMode.depth))
        foreach (m; matchAll(readText(entry.name), regex(`trMsg\("([A-Z0-9_]+)"`)))
            ids ~= m[1];
    ids = ids.sort().uniq().array;
    assert(ids.length > 30, "trMsg ids not found in the sources");
    foreach (lang; ["en", "ru", "de"]) {
        bool[string] keys;
        foreach (line; readText("views/res/i18n/" ~ lang ~ ".ini").splitLines()) {
            auto eq = line.indexOf('=');
            if (eq > 0)
                keys[line[0 .. eq].strip] = true;
        }
        foreach (id; ids)
            assert(id in keys, "message " ~ id ~ " is missing in " ~ lang ~ ".ini");
    }
}

/// every string id given in the sources to UIString.fromId or trText as a literal is in en.ini or dlangui's
/// std_en.ini (#684): a missing one would show "UNTRANSLATED: <id>"; the translations are checked against en.ini
/// below (#669)
unittest {
    import std.file : dirEntries, SpanMode, readText, exists;
    import std.regex : matchAll, regex;
    // dub test runs in the package root; skip elsewhere
    if (!exists("src/dlangide/ui/messages.d") || !exists("views/res/i18n/en.ini"))
        return;
    auto en = parseTranslations(readText("views/res/i18n/en.ini"), "en.ini");
    auto dlanguiStrings = parseTranslations(dlanguiTranslations("en"), "dlangui std_en.ini");
    size_t checked;
    foreach (entry; dirEntries("src", "*.d", SpanMode.depth))
        foreach (m; matchAll(readText(entry.name), regex(`(?:UIString\.fromId|trText)\("([A-Za-z0-9_]+)"`))) {
            assert(m[1] in en || m[1] in dlanguiStrings, "string " ~ m[1] ~ " (" ~ entry.name ~ ") is missing in en.ini");
            checked++;
        }
    assert(checked > 100, "UIString.fromId ids not found in the sources");
}

version (unittest) {
    /// a translation file read as dlangui's UIStringList reads it: the line ending style that gives the most lines,
    /// keys trimmed of spaces and tabs, values as they are; asserts that no key is listed twice
    package string[string] parseTranslations(string text, string name) {
        import std.array : split;
        import std.algorithm : maxElement;
        import std.string : indexOf, strip;
        string[string] res;
        foreach (line; [text.split("\r\n"), text.split("\r"), text.split("\n")].maxElement!(a => a.length)) {
            auto eq = line.indexOf('=');
            if (eq <= 0)
                continue;
            string k = line[0 .. eq].strip(" \t");
            if (!k.length)
                continue;
            assert(k !in res, k ~ " is listed twice in " ~ name);
            res[k] = line[eq + 1 .. $];
        }
        return res;
    }

    package bool hasByteOrderMark(string text) {
        return text.length >= 3 && text[0 .. 3] == "\xEF\xBB\xBF";
    }

    /// the languages DlangIDE has translations for: the names of views/res/i18n/*.ini, en first; null if the
    /// directory isn't found (dub test runs in the package root)
    package string[] translationLanguages() {
        import std.file : exists, dirEntries, SpanMode;
        import std.path : baseName, stripExtension;
        import std.algorithm : map, sort, filter;
        import std.array : array;
        if (!exists("views/res/i18n/en.ini"))
            return null;
        string[] res = dirEntries("views/res/i18n", "*.ini", SpanMode.shallow)
            .map!(e => e.name.baseName.stripExtension).filter!(l => l != "en").array;
        sort(res);
        return "en" ~ res;
    }

    /// dlangui's std_<lang>.ini (null for languages it has no translation for), without its byte order mark (in
    /// front of a comment line there, not a key); a translation dlangui adds needs a case here
    package string dlanguiTranslations(string lang) {
        string text;
        switch (lang) {
            case "en": text = import("res/i18n/std_en.ini"); break;
            case "ru": text = import("res/i18n/std_ru.ini"); break;
            case "pl": text = import("res/i18n/std_pl.ini"); break;
            default: return null;
        }
        return hasByteOrderMark(text) ? text[3 .. $] : text;
    }

    /// the UI strings of `lang` as DlangIDE shows them: its views/res/i18n/<lang>.ini over dlangui's std_<lang>.ini,
    /// then the English ones; null if the files aren't found (dub test runs in the package root)
    package string[string] uiStrings(string lang) {
        import std.file : exists, readText;
        string[string] res;
        foreach (l; lang == "en" ? ["en"] : ["en", lang]) {
            string fn = "views/res/i18n/" ~ l ~ ".ini";
            if (!exists(fn))
                return null;
            foreach (k, v; parseTranslations(dlanguiTranslations(l), "dlangui std_" ~ l ~ ".ini"))
                res[k] = v;
            foreach (k, v; parseTranslations(readText(fn), l ~ ".ini"))
                res[k] = v;
        }
        return res;
    }
}

/// every key of en.ini is in each translation with the same `{name}` placeholders, no file lists a key twice or
/// starts with a byte order mark, and a translation has no keys en.ini doesn't have (they would never be shown),
/// except dlangui strings it overrides (#669)
unittest {
    import std.file : exists, readText;
    import std.regex : matchAll, regex;
    import std.array : array, join;
    import std.algorithm : sort, uniq, map;
    // dub test runs in the package root; skip elsewhere
    if (!exists("views/res/i18n/en.ini"))
        return;
    string[string] parse(string text, string name) {
        // dlangui reads a byte order mark as part of the first key
        assert(!hasByteOrderMark(text), name ~ " starts with a byte order mark");
        return parseTranslations(text, name);
    }
    auto placeholderRe = regex(`\{[A-Za-z0-9_]+\}`);
    string placeholders(string s) {
        return matchAll(s, placeholderRe).map!(m => m.hit).array.sort().uniq().join(",");
    }
    auto en = parse(readText("views/res/i18n/en.ini"), "en.ini");
    assert(en.length > 300, "en.ini not read");
    // dlangui's strings, which es, cs and de translate (dlangui has no translations for them)
    auto dlanguiStrings = parse(dlanguiTranslations("en"), "dlangui std_en.ini");
    assert("ACTION_CANCEL" in dlanguiStrings, "dlangui std_en.ini not read");
    string[] langs = translationLanguages();
    assert(langs.length >= 5, "translations not found");
    foreach (lang; langs[1 .. $]) {
        auto tr = parse(readText("views/res/i18n/" ~ lang ~ ".ini"), lang ~ ".ini");
        foreach (k, v; en) {
            assert(k in tr, k ~ " is missing in " ~ lang ~ ".ini");
            assert(placeholders(tr[k]) == placeholders(v), k ~ " in " ~ lang ~ ".ini: other placeholders than in en.ini");
        }
        foreach (k, v; tr) {
            if (k in en)
                continue; // checked above
            auto d = k in dlanguiStrings;
            assert(d, k ~ " in " ~ lang ~ ".ini is not in en.ini nor in dlangui's std_en.ini");
            assert(placeholders(v) == placeholders(*d), k ~ " in " ~ lang ~ ".ini: other placeholders than in dlangui");
        }
    }
}
