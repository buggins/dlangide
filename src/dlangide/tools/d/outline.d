/**
    The outline of a D source file (#128, #266): its declarations as a tree (types with their members), collected with
    libdparse, for the Quick Outline popup and the Outline panel, and the helpers both use (the filter, the symbol at
    a position).
*/
module dlangide.tools.d.outline;

import std.algorithm : min;
import std.array : appender;
import std.typecons : Rebindable;
import std.uni : toLower;

import dparse.ast;
import dparse.lexer;
import dlangide.tools.d.parsecode : codeEnd, codeTokens, parseCode;
import dparse.rollback_allocator : RollbackAllocator;

import dlangide.tools.d.dcdreferences : LineIndex;
import dlangide.tools.d.typeindex : MatchRank, matchRank;

/// the kinds of declarations in an outline
enum OutlineKind : ubyte {
    class_,
    interface_,
    struct_,
    union_,
    enum_,
    enumMember,
    template_,
    mixinTemplate,
    function_,
    constructor,
    destructor,
    variable,
    alias_,
    /// only in a FileOutline
    unittest_,
}

/// the icon resource of a kind (the icons of the completion popup)
string outlineIcon(OutlineKind kind) pure nothrow @safe {
    final switch (kind) {
        case OutlineKind.class_: return "symbol-class";
        case OutlineKind.interface_: return "symbol-interface";
        case OutlineKind.struct_: return "symbol-struct";
        case OutlineKind.union_: return "symbol-union";
        case OutlineKind.enum_: return "symbol-enum";
        case OutlineKind.enumMember: return "symbol-enum";
        case OutlineKind.template_: return "symbol-template";
        case OutlineKind.mixinTemplate: return "symbol-mixintemplate";
        case OutlineKind.function_: return "symbol-function";
        case OutlineKind.constructor: return "symbol-function";
        case OutlineKind.destructor: return "symbol-function";
        case OutlineKind.variable: return "symbol-membervar";
        case OutlineKind.alias_: return "symbol-alias";
        case OutlineKind.unittest_: return "symbol-function";
    }
}

/// a declaration of a file, with the declarations inside it
struct OutlineSymbol {
    /// the name; "this", "~this", "this(this)", "static this" etc. for constructors and destructors
    string name;
    OutlineKind kind;
    /// shown after the name: the parameters of a function ("(int a, string b)"), " : " and the type of a variable or
    /// the return type of a function, the template parameters of a template; on one line
    string detail;
    /// the position of the name, 0-based; the column in code points, as the editor counts
    int line;
    int column;
    /// the last line of the declaration (its body included)
    int lastLine;
    OutlineSymbol[] children;

    // only in a FileOutline:
    /// "private", "package(pkg)" etc., also from `private:` and `private { }`; null for a public one
    string protection;
    /// the other attributes, separated by spaces, in the order of the source: "static const @safe"
    string attributes;
    /// the documentation comment without its decoration
    string documentation;
    /// the text of the whole declaration in the file, with the comments above it: from the byte `begin` to before `end`
    size_t begin;
    /// ditto
    size_t end;
    /// the names of the base classes of a class or interface, or of what an alias stands for, without template arguments; null for
    /// one that isn't just a name: `typeof(x)`
    string[] refersTo;
    /// the types of a function's parameters
    string[] parameterTypes;
    /// a function with template parameters
    bool isTemplate;

    /// the text shown for the symbol
    @property string label() const {
        return name ~ detail;
    }

    /// a copy without the children (strings are immutable: shared)
    @property OutlineSymbol withoutChildren() const {
        return OutlineSymbol(name, kind, detail, line, column, lastLine);
    }
}

/**
    The outline of `text` (without a byte order mark), the content of `fileName`: types, templates, functions,
    variables, aliases and enum members, in source order, members inside their types. Declarations inside functions
    and unittests are left out; both branches of `version` and `static if` are listed. Syntax errors are ignored: the
    declarations the parser recovers are listed.
*/
OutlineSymbol[] collectOutline(string fileName, string text) {
    return collect(fileName, text, false).symbols;
}

/// a module imported by a file
struct ImportedModule {
    /// a symbol of `import m : name = original;`
    static struct Symbol {
        string name;
        string original;
    }
    /// of the module
    string name;
    /// `import rename = name;`
    string rename;
    /// `import name : symbols;`; empty if all are imported
    Symbol[] symbols;
    bool isPublic;
    /// `static import name;`: its symbols need the whole name
    bool isStatic;
    /// the types and templates it is in, only visible there: "Outer.Inner"; empty for the module's
    string container;
    /// in `version`, `debug` or `static if`
    bool isConditional;
}

/// a file for the tools of an AI agent (#854): more about each declaration, and the unittests
struct FileOutline {
    /// the name of the file without a module declaration
    string moduleName;
    /// the comment of the module declaration without its decoration
    string documentation;
    OutlineSymbol[] symbols;
    /// without those in functions
    ImportedModule[] imports;
}

