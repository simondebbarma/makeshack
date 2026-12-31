//! The docs and setup scripts name the current release, and CHANGELOG.md describes it.
//! They must match Cargo.toml.

use std::fs;
use std::path::Path;
use std::process::Command;

/// Text right before a version, and the files it appears in with how often.
const PINS: &[(&str, &[(&str, usize)])] = &[
    (
        "download/v",
        &[("README.md", 2), ("scripts/setup-host.sh", 2)],
    ),
    (
        "makeshack/v",
        &[("README.md", 1), ("docs/getting-started.md", 1)],
    ),
    (
        "MAKESHACK_VERSION=v",
        &[
            ("README.md", 1),
            ("docs/getting-started.md", 1),
            ("scripts/setup-host.sh", 1),
            ("scripts/setup-backup.sh", 1),
        ],
    ),
];

#[test]
fn release_pins_match_the_cli_version() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut wrong = Vec::new();
    for (prefix, files) in PINS {
        for (file, expected_count) in *files {
            let text = fs::read_to_string(root.join(file)).unwrap();
            let mut count = 0;
            for (index, line) in text.lines().enumerate() {
                for rest in line.split(prefix).skip(1) {
                    let version: String = rest
                        .chars()
                        .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-'))
                        .collect();
                    count += 1;
                    if version != env!("CARGO_PKG_VERSION") {
                        wrong.push(format!("{file}:{}: {prefix}{version}", index + 1));
                    }
                }
            }
            // A reworded line must not make this test pass without checking anything
            assert_eq!(count, *expected_count, "'{prefix}' in {file}");
        }
    }
    assert!(
        wrong.is_empty(),
        "expected version {}:\n{}",
        env!("CARGO_PKG_VERSION"),
        wrong.join("\n")
    );
}

#[test]
fn release_notes_say_what_changed() {
    let notes = |tag: &str| {
        Command::new("bash")
            .args([".github/release-notes.sh", tag, "owner/repo"])
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .output()
            .unwrap()
    };

    let tag = concat!("v", env!("CARGO_PKG_VERSION"));
    let output = notes(tag);
    let text = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success(),
        "add a '## {tag}' section to CHANGELOG.md: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    // Only this version's changes, before the commands
    let (changes, commands) = text.split_once("\n---\n").unwrap();
    assert!(!changes.trim().is_empty());
    assert!(!changes.lines().any(|line| line.starts_with("## ")));
    assert!(commands.contains(&format!("MAKESHACK_VERSION={tag} bash install.sh")));

    let missing = notes("v999.0.0");
    assert!(!missing.status.success(), "a version without changes");
    assert!(missing.stdout.is_empty());
}
