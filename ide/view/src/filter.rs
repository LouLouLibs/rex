//! What must not pass between the two terminals.
//!
//! Out: the pane's program tells its terminal things that are not for the screen: its status, notifications, its title and
//! folder. Rex already has them from the pane itself; from here they would count a second time, as another agent.
//! In: this terminal answers the questions the program asked its own terminal, which that one has answered already.

/// Splits input into keys: whole escape sequences, or single bytes.
pub fn split(bytes: &[u8]) -> Vec<&[u8]> {
    let mut keys = Vec::new();
    let mut at = 0;
    while at < bytes.len() {
        let rest = &bytes[at..];
        let len = match rest {
            [0x1b, b'[', tail @ ..] => tail.iter().position(|b| (0x40..=0x7e).contains(b)).map_or(rest.len(), |end| end + 3),
            [0x1b, b'O', _, ..] => 3,
            // Alt+] and Alt+P are two bytes; an answer goes on with a number, > or a few letters, and has an end.
            [0x1b, b']' | b'P' | b'_', c, ..] if *c != 0x1b => string_end(rest).unwrap_or(1),
            _ => 1,
        };
        keys.push(&rest[..len]);
        at += len;
    }
    keys
}

/// Length of an OSC, DCS or APC at the start of bytes, with its end (BEL or ESC \).
fn string_end(bytes: &[u8]) -> Option<usize> {
    (2..bytes.len()).find_map(|i| match bytes[i] {
        0x07 if bytes[1] == b']' => Some(i + 1),
        b'\\' if i > 2 && bytes[i - 1] == 0x1b => Some(i + 1),
        _ => None,
    })
}

/// Ctrl+Q, plain or as the kitty (`ESC[113;5u`) or modifyOtherKeys (`ESC[27;5;113~`) protocol writes it, with Caps or Num Lock too.
pub fn is_close(key: &[u8]) -> bool {
    if key == [0x11] {
        return true;
    }
    let Some(body) = key.strip_prefix(b"\x1b[").and_then(|b| std::str::from_utf8(b).ok()) else { return false };
    let number = |s: Option<&str>| s.and_then(|s| s.split(':').next()).and_then(|s| s.parse::<u32>().ok());
    let (code, mods) = if let Some(body) = body.strip_suffix('u') {
        let mut parts = body.split(';');
        let code = number(parts.next());
        let mods = parts.next();
        if mods.and_then(|m| m.split(':').nth(1)) == Some("3") {
            return false; // the key going up again
        }
        (code, number(mods))
    } else if let Some(body) = body.strip_suffix('~').and_then(|b| b.strip_prefix("27;")) {
        let mut parts = body.split(';');
        let mods = number(parts.next());
        (number(parts.next()), mods)
    } else {
        return false;
    };
    code == Some(113) && mods.is_some_and(|m| m.saturating_sub(1) & !(64 | 128) == 4)
}

/// An answer of this terminal, not something typed.
pub fn is_answer(key: &[u8]) -> bool {
    match key {
        [0x1b, b']' | b'P' | b'_', _, _, ..] => true,
        [0x1b, b'[', body @ .., last] => match last {
            b'c' => matches!(body.first(), Some(b'?' | b'>' | b'=')),
            b'u' | b'y' | b'n' => body.first() == Some(&b'?'),
            // the cursor's place; 1;2R could also be Shift+F3
            b'R' => body.first() == Some(&b'?') || body.contains(&b';') && !body.starts_with(b"1;"),
            _ => false,
        },
        _ => false,
    }
}

/// OSC codes that may pass: colors, links, the clipboard.
fn passes(osc: &[u8]) -> bool {
    let code = osc[2..].split(|b| !b.is_ascii_digit()).next().unwrap_or_default();
    matches!(code, b"4" | b"5" | b"8" | b"10" | b"11" | b"12" | b"52" | b"104" | b"105" | b"110" | b"111" | b"112")
}

/// Leaves out the other OSCs, also when one arrives in several pieces.
#[derive(Default)]
pub struct Out {
    held: Vec<u8>,
    /// The last piece ended inside an image or another string that passes.
    inside: bool,
}

