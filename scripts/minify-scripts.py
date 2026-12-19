#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
#
# Strip comments and redundant whitespace from shell and ucode scripts in a
# root filesystem directory, to save space on small flash devices.
#
# Line breaks are kept, so line numbers in error messages stay valid.
# Anything the lexers are not sure about (quoted strings, here-documents,
# command substitutions, template strings, regular expressions) is copied
# verbatim. A file is left untouched if it cannot be lexed, if it is a
# package conffile, or if the result is not smaller.

import os
import re
import stat
import sys

# ---------------------------------------------------------------------------
# POSIX shell
# ---------------------------------------------------------------------------

SH_META = set(";&|()<> \t\n")


class LexError(Exception):
    pass


class ShellMinifier:
    """
    A small lexer for POSIX shell, just good enough to know where comments
    are and which blanks are outside of words.

    The output is built from the input by deleting comments and blanks that
    only separate tokens. Everything inside quotes, expansions, command
    substitutions and here-documents is copied verbatim.
    """

    def __init__(self, src):
        self.s = src
        self.n = len(src)
        self.i = 0
        self.out = []
        self.heredocs = []  # pending (delimiter, strip_tabs)

    # -- helpers ------------------------------------------------------------

    def peek(self, k=0):
        j = self.i + k
        return self.s[j] if j < self.n else ""

    def emit(self, text):
        self.out.append(text)

    def last_out_char(self):
        for chunk in reversed(self.out):
            if chunk:
                return chunk[-1]
        return "\n"

    def copy_until(self, end):
        """Copy verbatim up to index end."""
        self.emit(self.s[self.i : end])
        self.i = end

    # -- verbatim constructs ------------------------------------------------

    def skip_single_quote(self):
        # at opening '
        j = self.s.find("'", self.i + 1)
        if j < 0:
            raise LexError("unterminated single quote")
        return j + 1

    def skip_double_quote(self, j):
        # j at opening "
        j += 1
        while j < self.n:
            c = self.s[j]
            if c == "\\":
                j += 2
            elif c == '"':
                return j + 1
            elif c == "`":
                j = self.skip_backtick(j)
            elif c == "$":
                j = self.skip_dollar(j)
            else:
                j += 1
        raise LexError("unterminated double quote")

    def skip_backtick(self, j):
        j += 1
        while j < self.n:
            c = self.s[j]
            if c == "\\":
                j += 2
            elif c == "`":
                return j + 1
            else:
                j += 1
        raise LexError("unterminated backtick")

    def skip_dollar(self, j):
        # j at $
        nxt = self.s[j + 1] if j + 1 < self.n else ""
        if nxt == "{":
            return self.skip_braced(j + 2)
        if nxt == "(":
            if self.s.startswith("((", j + 1):
                return self.skip_arith(j + 3)
            return self.skip_cmdsubst(j + 2)
        if nxt == "'":
            # $'...' (not POSIX, but busybox ash supports it)
            k = j + 2
            while k < self.n:
                if self.s[k] == "\\":
                    k += 2
                elif self.s[k] == "'":
                    return k + 1
                else:
                    k += 1
            raise LexError("unterminated $'")
        return j + 1

    def skip_braced(self, j):
        # after ${
        depth = 1
        while j < self.n:
            c = self.s[j]
            if c == "\\":
                j += 2
            elif c == "'":
                k = self.s.find("'", j + 1)
                if k < 0:
                    raise LexError("unterminated quote in ${}")
                j = k + 1
            elif c == '"':
                j = self.skip_double_quote(j)
            elif c == "`":
                j = self.skip_backtick(j)
            elif c == "$":
                j = self.skip_dollar(j)
            elif c == "{":
                depth += 1
                j += 1
            elif c == "}":
                depth -= 1
                j += 1
                if depth == 0:
                    return j
            else:
                j += 1
        raise LexError("unterminated ${")

    def skip_arith(self, j):
        # after $((
        depth = 2
        while j < self.n:
            c = self.s[j]
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    return j + 1
            elif c == "$":
                j = self.skip_dollar(j)
                continue
            elif c in "'\"`":
                raise LexError("quote in arithmetic expansion")
            j += 1
        raise LexError("unterminated $((")

    def skip_cmdsubst(self, j):
        # after $( : run a nested lexer in "find the end" mode, which knows
        # about quotes, comments, case patterns and nested substitutions.
        sub = ShellMinifier(self.s)
        sub.i = j
        sub.run(stop_at_paren=True)
        if sub.heredocs:
            raise LexError("here-document inside $()")
        return sub.i

    # -- here-documents -----------------------------------------------------

    def read_heredoc_op(self):
        # at "<<" (not "<<<"); copy the operator and the delimiter word
        j = self.i + 2
        strip = False
        if j < self.n and self.s[j] == "-":
            strip = True
            j += 1
        while j < self.n and self.s[j] in " \t":
            j += 1
        k = j
        delim = []
        while k < self.n and self.s[k] not in SH_META:
            c = self.s[k]
            if c == "'":
                e = self.s.find("'", k + 1)
                if e < 0:
                    raise LexError("bad here-doc delimiter")
                delim.append(self.s[k + 1 : e])
                k = e + 1
            elif c == '"':
                e = self.s.find('"', k + 1)
                if e < 0:
                    raise LexError("bad here-doc delimiter")
                delim.append(self.s[k + 1 : e])
                k = e + 1
            elif c == "\\":
                delim.append(self.s[k + 1 : k + 2])
                k += 2
            else:
                delim.append(c)
                k += 1
        if not delim:
            raise LexError("missing here-doc delimiter")
        self.heredocs.append(("".join(delim), strip))
        self.copy_until(k)

    def read_heredoc_bodies(self):
        # at the start of the line following the here-doc operator(s)
        for delim, strip in self.heredocs:
            while True:
                if self.i >= self.n:
                    raise LexError("unterminated here-document")
                e = self.s.find("\n", self.i)
                e = self.n if e < 0 else e + 1
                line = self.s[self.i : e].rstrip("\n")
                self.copy_until(e)
                if (line.lstrip("\t") if strip else line) == delim:
                    break
        self.heredocs = []

    # -- main loop ----------------------------------------------------------

    def run(self, stop_at_paren=False):
        s = self.s
        word_start = True  # a '#' here starts a comment
        line_start = True
        pending_blank = False
        cmd_pos = True  # next word is in command position
        case_state = []  # stack: "word", "in", "pattern", "body"
        paren = 0
        continued = False
        in_word = False
        prev_word = False  # the last output token was (part of) a word
        cur_word = None  # text of the current word, None if not plain

        def finish_word():
            # just enough keyword tracking to know where case patterns are
            nonlocal in_word, cmd_pos
            in_word = False
            w = cur_word
            top = case_state[-1] if case_state else None
            if top == "word":
                case_state[-1] = "pre-in"
            elif top == "pre-in" and w == "in":
                case_state[-1] = "pattern"
            elif top == "pattern":
                if w == "esac":
                    case_state.pop()
                    cmd_pos = False
            elif cmd_pos and w == "esac" and top == "body":
                case_state.pop()
                cmd_pos = False
            elif cmd_pos and w == "case":
                case_state.append("word")
                cmd_pos = False
            elif cmd_pos and w in ("then", "do", "else", "elif", "if", "while",
                                   "until", "{", "}", "!", "time"):
                pass
            else:
                cmd_pos = False

        while self.i < self.n:
            c = s[self.i]
            if in_word and c in SH_META:
                finish_word()

            if line_start:
                # strip indentation (unless the previous line was continued
                # with a backslash, where a blank separates words)
                j = self.i
                while j < self.n and s[j] in " \t":
                    j += 1
                if continued and j > self.i:
                    self.emit(" ")
                self.i = j
                line_start = False
                continued = False
                pending_blank = False
                word_start = True
                continue

            if c in " \t":
                pending_blank = True
                word_start = True
                self.i += 1
                continue

            if c == "#" and word_start:
                # comment until end of line
                e = s.find("\n", self.i)
                self.i = self.n if e < 0 else e
                pending_blank = False
                continue

            if c == "\n":
                self.emit("\n")
                self.i += 1
                pending_blank = False
                line_start = True
                word_start = True
                if self.heredocs:
                    self.read_heredoc_bodies()
                # a newline ends a simple command
                cmd_pos = True
                continue

            if pending_blank:
                prev = self.last_out_char()
                if prev == "\n":
                    pass
                elif prev_word and c not in SH_META:
                    # two words
                    self.emit(" ")
                elif prev_word:
                    if c in "<>&" and prev.isdigit():
                        # "echo 2 >f" is not "echo 2>f", and busybox ash
                        # reads "flock 1000&>f" as a redirection of fd 1000
                        self.emit(" ")
                    elif c == "(":
                        # "! (" is not "!(", an extglob pattern in bash
                        self.emit(" ")
                elif c not in SH_META:
                    pass
                elif c in "<>&|;" and prev in "<>&|;":
                    # do not create new operators like ";;", "&&" or ">>"
                    self.emit(" ")
                elif c in "()" and prev in "()":
                    # "( (" is not "((", which means arithmetic in bash
                    self.emit(" ")
                pending_blank = False
            prev_word = c not in SH_META

            if c == "\\":
                if self.peek(1) == "\n":
                    # line continuation
                    self.emit("\\\n")
                    self.i += 2
                    line_start = True
                    continued = True
                    continue
                self.copy_until(min(self.i + 2, self.n))
                word_start = False
                in_word = True
                cur_word = None
                continue

            if c == "'":
                self.copy_until(self.skip_single_quote())
                word_start = False
                in_word = True
                cur_word = None
                continue

            if c == '"':
                self.copy_until(self.skip_double_quote(self.i))
                word_start = False
                in_word = True
                cur_word = None
                continue

            if c == "`":
                self.copy_until(self.skip_backtick(self.i))
                word_start = False
                in_word = True
                cur_word = None
                continue

            if c == "$":
                self.copy_until(self.skip_dollar(self.i))
                word_start = False
                in_word = True
                cur_word = None
                continue

            if c == "<" and s.startswith("<<", self.i) and not s.startswith("<<<", self.i):
                self.read_heredoc_op()
                word_start = True
                continue

            if c in ";&|<>":
                if c == ";" and s.startswith(";;", self.i):
                    self.emit(";;")
                    self.i += 2
                    if case_state:
                        case_state[-1] = "pattern"
                    cmd_pos = True
                    word_start = True
                    continue
                self.emit(c)
                self.i += 1
                word_start = True
                if c in ";&|":
                    cmd_pos = True
                continue

            if c == "(":
                self.emit(c)
                self.i += 1
                word_start = True
                if case_state and case_state[-1] == "pattern":
                    continue
                paren += 1
                cmd_pos = True
                continue

            if c == ")":
                self.emit(c)
                self.i += 1
                word_start = True
                if case_state and case_state[-1] == "pattern":
                    case_state[-1] = "body"
                    cmd_pos = True
                    continue
                if paren == 0:
                    if stop_at_paren:
                        if case_state:
                            raise LexError("unbalanced case in $()")
                        return
                    raise LexError("unbalanced )")
                paren -= 1
                cmd_pos = False
                continue

            # plain word part
            j = self.i
            while j < self.n and s[j] not in SH_META and s[j] not in "\\'\"`$":
                j += 1
            if j == self.i:
                raise LexError("lexer stuck")
            if not in_word:
                cur_word = ""
            if cur_word is not None:
                cur_word += s[self.i : j]
            in_word = True
            self.copy_until(j)
            word_start = False

        if in_word:
            finish_word()
        if stop_at_paren:
            raise LexError("unterminated $(")
        if self.heredocs:
            raise LexError("unterminated here-document")
        if case_state:
            raise LexError("unterminated case")

    def minify(self):
        shebang = ""
        if self.s.startswith("#!"):
            e = self.s.find("\n")
            e = self.n if e < 0 else e + 1
            shebang = self.s[:e]
            self.i = e
        self.run()
        body = "".join(self.out)
        return shebang + body


