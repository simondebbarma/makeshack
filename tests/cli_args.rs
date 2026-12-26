use std::process::Command;

#[test]
fn subcommands_support_help_flags_and_check_rejects_bogus_args() {
    let bin = env!("CARGO_BIN_EXE_makeshack");

    for flag in ["--help", "-h"] {
        let top = Command::new(bin).arg(flag).output().unwrap();
        assert_eq!(top.status.code(), Some(0), "top-level {flag} should exit 0");
        let top_out = String::from_utf8_lossy(&top.stdout);
        assert!(top_out.contains("usage: makeshack <command> [options]"));
    }

    for (cmd, expected) in [
        ("check", "usage: makeshack check"),
        ("init", "usage: makeshack init"),
        ("status", "usage: makeshack status"),
        ("apply", "usage: makeshack apply"),
        ("eject", "usage: makeshack eject"),
        ("backup", "usage: makeshack backup"),
    ] {
        for flag in ["--help", "-h"] {
            let out = Command::new(bin).args([cmd, flag]).output().unwrap();
            assert_eq!(out.status.code(), Some(0), "{cmd} {flag} should exit 0");
            let stdout = String::from_utf8_lossy(&out.stdout);
            assert!(
                stdout.contains(expected),
                "{cmd} {flag} stdout missing '{expected}': {stdout}"
            );
        }
    }

    let bogus = Command::new(bin)
        .args(["check", "--bogus"])
        .output()
        .unwrap();
    assert_eq!(bogus.status.code(), Some(2));
    let bogus_err = String::from_utf8_lossy(&bogus.stderr);
    assert!(bogus_err.contains("unknown check flag: --bogus"));

    let pos = Command::new(bin).args(["check", "extra"]).output().unwrap();
    assert_eq!(pos.status.code(), Some(2));
    let pos_err = String::from_utf8_lossy(&pos.stderr);
    assert!(pos_err.contains("unexpected positional argument 'extra'"));
}
