# The box for a message to an agent, in a floating pane: say.py DIR FILE
# (a program and not a Lua block, because Rex gives pastes only to terminals). FILE has the agent's name, its state, what it said
# last and the message it suggests, a line each, then a draft; it is removed. Not as arguments: anyone on the machine can read those.
#
# It never types into the agent itself. Enter leaves the text in DIR/send; init.lua takes it (renames it), checks the
# agent's screen, sends it, and answers in DIR/reply: "ok", or why nothing was sent. Then the text is still here.
import codecs, os, re, select, shutil, signal, sys, termios, time, tty, unicodedata

DIR, FILE = sys.argv[1:]
with open(FILE, encoding="utf-8", errors="replace", newline="") as f:
    NAME, ABOUT, STATUS, IDEA, DRAFT = (f.read().split("\n", 4) + [""] * 5)[:5]
IDEA = "".join(c for c in IDEA if unicodedata.category(c) != "Cc")
os.remove(FILE)
WAIT = 15                                            # seconds for init.lua to take the text
text, pos, note, sure = [], 0, None, False
draft = []                                           # what the box starts with; esc need not ask before dropping that


def wide(c):
    return 0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in "WF" else 1


def fit(s, w):
    out, used = "", 0
    for c in s:
        if used + wide(c) > w - 1:
            return out + "…"
        out, used = out + c, used + wide(c)
    return out


def rows(w, text=text):
    """The text in rows of at most w cells, broken between words: [(first, past the last), ...]"""
    out, start, used, space = [], 0, 0, None
    for i, c in enumerate(text):
        if c == "\n":
            out.append((start, i))
            start, used, space = i + 1, 0, None
            continue
        if used + wide(c) > w and c != " ":
            cut = space if space is not None and space > start else i
            out.append((start, cut))
            start, space = cut, None
            used = sum(wide(x) for x in text[start:i])
        used += wide(c)
        if c == " ":
            space = i + 1
    return out + [(start, len(text))]


