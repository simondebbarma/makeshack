use std::env;
use std::ffi::OsStr;
use std::io::{self, IsTerminal};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Style {
    color: bool,
    unicode: bool,
}

fn should_enable_fancy(is_tty: bool, no_color: Option<&OsStr>, term: Option<&OsStr>) -> bool {
    if !is_tty {
        return false;
    }
    if no_color.is_some_and(|v| !v.is_empty()) {
        return false;
    }
    if term.is_some_and(|v| v == OsStr::new("dumb")) {
        return false;
    }
    true
}

impl Style {
    pub fn stdout() -> Self {
        let fancy = should_enable_fancy(
            io::stdout().is_terminal(),
            env::var_os("NO_COLOR").as_deref(),
            env::var_os("TERM").as_deref(),
        );
        Self {
            color: fancy,
            unicode: fancy,
        }
    }

    #[cfg(test)]
    pub fn plain() -> Self {
        Self {
            color: false,
            unicode: false,
        }
    }

    pub fn is_fancy(&self) -> bool {
        self.color && self.unicode
    }

    fn wrap(&self, code: &str, text: &str) -> String {
        if self.color {
            format!("\x1b[{code}m{text}\x1b[0m")
        } else {
            text.to_string()
        }
    }

    pub fn green(&self, text: &str) -> String {
        self.wrap("32", text)
    }

    pub fn yellow(&self, text: &str) -> String {
        self.wrap("33", text)
    }

    pub fn red(&self, text: &str) -> String {
        self.wrap("31", text)
    }

    pub fn cyan(&self, text: &str) -> String {
        self.wrap("36", text)
    }

    pub fn dim(&self, text: &str) -> String {
        self.wrap("2", text)
    }

    pub fn bold(&self, text: &str) -> String {
        self.wrap("1", text)
    }

    fn status_line(
        &self,
        plain_prefix: &str,
        symbol: &str,
        color_code: &str,
        tag: &str,
        msg: &str,
    ) -> String {
        let prefix = if self.is_fancy() {
            format!("{} ", self.wrap(color_code, symbol))
        } else {
            plain_prefix.to_string()
        };
        match (tag.is_empty(), msg.is_empty()) {
            (true, true) => prefix.trim_end().to_string(),
            (true, false) => format!("{prefix}{msg}"),
            (false, true) => format!("{prefix}{tag}"),
            (false, false) => format!("{prefix}{tag} {msg}"),
        }
    }

    pub fn ok(&self, tag: &str, msg: &str) -> String {
        self.status_line("OK   ", "✓", "32", tag, msg)
    }

    pub fn warn(&self, tag: &str, msg: &str) -> String {
        self.status_line("WARN ", "!", "33", tag, msg)
    }

    pub fn fail(&self, tag: &str, msg: &str) -> String {
        self.status_line("FAIL ", "✗", "31", tag, msg)
    }
}

#[cfg_attr(not(test), allow(dead_code))]
pub fn human_duration(secs: u64) -> String {
    if secs < 60 {
        format!("{secs}s")
    } else {
        let mins = secs / 60;
        let rem = secs % 60;
        if rem == 0 {
            format!("{mins}m")
        } else {
            format!("{mins}m {rem}s")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_style_preserves_ascii_prefixes_without_ansi() {
        let style = Style::plain();
        assert!(!style.is_fancy());
        let ok = style.ok("podman:", "5.4.2");
        let warn = style.warn("ports:", "1024");
        let fail = style.fail("netns:", "denied");

        assert_eq!(ok, "OK   podman: 5.4.2");
        assert_eq!(warn, "WARN ports: 1024");
        assert_eq!(fail, "FAIL netns: denied");
        for line in [&ok, &warn, &fail, &style.dim("x"), &style.bold("y")] {
            assert!(
                !line.contains("\x1b["),
                "unexpected ANSI escape in {line:?}"
            );
        }
    }

    #[test]
    fn color_enabled_logic_respects_tty_no_color_and_term_dumb() {
        let empty = OsStr::new("");
        let one = OsStr::new("1");
        let dumb = OsStr::new("dumb");
        let xterm = OsStr::new("xterm-256color");

        assert!(should_enable_fancy(true, None, Some(xterm)));
        assert!(should_enable_fancy(true, Some(empty), Some(xterm)));
        assert!(should_enable_fancy(true, None, None));

        assert!(!should_enable_fancy(false, None, Some(xterm)));
        assert!(!should_enable_fancy(true, Some(one), Some(xterm)));
        assert!(!should_enable_fancy(true, None, Some(dumb)));
    }

    #[test]
    fn fancy_style_emits_unicode_and_ansi() {
        let style = Style {
            color: true,
            unicode: true,
        };
        assert!(style.is_fancy());
        assert_eq!(
            style.ok("podman:", "5.4.2"),
            "\x1b[32m✓\x1b[0m podman: 5.4.2"
        );
        assert_eq!(style.warn("ports:", "1024"), "\x1b[33m!\x1b[0m ports: 1024");
        assert_eq!(
            style.fail("netns:", "denied"),
            "\x1b[31m✗\x1b[0m netns: denied"
        );
        assert_eq!(style.bold("SERVICE"), "\x1b[1mSERVICE\x1b[0m");
        assert_eq!(style.dim("none"), "\x1b[2mnone\x1b[0m");
    }

    #[test]
    fn formats_human_duration() {
        assert_eq!(human_duration(0), "0s");
        assert_eq!(human_duration(4), "4s");
        assert_eq!(human_duration(59), "59s");
        assert_eq!(human_duration(60), "1m");
        assert_eq!(human_duration(72), "1m 12s");
        assert_eq!(human_duration(125), "2m 5s");
    }
}