/// as `collectOutline`
FileOutline collectFileOutline(string fileName, string text) {
    return collect(fileName, text, true);
}

private FileOutline collect(string fileName, string text, bool details) {
    import dlangide.tools.d.dcdinterface : cleanDocComment;
    import std.algorithm : map;
    import std.array : join;
    import std.path : baseName, stripExtension;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = codeTokens(text, stringCache, fileName);
    RollbackAllocator rba;
    Module mod = parseCode(tokens, fileName, &rba);
    auto collector = new OutlineCollector(text, codeEnd(tokens), details);
    collector.visit(mod);
    FileOutline res;
    if (details) {
        const ModuleDeclaration m = mod.moduleDeclaration;
        res.moduleName = m && m.moduleName ? m.moduleName.identifiers.map!(t => t.text).join(".").idup
            : fileName.baseName.stripExtension;
        res.documentation = m ? cleanDocComment(m.comment.idup) : null;
    }
    res.symbols = collector.levels[0];
    res.imports = collector.imports;
    return res;
}

/// `collectOutline`, or no symbols if parsing throws (logged): the Outline panel parses half-typed code on the DCD
/// thread, which an exception would end, and Quick Outline in a UI handler
OutlineSymbol[] collectOutlineSafely(string fileName, string text) {
    try {
        return collectOutline(fileName, text);
    } catch (Exception e) {
        // swallowed: an empty outline for this text; the next edit parses again
        import dlangui.core.logger : Log;
        Log.w("Outline of ", fileName, " failed: ", e.msg);
        return null;
    }
}

/// ditto, for `collectFileOutline`
FileOutline collectFileOutlineSafely(string fileName, string text) {
    try {
        return collectFileOutline(fileName, text);
    } catch (Exception e) {
        import dlangui.core.logger : Log;
        Log.w("Outline of ", fileName, " failed: ", e.msg); // swallowed: as above
        return FileOutline.init;
    }
}

/// only spaces, no line end
private bool isBlankInLine(string text) {
    foreach (char c; text)
        if (c != ' ' && c != '\t')
            return false;
    return true;
}

/// the byte after a token: keywords and operators have no text, their spelling is their type's
private size_t tokenEnd(const Token t) {
    return t.index + (t.text.length ? t.text.length : str(t.type).length);
}

/// `type` without its template arguments; null if it isn't a name, e.g. `typeof(a)`
private string nameOfType(string type) {
    import std.algorithm : all;
    import std.ascii : isAlphaNum;
    import std.string : chompPrefix;
    string res;
    size_t i;
    while (i < type.length) {
        if (type[i] == '!') {
            i++;
            while (i < type.length && type[i] == ' ')
                i++;
            if (i < type.length && type[i] == '(') {
                int depth;
                for (; i < type.length; i++) {
                    if (type[i] == '(')
                        depth++;
                    else if (type[i] == ')' && --depth == 0)
                        break;
                }
                i++;
            } else {
                while (i < type.length && type[i] != '.')
                    i++;
            }
            continue;
        }
        res ~= type[i++];
    }
    res = res.chompPrefix("."); // of the module
    return res.length && res.all!(c => c.isAlphaNum || c == '_' || c == '.' || c >= 0x80) ? res : null;
}

unittest {
    assert(nameOfType("Base") == "Base" && nameOfType("a.b.Base!(int, B!(c))") == "a.b.Base" && nameOfType("Outer!int.Inner") == "Outer.Inner");
    assert(nameOfType(".Base") == "Base" && nameOfType("typeof(a)") is null && nameOfType("A!(") == "A" && nameOfType("") is null);
}

private final class OutlineCollector : ASTVisitor {
    alias visit = ASTVisitor.visit;
    /// the symbols of the open declarations, the innermost last; `levels[0]` the file's
    OutlineSymbol[][] levels;
    /// for a FileOutline
    ImportedModule[] imports;
    /// the names of the open declarations
    private string[] _containers;
    /// how many `version`, `debug` and `static if` are around
    private int _conditions;
    private string _text;
    private LineIndex _lines;
    /// `codeEnd`: tokens from here on aren't in the text
    private size_t _codeEnd;
    /// for a FileOutline
    private bool _details;
    /// the declaration that is visited
    private Rebindable!(const Declaration) _declaration;

    /// the attributes a declaration gets from the source around it
    private static struct Attributes {
        string protection;
        string[] others;

        void add(string text, bool isProtection) {
            import std.algorithm : canFind;
            if (isProtection)
                protection = text;
            else if (text.length && !others.canFind(text))
                others ~= text;
        }
    }
    private Attributes _attributes;

