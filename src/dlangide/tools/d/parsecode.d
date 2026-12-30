/// Reading of D code that can be half-typed. libdparse 0.25.1 reads behind the end of some code that ends too early (#907)
module dlangide.tools.d.parsecode;

import dparse.ast : Module;
import dparse.lexer : LexerConfig, StringCache, Token;
import dparse.rollback_allocator : RollbackAllocator;

/// as `getTokensForParser`, also for a string or character without an end as the last in `text`
Token[] codeTokens(string text, ref StringCache cache, string fileName = null) {
    import dparse.lexer : getTokensForParser;
    LexerConfig config;
    config.fileName = fileName;
    return getTokensForParser(cast(ubyte[])(text ~ "\n").dup, config, &cache);
}

/// the byte after the last of `codeTokens`: the tokens that `parseCode` adds begin there
size_t codeEnd(const(Token)[] tokens) {
    import dparse.lexer : str;
    if (!tokens.length)
        return 0;
    const last = tokens[$ - 1];
    return last.index + (last.text.length ? last.text.length : str(last.type).length);
}

/// as `parseModule`, also for code that ends too early: `alias f = delegate`. Errors are ignored.
/// The last declaration can have tokens that aren't in the text: from `codeEnd` on
Module parseCode(const(Token)[] tokens, string fileName, RollbackAllocator* allocator) {
    import dparse.lexer : IdType, tok;
    import dparse.parser : parseModule;
    enum size_t COUNT = 4;
    const(Token)[] padded = tokens;
    if (tokens.length) {
        const last = tokens[$ - 1];
        immutable size_t end = codeEnd(tokens);
        void add(IdType type, string text = null) {
            padded ~= Token(type, text, last.line, last.column + end - last.index, end);
        }
        // `static assert(0);`: it completes nothing that is before it, but is valid after complete code, also after `version (A):`,
        // where an error would drop all of the file
        foreach (i; 0 .. COUNT) {
            add(tok!"static");
            add(tok!"assert");
            add(tok!"(");
            add(tok!"intLiteral", "0");
            add(tok!")");
            add(tok!";");
        }
    }
    uint errors;
    return parseModule(padded, fileName, allocator, &ignoreMessage, &errors);
}

private void ignoreMessage(string fileName, size_t line, size_t column, string message, bool isError) {
}