def minify_shell(src):
    m = ShellMinifier(src)
    return m.minify()


# ---------------------------------------------------------------------------
# ucode
# ---------------------------------------------------------------------------

UC_IDENT = re.compile(r"[A-Za-z0-9_$]")
# after these tokens a '/' starts a regular expression
UC_REGEX_KEYWORDS = {
    "return", "typeof", "in", "delete", "case", "do", "else", "throw",
    "void", "instanceof",
}
UC_TIGHT = set("(){}[],;:")


class UcodeMinifier:
    """
    Lexer for ucode in raw mode, just good enough to find comments and
    blanks between tokens. Strings, template literals and regular
    expression literals are copied verbatim.
    """

    def __init__(self, src):
        self.s = src
        self.n = len(src)
        self.out = []

    def run(self):
        s, n = self.s, self.n
        i = 0
        out = self.out
        prev_tok = ""  # last significant token, to tell regex from division
        pending = False
        line_start = True
        brace_stack = []  # for ${ } inside template literals

        def emit_tok(text, kind):
            nonlocal pending, prev_tok
            if pending:
                last = out[-1][-1] if out and out[-1] else "\n"
                first = text[0]
                if last != "\n" and last not in UC_TIGHT and first not in UC_TIGHT:
                    out.append(" ")
                pending = False
            out.append(text)
            prev_tok = kind

        def regex_allowed():
            if prev_tok in ("", "op"):
                return True
            if prev_tok.startswith("kw:"):
                return prev_tok[3:] in UC_REGEX_KEYWORDS
            return False

        def skip_string(j, q):
            j += 1
            while j < n:
                c = s[j]
                if c == "\\":
                    j += 2
                    continue
                if c == q:
                    return j + 1
                if c == "\n" and q != "`":
                    raise LexError("newline in string")
                j += 1
            raise LexError("unterminated string")

        def skip_template(j):
            # j after the opening backtick or a closing '}' of ${ };
            # returns (index, ended) where ended is False if a ${ opened
            while j < n:
                c = s[j]
                if c == "\\":
                    j += 2
                    continue
                if c == "`":
                    return j + 1, True
                if c == "$" and j + 1 < n and s[j + 1] == "{":
                    return j + 2, False
                j += 1
            raise LexError("unterminated template")

        def skip_regex(j):
            j += 1
            in_class = False
            while j < n:
                c = s[j]
                if c == "\\":
                    j += 2
                    continue
                if c == "\n":
                    raise LexError("newline in regex")
                if in_class:
                    if c == "]":
                        in_class = False
                elif c == "[":
                    in_class = True
                elif c == "/":
                    j += 1
                    while j < n and s[j] in "gis":
                        j += 1
                    return j
                j += 1
            raise LexError("unterminated regex")

        if s.startswith("#!"):
            e = s.find("\n")
            e = n if e < 0 else e
            out.append(s[:e])
            i = e

        while i < n:
            c = s[i]
            if c == "\n":
                # drop trailing blanks, keep the line break
                pending = False
                out.append("\n")
                i += 1
                continue
            if c in " \t\r\f\v":
                pending = True
                i += 1
                continue
            if c == "/" and i + 1 < n and s[i + 1] == "/":
                e = s.find("\n", i)
                i = n if e < 0 else e
                continue
            if c == "/" and i + 1 < n and s[i + 1] == "*":
                e = s.find("*/", i + 2)
                if e < 0:
                    raise LexError("unterminated comment")
                # keep the line breaks of multi-line comments
                nl = s.count("\n", i, e)
                if nl:
                    out.append("\n" * nl)
                    pending = False
                else:
                    pending = True
                i = e + 2
                continue
            if c in "'\"":
                e = skip_string(i, c)
                emit_tok(s[i:e], "val")
                i = e
                continue
            if c == "`":
                e, ended = skip_template(i + 1)
                emit_tok(s[i:e], "val" if ended else "op")
                if not ended:
                    brace_stack.append("tpl")
                i = e
                continue
            if c == "/" and regex_allowed():
                e = skip_regex(i)
                emit_tok(s[i:e], "val")
                i = e
                continue
            if c == "{":
                brace_stack.append("{")
                emit_tok(c, "op")
                i += 1
                continue
            if c == "}":
                if not brace_stack:
                    raise LexError("unbalanced }")
                kind = brace_stack.pop()
                if kind == "tpl":
                    e, ended = skip_template(i + 1)
                    emit_tok(s[i:e], "val" if ended else "op")
                    if not ended:
                        brace_stack.append("tpl")
                    i = e
                    continue
                emit_tok(c, "close")
                i += 1
                continue
            if UC_IDENT.match(c):
                j = i
                while j < n and (UC_IDENT.match(s[j]) or
                                 (s[j] == "." and s[i].isdigit())):
                    j += 1
                word = s[i:j]
                if word[0].isdigit():
                    kind = "val"
                elif word in ("this", "true", "false", "null"):
                    kind = "val"
                else:
                    kind = "kw:" + word if word in UC_REGEX_KEYWORDS else "val"
                emit_tok(word, kind)
                i = j
                continue
            if c in ")]":
                emit_tok(c, "val")
                i += 1
                continue
            # any other punctuation: copy one char, the blank logic keeps
            # a space between neighbouring operator characters
            if c in "+-" and i + 1 < n and s[i + 1] == c:
                emit_tok(c + c, "postfix" if prev_tok == "val" else "op")
                prev_tok = "val" if prev_tok == "val" else "op"
                i += 2
                continue
            emit_tok(c, "op")
            i += 1

        if brace_stack:
            raise LexError("unbalanced {")
        return "".join(out)


