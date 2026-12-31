//! The docs and setup scripts name the current release. They must match Cargo.toml.

use std::fs;
use std::path::Path;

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