def draw(waiting=False):
    size = os.get_terminal_size(1)
    w, h = max(size.columns, 10), max(size.lines, 3)
    head = [("1;38;5;215", "To " + NAME, "  ·  " + ABOUT if ABOUT else "")]
    if STATUS and h >= 7:
        head.append(("38;5;243", STATUS, ""))
    lines = []
    for style, a, b in head:
        a = fit(a, w - 2)
        lines.append(" \x1b[%sm%s\x1b[0;38;5;243m%s\x1b[0m" % (style, a, fit(b, w - 2 - sum(map(wide, a))) if b else ""))
    if h >= 6:
        lines.append("")
    room, all_rows = max(1, h - len(lines) - 1), rows(w - 5)
    at = max(i for i, (a, _) in enumerate(all_rows) if a <= pos)
    top = max(0, min(at - room // 2, len(all_rows) - room))
    y = len(lines) + at - top + 1
    x = 4 + sum(wide(c) for c in text[all_rows[at][0]:pos])
    idea = [] if text else rows(w - 5, IDEA) if IDEA else []
    for i in range(top, top + room):
        if idea:
            lines.append(" \x1b[38;5;215m%s\x1b[38;5;243m %s\x1b[0m" % (" " if i else "❯", IDEA[slice(*idea[i])]) if i < len(idea) else "")
        elif i < len(all_rows):
            a, b = all_rows[i]
            lines.append(" \x1b[38;5;215m%s\x1b[0m %s" % ("❯" if i == 0 else "↑" if i == top else " ", "".join(text[a:b])))
        else:
            lines.append("")
    foot = "\x1b[38;5;214m" + fit(note, w - 2) if note else "\x1b[38;5;243m" + fit("tab use this suggestion   or type your own   esc close" if idea else "enter send   shift+enter or ctrl+j new line   esc close", w - 2)
    lines.append(" " + foot + "\x1b[0m")
    out = "\x1b[?25l" + "".join("\x1b[%d;1H%s\x1b[K" % (i + 1, l) for i, l in enumerate(lines[:h]))
    if not waiting:
        out += "\x1b[%d;%dH\x1b[?25h" % (y, min(x, w))
    os.write(1, out.encode())


def insert(s):
    global pos
    s = s.replace("\r\n", "\n").replace("\r", "\n").replace("\t", "    ")
    new = [c for c in s if c == "\n" or unicodedata.category(c) != "Cc"]
    text[pos:pos] = new
    pos += len(new)


def send():
    """Hand the text over and wait for the verdict. True when it was sent."""
    global note
    note = "sending..."
    draw(True)
    if os.path.exists(DIR + "/reply"):
        os.remove(DIR + "/reply")
    with open(DIR + "/new", "w", encoding="utf-8") as f:
        f.write("".join(text))
    os.rename(DIR + "/new", DIR + "/send")
    end = time.time() + WAIT
    while True:
        try:
            with open(DIR + "/reply", encoding="utf-8", errors="replace") as f:
                said = f.read()
            note = None if said == "ok" else "nothing sent: " + said
            return said == "ok"
        except FileNotFoundError:
            pass
        if time.time() > end:
            try:
                os.remove(DIR + "/send")             # still there: nobody took it, and now nobody can
                note = "nothing sent: the dashboard does not answer (is it still open?)"
                return False
            except FileNotFoundError:
                if time.time() > end + WAIT:
                    note = "no answer: it may have been sent, look at the agent's screen first"
                    return False
        time.sleep(0.1)


def word_left():
    i = pos
    while i > 0 and text[i - 1].isspace():
        i -= 1
    while i > 0 and not text[i - 1].isspace():
        i -= 1
    return i


def word_right():
    i = pos
    while i < len(text) and text[i].isspace():
        i += 1
    while i < len(text) and not text[i].isspace():
        i += 1
    return i


def vertical(d):
    global pos
    w = os.get_terminal_size(1).columns - 5
    r = rows(max(w, 5))
    at = max(i for i, (a, _) in enumerate(r) if a <= pos)
    to = at + d
    if not 0 <= to < len(r):
        pos = 0 if d < 0 else len(text)
        return
    last = r[to][1] if to == len(r) - 1 or text[r[to][1]] == "\n" else r[to][1] - 1      # a broken row ends before the next one starts
    pos = min(r[to][0] + pos - r[at][0], last)


def click(x, y):
    """Puts the cursor where someone clicked, by column and row from 1."""
    global pos
    size = os.get_terminal_size(1)
    w, h = max(size.columns, 10), max(size.lines, 3)
    above = 1 + (1 if STATUS and h >= 7 else 0) + (1 if h >= 6 else 0)
    room, r = max(1, h - above - 1), rows(w - 5)
    at = max(i for i, (a, _) in enumerate(r) if a <= pos)
    top = max(0, min(at - room // 2, len(r) - room))
    if not above < y <= above + room:
        return
    to, left = top + y - above - 1, x - 4
    if to >= len(r):
        pos = len(text)
        return
    pos, end = r[to][0], r[to][1] if to == len(r) - 1 or text[r[to][1]] == "\n" else r[to][1] - 1
    while pos < end and left >= wide(text[pos]):
        left -= wide(text[pos])
        pos += 1


def key(k):
    """One key; True when the box is done."""
    global pos, note, sure
    was_sure, sure, note = sure, False, None
    line = lambda i: max(j for j in range(i + 1) if j == 0 or text[j - 1] == "\n")
    if k in ("tab", "right") and IDEA and not text:
        insert(IDEA)
    elif k == "enter":
        if IDEA and not text:
            note = "tab first takes the suggestion, then enter sends it"
            return False
        if not "".join(text).strip():
            note = "nothing written yet"
            return False
        return send()
    elif k == "newline":
        insert("\n")
    elif k == "esc":
        if text and text != draft and "".join(text) != IDEA and not was_sure:
            sure, note = True, "esc again throws this text away"
            return False
        return True
    elif k == "left":
        pos = max(0, pos - 1)
    elif k == "right":
        pos = min(len(text), pos + 1)
    elif k == "up":
        vertical(-1)
    elif k == "down":
        vertical(1)
    elif k == "home":
        pos = line(pos)
    elif k == "end":
        while pos < len(text) and text[pos] != "\n":
            pos += 1
    elif k == "word left":
        pos = word_left()
    elif k == "word right":
        pos = word_right()
    elif k == "backspace" and pos > 0:
        pos -= 1
        del text[pos]
    elif k == "delete":
        del text[pos:pos + 1]
    elif k == "cut word":
        i = word_left()
        del text[i:pos]
        pos = i
    elif k == "cut line":
        i = line(pos)
        del text[i:pos]
        pos = i
    elif k == "cut rest":
        i = pos
        while i < len(text) and text[i] != "\n":
            i += 1
        del text[pos:i]
    return False


CTRL = {"a": "home", "e": "end", "b": "left", "f": "right", "p": "up", "n": "down", "h": "backspace", "d": "delete",
        "w": "cut word", "u": "cut line", "k": "cut rest", "j": "newline", "m": "enter", "i": "tab", "c": "esc"}
CSI = {"A": "up", "B": "down", "C": "right", "D": "left", "H": "home", "F": "end", "1~": "home", "3~": "delete", "4~": "end", "7~": "home", "8~": "end"}
KITTY = {13: "enter", 27: "esc", 127: "backspace", 9: "tab"}


def named(seq):
    """The key of an escape sequence, without its leading ESC [ or ESC O."""
    m = re.match(r"^([\d:;]*)([A-Za-z~])$", seq)
    if not m:
        return None
    n = [int(x.split(":")[0] or 1) for x in m.group(1).split(";")] if m.group(1) else []
    mod = (n[1] if len(n) > 1 else 1) - 1 & ~192     # without caps lock and num lock
    if m.group(2) == "u":
        code = n[0] if n else 0
        if code == 13:
            return "newline" if mod else "enter"
        if code == 9 and mod:
            return None
        if code == 127 and mod:
            return "cut word"
        if code in KITTY:
            return KITTY[code]
        if mod & 4 and code < 128:
            return CTRL.get(chr(code).lower())
        if mod & 2:
            return {"b": "word left", "f": "word right"}.get(chr(code).lower())
        return None
    k = CSI.get(m.group(1).split(";")[0] + "~" if m.group(2) == "~" else m.group(2))
    return {"left": "word left", "right": "word right"}.get(k, k) if mod else k


def main():
    global note, sure
    buf, decode = "", codecs.getincrementaldecoder("utf-8")("replace").decode
    draw()
    while True:
        try:
            ready = select.select([0], [], [], 0.05 if buf and not buf.startswith("\x1b[200~") else None)[0]
        except InterruptedError:
            ready = None
        if ready:
            data = os.read(0, 65536)
            if not data:
                return
            buf += decode(data)
        while buf:
            if buf[0] != "\x1b":
                n = re.match(r"[^\x00-\x1f\x7f]*", buf).end()
                if n:
                    note, sure = None, False
                    insert(buf[:n])
                    buf = buf[n:]
                    continue
                c, buf = buf[0], buf[1:]
                k = "enter" if c == "\r" else "newline" if c == "\n" else "backspace" if c in "\x7f\x08" else CTRL.get(chr(ord(c) + 96))
            elif buf.startswith("\x1b[200~"):
                end = buf.find("\x1b[201~")
                if end < 0:
                    break
                note, sure = None, False
                insert(buf[6:end])
                buf = buf[end + 6:]
                continue
            else:
                m = re.match(r"\x1b(?:\[([\x20-\x3f]*[\x40-\x7e])|O([A-Za-z])|([^\[O]))", buf)
                hit = re.match(r"\x1b\[<(\d+);(\d+);(\d+)([Mm])", buf)
                if hit:
                    buf = buf[hit.end():]
                    if hit.group(1) == "0" and hit.group(4) == "M":
                        note, sure = None, False
                        click(int(hit.group(2)), int(hit.group(3)))
                    continue
                if m:
                    buf = buf[m.end():]
                    k = named(m.group(1) or m.group(2)) if m.group(3) is None else {
                        "\r": "newline", "\n": "newline", "b": "word left", "f": "word right", "\x7f": "cut word", "\x1b": "esc"}.get(m.group(3))
                elif ready:                          # the rest may still come
                    break
                else:
                    k, buf = "esc", ""
            if k and key(k):
                return
        draw()


def stop(*_):
    raise SystemExit


signal.signal(signal.SIGWINCH, lambda *_: draw())
for s in (signal.SIGHUP, signal.SIGTERM):
    signal.signal(s, stop)
os.umask(0o077)
os.makedirs(DIR)
if DRAFT:
    insert(DRAFT)
    draft = list(text)
old = termios.tcgetattr(0)
try:
    tty.setraw(0)
    with open(DIR + "/pid", "w") as f:
        f.write(str(os.getpid()))
    os.write(1, b"\x1b]2;Message to " + re.sub(r"[\x00-\x1f\x7f]", " ", NAME).encode() + b"\x07\x1b[?1049h\x1b[2J\x1b[?2004h\x1b[>1u\x1b[?1000h\x1b[?1006h")
    main()
finally:
    shutil.rmtree(DIR, ignore_errors=True)
    try:
        os.write(1, b"\x1b[?1006l\x1b[?1000l\x1b[<u\x1b[?2004l\x1b[?1049l\x1b[?25h")
        termios.tcsetattr(0, termios.TCSADRAIN, old)
    except OSError:
        pass