def minify_ucode(src):
    if "{%" in src or "{{" in src:
        # probably a template, not raw code
        return None
    return UcodeMinifier(src).run()


# ---------------------------------------------------------------------------
# driver
# ---------------------------------------------------------------------------


def file_kind(path, head):
    if head.startswith(b"#!"):
        line = head.split(b"\n", 1)[0]
        if b"ucode" in line:
            if b"-T" in line:
                return None
            return "ucode"
        if re.search(rb"/(ba)?sh\b|/ash\b", line):
            if b"bash" in line:
                return None
            return "sh"
        return None
    if path.endswith(".uc"):
        return "ucode"
    if path.endswith(".sh"):
        return "sh"
    return None


def conffiles(root):
    """Return the files and directories listed as conffiles by packages."""
    files, dirs = set(), []
    for d in ("lib/apk/packages", "usr/lib/opkg/info"):
        p = os.path.join(root, d)
        if not os.path.isdir(p):
            continue
        for f in os.listdir(p):
            if not f.endswith(".conffiles"):
                continue
            with open(os.path.join(p, f), errors="replace") as fh:
                for l in fh:
                    l = l.strip().strip("/")
                    if not l:
                        continue
                    if os.path.isdir(os.path.join(root, l)):
                        dirs.append(l + "/")
                    else:
                        files.add(l)
    return files, tuple(dirs)