    this(string text, size_t codeEnd, bool details) {
        _codeEnd = codeEnd;
        _details = details;
        // here, not as the field's initializer: that array would be shared by all collectors
        levels = [null];
        _text = text;
        _lines = LineIndex(text);
    }

    /// the symbol of a declaration: the name at byte `index`, `node`'s tokens for its last line
    private OutlineSymbol symbol(string name, size_t index, OutlineKind kind, const BaseNode node, string detail) {
        OutlineSymbol s;
        // copies: the token texts belong to the string cache, freed when `collectOutline` returns
        s.name = name.idup;
        s.kind = kind;
        s.detail = detail;
        _lines.position(index, s.line, s.column);
        s.lastLine = s.line;
        if (node && node.tokens.length) {
            int column;
            _lines.position(min(tokenEnd(node.tokens[$ - 1]), _codeEnd), s.lastLine, column);
        }
        if (_details)
            addDetails(s, node);
        return s;
    }

    private void addDetails(ref OutlineSymbol s, const BaseNode node) {
        import dlangide.tools.d.dcdinterface : cleanDocComment;
        import std.array : join;
        // `int a, b;`: the source of each one is the whole declaration; an enum's members have no declaration of their own
        immutable bool isMember = cast(const EnumMember)node || cast(const AnonymousEnumMember)node;
        const(Token)[] tokens = isMember || !_declaration ? node.tokens : _declaration.tokens;
        if (tokens.length) {
            const Token last = tokens[$ - 1];
            s.begin = beginWithComments(tokens[0]);
            s.end = min(tokenEnd(last), _codeEnd);
            string comment = tokens[0].comment;
            foreach (ref t; last.trailingTrivia) { // `int a; /// its comment`
                if (t.type == tok!"comment" && _text[s.end .. t.index].isBlankInLine)
                    s.end = t.index + t.text.length;
            }
            if (!comment.length)
                comment = last.trailingComment;
            if (isMember && !comment.length) { // `one, /// its comment`: a part of the comma
                comment = memberComment(node);
                if (comment.length)
                    s.end = endOfLineComment(s.end);
            }
            // half-typed code: a comment without an end, with the line break of `codeTokens`
            if (s.end > _text.length)
                s.end = _text.length;
            if (s.begin > s.end)
                s.begin = s.end;
            s.documentation = cleanDocComment(comment.idup);
        }
        Attributes all = _attributes;
        all.others = all.others.dup;
        if (!isMember && _declaration) {
            foreach (a; _declaration.attributes)
                addAttribute(all, a);
            if (const v = _declaration.variableDeclaration) {
                addAll(all, v.storageClasses);
                if (v.autoDeclaration)
                    addAll(all, v.autoDeclaration.storageClasses);
            }
        }
        if (auto f = cast(const FunctionDeclaration)node) {
            addAll(all, f.storageClasses);
            addAll(all, f.memberFunctionAttributes);
        } else if (auto c = cast(const Constructor)node)
            addAll(all, c.memberFunctionAttributes);
        s.protection = all.protection == "public" ? null : all.protection;
        s.attributes = all.others.join(" ");
    }

    private void addAll(ref Attributes all, const(MemberFunctionAttribute)[] attributes) {
        foreach (a; attributes)
            all.add(a.atAttribute ? text(a.atAttribute) : str(a.tokenType).idup, false);
    }

    /// what the parser puts here instead of into the attributes if a type is inferred
    private void addAll(ref Attributes all, const(StorageClass)[] storageClasses) {
        foreach (c; storageClasses)
            if (c.token.type != tok!"auto" && c.token.type != tok!"enum")
                all.add(c.tokens.length ? text(c) : str(c.token.type).idup, false);
    }

    private static string memberComment(const BaseNode node) {
        if (auto m = cast(const EnumMember)node)
            return m.comment;
        auto m = cast(const AnonymousEnumMember)node;
        return m ? m.comment : null;
    }

    /// the end of a comment after a comma at `end`, or `end`
    private size_t endOfLineComment(size_t end) {
        import std.string : indexOf;
        size_t i = end;
        while (i < _text.length && (_text[i] == ' ' || _text[i] == '\t' || _text[i] == ','))
            i++;
        string rest = _text[i .. $];
        if (rest.length < 3 || rest[0] != '/')
            return end;
        ptrdiff_t length = rest[1] == '/' ? rest.indexOf('\n') : rest.indexOf(rest[1] == '*' ? "*/" : "+/") + 2;
        if (rest[1] == '/' && length < 0)
            length = rest.length;
        if (rest[1] == '/' && length > 0 && rest[length - 1] == '\r')
            length--;
        return length > 2 ? i + length : end;
    }

    private void addAttribute(ref Attributes all, const Attribute a) {
        immutable type = a.attribute.type;
        immutable bool isProtection = type == tok!"private" || type == tok!"protected" || type == tok!"public"
            || type == tok!"package" || type == tok!"export";
        all.add(a.tokens.length ? text(a) : str(type).idup, isProtection);
    }