impl Out {
    pub fn strip(&mut self, bytes: &[u8]) -> Vec<u8> {
        let mut all = std::mem::take(&mut self.held);
        all.extend_from_slice(bytes);
        let mut out = Vec::with_capacity(all.len());
        let mut at = 0;
        while at < all.len() {
            let rest = &all[at..];
            if self.inside {
                let end = rest.windows(2).position(|w| w == b"\x1b\\").map(|i| i + 2);
                self.inside = end.is_none();
                let mut n = end.unwrap_or(rest.len());
                if end.is_none() && rest.ends_with(b"\x1b") {
                    n -= 1; // perhaps the first half of its end
                    self.held = vec![0x1b];
                }
                out.extend_from_slice(&rest[..n]);
                if self.inside {
                    break;
                }
                at += n;
            } else if rest[0] != 0x1b {
                let n = rest.iter().position(|b| *b == 0x1b).unwrap_or(rest.len());
                out.extend_from_slice(&rest[..n]);
                at += n;
            } else if rest.len() == 1 {
                self.held = rest.to_vec();
                break;
            } else if rest[1] == b'P' || rest[1] == b'_' {
                // An image, say: as it is, but do not look for an OSC inside it.
                out.extend_from_slice(&rest[..2]);
                at += 2;
                self.inside = true;
            } else if rest[1] == b']' {
                match string_end(rest) {
                    Some(n) => {
                        if passes(&rest[..n]) {
                            out.extend_from_slice(&rest[..n]);
                        }
                        at += n;
                    }
                    None if rest.len() < 1 << 20 => {
                        self.held = rest.to_vec();
                        break;
                    }
                    None => {
                        out.extend_from_slice(rest); // no end in sight: not ours to hold
                        break;
                    }
                }
            } else {
                out.extend_from_slice(&rest[..2]);
                at += 2;
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn close_key() {
        for key in [&b"\x11"[..], b"\x1b[113;5u", b"\x1b[113;133u", b"\x1b[113::81;5:1u", b"\x1b[27;5;113~"] {
            assert!(is_close(key), "{key:?}");
        }
        for key in [&b"q"[..], b"\x1b[113;5:3u", b"\x1b[113;6u", b"\x1b[113u", b"\x1b[98;5u", b"\x1b[A", b"\x1b"] {
            assert!(!is_close(key), "{key:?}");
        }
    }

    #[test]
    fn answers_are_not_typed() {
        for key in [&b"\x1b[?62;22c"[..], b"\x1b[>1;10;0c", b"\x1b[?1u", b"\x1b[?2026;2$y", b"\x1b[12;40R", b"\x1b]11;rgb:00/00/00\x1b\\", b"\x1bP>|x\x1b\\"] {
            assert_eq!(split(key), vec![key]);
            assert!(is_answer(key), "{key:?}");
        }
        for key in [&b"a"[..], b"\x1b[A", b"\x1b[1;2R", b"\x1b[13;2u", b"\x1b[200~", b"\x1b[<0;3;4M", b"\x1b[I", b"\x1bOA"] {
            assert_eq!(split(key), vec![key]);
            assert!(!is_answer(key), "{key:?}");
        }
        assert_eq!(split(b"\x1b]x"), vec![&b"\x1b"[..], b"]", b"x"]);
    }

    #[test]
    fn status_and_title_stay_behind() {
        let input = b"a\x1b]7577;s=1\x1b\\b\x1b]2;title\x07\x1b]8;;http://x\x1b\\l\x1b]8;;\x1b\\\x1b_Gimg\x1b]0;\x1b\\\x1b[1mz\x1b]9;hi\x07";
        let want = b"ab\x1b]8;;http://x\x1b\\l\x1b]8;;\x1b\\\x1b_Gimg\x1b]0;\x1b\\\x1b[1mz";
        for cut in 0..=input.len() {
            let mut f = Out::default();
            let mut got = f.strip(&input[..cut]);
            got.extend(f.strip(&input[cut..]));
            assert_eq!(got, want, "cut at {cut}");
        }
    }
}