def main():
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <rootfs dir>", file=sys.stderr)
        return 1
    root = sys.argv[1]
    skip_files, skip_dirs = conffiles(root)
    saved = 0
    count = 0
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = os.path.relpath(dirpath, root)
        if rel_dir in ("lib/apk", "usr/lib/opkg"):
            dirnames[:] = []
            continue
        for f in filenames:
            path = os.path.join(dirpath, f)
            rel = os.path.normpath(os.path.join(rel_dir, f))
            if rel in skip_files or rel.startswith(skip_dirs):
                continue
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode) or st.st_nlink > 1:
                continue
            with open(path, "rb") as fh:
                data = fh.read()
            kind = file_kind(f, data[:128])
            if kind is None or b"\0" in data:
                continue
            try:
                src = data.decode("utf-8")
                if kind == "sh":
                    res = minify_shell(src)
                else:
                    res = minify_ucode(src)
            except (LexError, UnicodeDecodeError) as e:
                print(f"minify-scripts: skipping {rel}: {e}", file=sys.stderr)
                continue
            if res is None:
                continue
            new = res.encode("utf-8")
            if len(new) >= len(data):
                continue
            with open(path, "wb") as fh:
                fh.write(new)
            os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
            saved += len(data) - len(new)
            count += 1
    print(f"minify-scripts: {count} files, {saved} bytes saved")
    return 0


if __name__ == "__main__":
    sys.exit(main())