    /// the start of the comments that belong to the declaration starting with `first`: documentation comments, and others without an
    /// empty line in between
    private size_t beginWithComments(const Token first) {
        import std.algorithm : count, startsWith;
        size_t begin = first.index;
        foreach_reverse (ref t; first.leadingTrivia) {
            if (t.type != tok!"comment")
                continue;
            size_t end = t.index + t.text.length;
            if (end > begin)
                break;
            immutable bool isDocumentation = t.text.startsWith("///", "/**", "/++") > 0;
            if (!isDocumentation && _text[end .. begin].count('\n') > 1)
                break;
            begin = t.index;
        }
        return begin;
    }

    override void visit(const ConditionalDeclaration d) {
        Attributes attributes = _attributes;
        attributes.others = attributes.others.dup;
        _conditions++;
        scope(exit) _conditions--;
        foreach (t; d.trueDeclarations)
            visit(t);
        _attributes = attributes; // `private:` in the first branch isn't for the other one
        foreach (f; d.falseDeclarations)
            visit(f);
    }

    override void visit(const Declaration d) {
        if (!_details) {
            d.accept(this);
            return;
        }
        if (d.attributeDeclaration) { // `private:`, up to the end of the block
            foreach (a; d.attributes)
                addAttribute(_attributes, a);
            if (d.attributeDeclaration.attribute)
                addAttribute(_attributes, d.attributeDeclaration.attribute);
            return;
        }
        auto outer = _declaration;
        Attributes attributes = _attributes;
        _declaration = d;
        // `private { }`, `private enum { a }`, `private version (X) { }`, `private union { int a; }`
        if (d.declarations.length || d.anonymousEnumDeclaration || d.conditionalDeclaration || d.staticForeachDeclaration
                || (d.structDeclaration && !d.structDeclaration.name.text.length)
                || (d.unionDeclaration && !d.unionDeclaration.name.text.length))
            foreach (a; d.attributes)
                addAttribute(_attributes, a);
        d.accept(this);
        _declaration = outer;
        // what is after `private:` in a block with braces, too, isn't for what follows the block
        attributes.others = attributes.others.dup;
        _attributes = attributes;
    }

    private void add(OutlineSymbol s) {
        levels[$ - 1] ~= s;
    }

    /// adds a declaration with the declarations inside it
    private void withMembers(OutlineSymbol s, const BaseNode node) {
        levels ~= null;
        _containers ~= s.name;
        Attributes attributes = _attributes;
        _attributes = Attributes.init;
        node.accept(this);
        _attributes = attributes;
        s.children = levels[$ - 1];
        levels = levels[0 .. $ - 1];
        _containers = _containers[0 .. $ - 1];
        add(s);
    }

    private void aggregate(T)(const T d, OutlineKind kind, string detail = null, string[] refersTo = null) {
        if (d.name.text.length) {
            OutlineSymbol s = symbol(d.name.text, d.name.index, kind, d, detail);
            s.refersTo = refersTo;
            withMembers(s, d);
        } else
            d.accept(this); // an anonymous struct or union: its members belong to the enclosing type
    }

    /// the source text of a node's tokens on one line, or null: white space runs, line breaks and comments between
    /// them (the parser's tokens have no comments) become one space, none after "(" and "[" and before ",", ")",
    /// "]" and ";"
    private string text(const BaseNode node) {
        if (!node || !node.tokens.length)
            return null;
        auto res = appender!string;
        size_t previousEnd = node.tokens[0].index;
        foreach (ref t; node.tokens) {
            if (t.index >= _codeEnd)
                break;
            size_t end = tokenEnd(t);
            if (t.index < previousEnd || end > _text.length)
                return null;
            bool space = t.index > previousEnd;
            if (t.type == tok!"," || t.type == tok!")" || t.type == tok!"]" || t.type == tok!";"
                    || (res.data.length && (res.data[$ - 1] == '(' || res.data[$ - 1] == '[')))
                space = false;
            foreach (char c; _text[t.index .. end]) {
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                    space = true; // in a token: a string literal over several lines
                    continue;
                }
                if (space && res.data.length)
                    res ~= ' ';
                space = false;
                res ~= c;
            }
            previousEnd = end;
        }
        return res.data;
    }

    private string typeDetail(const BaseNode type) {
        string t = text(type);
        return t.length ? " : " ~ t : null;
    }

    /// the template parameters and base classes of a type
    private string typeParameters(T)(const T d) {
        if (!_details)
            return null;
        string res = text(d.templateParameters);
        static if (__traits(hasMember, T, "baseClassList"))
            res ~= typeDetail(d.baseClassList);
        return res;
    }

    private string[] baseNames(const BaseClassList list) {
        string[] res;
        if (_details && list)
            foreach (item; list.items)
                res ~= nameOfType(text(item));
        return res;
    }

    override void visit(const ClassDeclaration d) {
        aggregate(d, OutlineKind.class_, typeParameters(d), baseNames(d.baseClassList));
    }
    override void visit(const InterfaceDeclaration d) {
        aggregate(d, OutlineKind.interface_, typeParameters(d), baseNames(d.baseClassList));
    }
    override void visit(const ImportDeclaration d) {
        import std.algorithm : canFind, map;
        import std.array : join;
        if (!_details)
            return;
        Attributes all = _attributes;
        all.others = null;
        if (_declaration)
            foreach (a; _declaration.attributes)
                addAttribute(all, a);
        void addImport(const SingleImport i, ImportedModule.Symbol[] symbols) {
            if (i && i.identifierChain)
                imports ~= ImportedModule(i.identifierChain.identifiers.map!(t => t.text).join(".").idup, i.rename.text.idup, symbols,
                    all.protection == "public", all.others.canFind("static"), _containers.join("."), _conditions > 0);
        }
        foreach (i; d.singleImports)
            addImport(i, null);
        if (d.importBindings) {
            ImportedModule.Symbol[] symbols;
            foreach (b; d.importBindings.importBinds)
                symbols ~= ImportedModule.Symbol(b.left.text.idup, (b.right.text.length ? b.right : b.left).text.idup);
            addImport(d.importBindings.singleImport, symbols);
        }
    }
    override void visit(const StructDeclaration d) { aggregate(d, OutlineKind.struct_, typeParameters(d)); }
    override void visit(const UnionDeclaration d) { aggregate(d, OutlineKind.union_, typeParameters(d)); }
    override void visit(const TemplateDeclaration d) {
        aggregate(d, OutlineKind.template_, text(d.templateParameters));
    }
    override void visit(const MixinTemplateDeclaration d) {
        // its template declaration only once, as a mixin template
        if (d.templateDeclaration)
            aggregate(d.templateDeclaration, OutlineKind.mixinTemplate, text(d.templateDeclaration.templateParameters));
    }
    /// `enum isX(T) = ...;` and `alias X(T) = ...;`
    override void visit(const EponymousTemplateDeclaration d) {
        add(symbol(d.name.text, d.name.index, OutlineKind.template_, d, text(d.templateParameters)));
    }
    override void visit(const EnumDeclaration d) { aggregate(d, OutlineKind.enum_); }
    override void visit(const EnumMember d) {
        add(symbol(d.name.text, d.name.index, OutlineKind.enumMember, d, null));
    }
    /// the members of an anonymous enum, and manifest constants (`enum x = 1;`)
    override void visit(const AnonymousEnumMember d) {
        if (d.name.text.length)
            add(symbol(d.name.text, d.name.index, OutlineKind.enumMember, d, typeDetail(d.type)));
    }

    override void visit(const FunctionDeclaration d) {
        string detail = text(d.templateParameters) ~ text(d.parameters) ~ typeDetail(d.returnType);
        OutlineSymbol s = symbol(d.name.text, d.name.index, OutlineKind.function_, d, detail);
        s.isTemplate = d.templateParameters !is null;
        if (_details && d.parameters)
            foreach (p; d.parameters.parameters)
                s.parameterTypes ~= text(p.type);
        add(s);
        // not into the body: its declarations are local
    }
    override void visit(const Constructor d) {
        add(symbol("this", d.location, OutlineKind.constructor, d, text(d.templateParameters) ~ text(d.parameters)));
    }
    override void visit(const Destructor d) {
        add(symbol("~this", d.index, OutlineKind.destructor, d, null));
    }
    override void visit(const Postblit d) {
        add(symbol("this(this)", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const StaticConstructor d) {
        add(symbol("static this", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const StaticDestructor d) {
        add(symbol("static ~this", d.location, OutlineKind.destructor, d, null));
    }
    override void visit(const SharedStaticConstructor d) {
        add(symbol("shared static this", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const SharedStaticDestructor d) {
        add(symbol("shared static ~this", d.location, OutlineKind.destructor, d, null));
    }

    override void visit(const VariableDeclaration d) {
        string detail = typeDetail(d.type);
        // manifest constants (`enum int x = 1;`, `enum x = 1;`) as enum members
        OutlineKind kind = isManifest(d.storageClasses) ? OutlineKind.enumMember : OutlineKind.variable;
        foreach (decl; d.declarators)
            add(symbol(decl.name.text, decl.name.index, kind, decl, detail));
        if (d.autoDeclaration) {
            if (isManifest(d.autoDeclaration.storageClasses))
                kind = OutlineKind.enumMember;
            foreach (part; d.autoDeclaration.parts)
                add(symbol(part.identifier.text, part.identifier.index, kind, part, null));
        }
    }

    private static bool isManifest(const(StorageClass)[] storageClasses) {
        foreach (sc; storageClasses)
            if (sc.token.type == tok!"enum")
                return true;
        return false;
    }

    override void visit(const AliasDeclaration d) {
        foreach (init; d.initializers) {
            OutlineSymbol s = symbol(init.name.text, init.name.index, init.templateParameters ? OutlineKind.template_
                    : OutlineKind.alias_, init, text(init.templateParameters));
            setTarget(s, init.type);
            add(s);
        }
        // the old syntax: `alias int Number;`
        if (d.declaratorIdentifierList)
            foreach (name; d.declaratorIdentifierList.identifiers) {
                OutlineSymbol s = symbol(name.text, name.index, OutlineKind.alias_, d, typeDetail(d.type));
                setTarget(s, d.type);
                add(s);
            }
    }

    /// what an alias stands for
    private void setTarget(ref OutlineSymbol s, const BaseNode type) {
        if (string name = _details ? nameOfType(text(type)) : null)
            s.refersTo = [name];
    }

    // not into function bodies, function literals, unittests and invariants: their declarations are local
    override void visit(const FunctionBody d) {}
    override void visit(const FunctionLiteralExpression d) {}
    override void visit(const Unittest d) {
        if (_details && d.tokens.length)
            add(symbol("unittest", d.tokens[0].index, OutlineKind.unittest_, d, null));
    }
    override void visit(const Invariant d) {}
}

/**
    The path (child indices from the top level) of the innermost symbol whose declaration covers the position
    `line`, `column` (0-based, as the editor counts), or null if none does. Of several declarations on the line
    (`int a; int b;`, `enum E { a, b }`) the last one whose name starts at or before the column; with the column
    before all of their names, the first (`void f()` at `void`), except on the line of the enclosing declaration's
    name: then the enclosing one (`enum E { a, b }` at `enum`).
*/
size_t[] symbolPathAt(const(OutlineSymbol)[] symbols, int line, int column) {
    size_t[] path;
    const(OutlineSymbol)[] level = symbols;
    int parentLine = -1;
    for (;;) {
        ptrdiff_t found = -1;
        foreach (i, ref s; level) {
            if (s.line > line || line > s.lastLine)
                continue;
            bool started = s.line < line || s.column <= column;
            if (started || (found < 0 && s.line != parentLine))
                found = i;
            if (!started)
                break; // the later ones start later on the line too
        }
        if (found < 0)
            return path;
        parentLine = level[found].line;
        path ~= found;
        level = level[found].children;
    }
}

/// the symbols shown for a filter: the matching ones, with their ancestors, and the best match
struct FilteredOutline {
    OutlineSymbol[] symbols;
    /// the path of the best match in `symbols` (by rank, then the first in source order); null without matches
    size_t[] best;
    size_t matches;
}

/**
    The symbols whose names match `filter` (as Open Type's filter: whole name, start, camel case humps, part; ignoring
    case), with the symbols they are declared in; all symbols for an empty filter.
*/
FilteredOutline filterOutline(const(OutlineSymbol)[] symbols, string filter) {
    FilteredOutline res;
    string lowerFilter = filter.toLower;
    MatchRank bestRank = MatchRank.none;
    size_t[] path;
    OutlineSymbol[] filterLevel(const(OutlineSymbol)[] level) {
        OutlineSymbol[] kept;
        foreach (ref s; level) {
            path ~= kept.length;
            MatchRank rank = filter.length ? matchRank(s.name, s.name.toLower, filter, lowerFilter) : MatchRank.none;
            bool match = !filter.length || rank != MatchRank.none;
            // before its members: of equal matches, the first in source order is the best
            if (match && filter.length) {
                res.matches++;
                if (rank < bestRank) {
                    bestRank = rank;
                    res.best = path.dup;
                }
            }
            OutlineSymbol copy = s.withoutChildren;
            copy.children = filterLevel(s.children);
            if (match || copy.children.length)
                kept ~= copy;
            path = path[0 .. $ - 1];
        }
        return kept;
    }
    res.symbols = filterLevel(symbols);
    return res;
}

unittest {
    import std.array : join;
    string text = "module pkg.mod;\n" ~                                   // 0
        "import std.stdio;\n" ~                                           // 1
        "class Outer(T) : Base {\n" ~                                     // 2
        "    int count, total;\n" ~                                       // 3
        "    this(int a,\n          string b) { int local; }\n" ~         // 4, 5
        "    ~this() {}\n" ~                                              // 6
        "    string name() const { struct Local {} return null; }\n" ~    // 7
        "    struct { int anonymousMember; }\n" ~                         // 8
        "    enum Color { red, green }\n" ~                               // 9
        "}\n" ~                                                           // 10
        "enum limit = 10;\n" ~                                            // 11
        "auto value = 1;\n" ~                                             // 12
        "alias Number = int;\n" ~                                         // 13
        "T twice(T)(T x) { return x; }\n" ~                               // 14
        "version (Posix) { void posixOnly(); } else { void otherOnly(); }\n" ~ // 15
        "unittest { int testLocal; }\n" ~                                 // 16
        "static this() {}\n" ~                                            // 17
        "void broken( {\n";                                               // 18
    OutlineSymbol[] o = collectOutline("mod.d", text);
    string[] top;
    foreach (s; o)
        top ~= s.label;
    assert(top == ["Outer", "limit", "value", "Number", "twice(T)(T x) : T", "posixOnly() : void",
        "otherOnly() : void", "static this"], top.join(" | "));
    const outer = o[0];
    assert(outer.kind == OutlineKind.class_ && outer.line == 2 && outer.column == 6 && outer.lastLine == 10);
    string[] members;
    foreach (s; outer.children)
        members ~= s.label;
    assert(members == ["count : int", "total : int", "this(int a, string b)", "~this", "name() : string",
        "anonymousMember : int", "Color"], members.join(" | "));
    assert(outer.children[2].kind == OutlineKind.constructor && outer.children[2].line == 4
        && outer.children[2].lastLine == 5);
    assert(outer.children[6].children.length == 2 && outer.children[6].children[1].name == "green"
        && outer.children[6].children[1].kind == OutlineKind.enumMember);
    assert(o[1].kind == OutlineKind.enumMember && o[2].kind == OutlineKind.variable && o[3].kind == OutlineKind.alias_);

    // the symbol at a line: the innermost declaration covering it
    assert(symbolPathAt(o, 5, 0) == [0, 2]);
    // "    enum Color { red, green }": before "red" the enum, then its members
    assert(symbolPathAt(o, 9, 4) == [0, 6]);
    assert(symbolPathAt(o, 9, 18) == [0, 6, 0]);
    assert(symbolPathAt(o, 9, 26) == [0, 6, 1]);
    // "    int count, total;"
    assert(symbolPathAt(o, 3, 0) == [0, 0] && symbolPathAt(o, 3, 15) == [0, 1]);
    assert(symbolPathAt(o, 10, 0) == [0]);
    assert(symbolPathAt(o, 1, 0) is null);
    assert(symbolPathAt(o, 14, 0) == [4]);

    // the filter: matches with their ancestors, the best match by rank
    FilteredOutline f = filterOutline(o, "gre");
    assert(f.symbols.length == 1 && f.symbols[0].name == "Outer" && f.symbols[0].children.length == 1
        && f.symbols[0].children[0].name == "Color" && f.symbols[0].children[0].children.length == 1);
    assert(f.matches == 1 && f.best == [0, 0, 0]);
    f = filterOutline(o, "name");
    // "Number" doesn't match; "name" (exact) beats nothing else
    assert(f.matches == 1 && f.best == [0, 0]);
    f = filterOutline(o, "o");
    // prefix matches: Outer, otherOnly; part: Color, count, total, ... the first prefix match in source order wins
    assert(f.best == [0]);
    f = filterOutline(o, "");
    assert(f.symbols.length == o.length && f.best is null && f.matches == 0);
    assert(filterOutline(o, "zzz").symbols is null);
}

// of equal matches, a declaration comes before its members
unittest {
    OutlineSymbol[] o = collectOutline("c.d", "class Outer { void outerHelper() {} }\nvoid other() {}");
    FilteredOutline f = filterOutline(o, "out");
    import std.conv : to;
    assert(f.matches == 2 && f.best == [0], f.best.to!string);
}

// each parse starts empty: the symbols of an earlier file aren't added to the next one's
unittest {
    assert(collectOutline("a.d", "void first() {}").length == 1);
    OutlineSymbol[] second = collectOutline("b.d", "void second() {}");
    assert(second.length == 1 && second[0].name == "second");
}

// comments in a declaration are left out of its label
unittest {
    OutlineSymbol[] o = collectOutline("d.d", "int f(int a, // count\n    int b /* more */, string s = \"x  y\") { return 0; }");
    assert(o.length == 1 && o[0].label == `f(int a, int b, string s = "x y") : int`, o[0].label);
}

// what a FileOutline has besides
unittest {
    string text = q{/// The module's comment
module pkg.mod;

// not about C

/// A class.
/// With more text.
@safe class C(T) : Base, I {
    int first; /// the first one
private:
    static int second, third;
    // near
    public const(T) get(U)(U u) const @nogc { return T.init; }
    protected {
        this(int a) pure {}
    }
    int last;
}
enum E {
    /// One
    one,
    two
}
void f() {}
/// works
unittest { int local; }
package(pkg) auto x = 1;
version (Posix) { private: int y; }
int z;
};
    FileOutline o = collectFileOutline("mod.d", text);
    assert(o.moduleName == "pkg.mod" && o.documentation == "The module's comment");
    // the text above has the line ends of this file, CRLF in a checkout on Windows
    string source(const OutlineSymbol s) {
        import std.array : replace;
        return text[s.begin .. s.end].replace("\r\n", "\n");
    }
    const c = o.symbols[0];
    assert(c.label == "C(T) : Base, I" && c.attributes == "@safe" && !c.protection, c.label ~ c.attributes);
    assert(c.documentation == "A class.\nWith more text.");
    import std.algorithm : endsWith, startsWith;
    assert(source(c).startsWith("/// A class.") && source(c).endsWith("int last;\n}"));
    assert(c.children[0].documentation == "the first one" && source(c.children[0]) == "int first; /// the first one");
    assert(c.children[2].name == "third" && c.children[2].protection == "private" && c.children[2].attributes == "static");
    assert(source(c.children[2]) == "static int second, third;");
    const get = c.children[3];
    assert(!get.protection && get.attributes == "const @nogc" && !get.documentation, get.attributes);
    assert(source(get).startsWith("// near\n") && source(get).endsWith("}"));
    assert(c.children[4].protection == "protected" && c.children[4].attributes == "pure" && source(c.children[4]) == "this(int a) pure {}");
    assert(c.children[5].name == "last" && c.children[5].protection == "private");
    const e = o.symbols[1];
    assert(source(e.children[0]) == "/// One\n    one" && e.children[0].documentation == "One" && !e.children[1].documentation);
    assert(o.symbols[2].name == "f" && !o.symbols[2].documentation);
    assert(o.symbols[3].kind == OutlineKind.unittest_ && o.symbols[3].documentation == "works" && source(o.symbols[3]).endsWith("local; }"));
    assert(o.symbols[4].name == "x" && o.symbols[4].protection == "package(pkg)");
    assert(o.symbols[5].name == "y" && o.symbols[5].protection == "private");
    assert(o.symbols[6].name == "z" && !o.symbols[6].protection && o.symbols.length == 7);

    // attributes in front of a group, in one branch, and with an inferred type
    static string attributes(string text) {
        import std.array : join;
        string[] res;
        void add(const(OutlineSymbol)[] level) {
            foreach (ref s; level) {
                res ~= s.name ~ ":" ~ s.protection ~ ":" ~ s.attributes;
                add(s.children);
            }
        }
        add(collectFileOutline("mod.d", text).symbols);
        return res.join(" ");
    }
    assert(attributes("private enum { a, b } int c;") == "a:private: b:private: c::");
    assert(attributes("private enum E { a } private union { int i; } private version (Posix) { int y; }") == "E:private: a:: i:private: y:private:");
    assert(attributes("version (Posix) { private: static: int x; } else { int y; } int z;") == "x:private:static y:: z::");
    string inferred = attributes("static auto create() { return 1; } override @property auto size() const { return 1; } immutable limit = 5; static x = 1;"
        ~ " private auto y = 1; enum e = 1;");
    assert(inferred == "create::static size::override @property const limit::immutable x::static y:private: e::", inferred);

    string members = "enum E {\n    one, /// first\r\n    two = 2, /** second */ three, // no documentation\n    four /// last\n}";
    const e2 = collectFileOutline("mod.d", members).symbols[0].children;
    assert(e2[0].documentation == "first" && members[e2[0].begin .. e2[0].end] == "one, /// first");
    assert(!e2[2].documentation && members[e2[2].begin .. e2[2].end] == "three" && e2[3].documentation == "last");

    assert(collectFileOutline("dir/script.d", "void f() {}").moduleName == "script");
    // half-typed code
    foreach (i; 0 .. text.length)
        collectFileOutline("mod.d", text[0 .. i]);
}

unittest {
    // half-typed code that libdparse reads behind the end of (#907)
    foreach (end; ["alias f = delegate", "@A(1)", "auto s = q\"", "auto s = 'ю", "enum e = is(int == ", "auto b = function auto", "auto b = function auto(;", "auto b = function auto(}"]) {
        OutlineSymbol[] o = collectOutline("m.d", "void main() {}\n" ~ end);
        assert(o.length && o[0].name == "main", end);
    }
    // complete code keeps its symbols, also after a label
    assert(collectOutline("m.d", "version (A):\nint a;\nvoid f() {}\n").length == 2);
    // the ends stay in the text
    foreach (text; ["class C {\n    int x;", "class C {\n    int f() { return 1", "int a; /* todo", "int a; // b"]) {
        foreach (length; 1 .. text.length + 1) {
            void check(const OutlineSymbol[] list) {
                foreach (ref s; list) {
                    assert(s.begin <= s.end && s.end <= length, text[0 .. length]);
                    check(s.children);
                }
            }
            check(collectFileOutline("m.d", text[0 .. length]).symbols);
        }
    }
}
