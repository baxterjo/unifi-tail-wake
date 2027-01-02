use std::{path::Path, process::Command};

/// Checks the exact version string consumed by the gateway installer.
#[test]
fn version_matches_installer_contract() {
    let output = Command::new(env!("CARGO_BIN_EXE_tail-wake"))
        .arg("--version")
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8(output.stdout).unwrap(),
        format!("tail-wake {}\n", env!("CARGO_PKG_VERSION"))
    );
}

/// Checks that config validation exits without starting the listener.
#[test]
fn config_check_exits_after_validation() {
    let config = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/hosts.toml");
    let output = Command::new(env!("CARGO_BIN_EXE_tail-wake"))
        .arg("--config")
        .arg(config)
        .arg("--check-config")
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"configuration valid (1 hosts)\n");
}

/// Checks the numeric output used by the systemd helper.
#[test]
fn print_serve_port_matches_helper_contract() {
    let config = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/hosts.toml");
    let output = Command::new(env!("CARGO_BIN_EXE_tail-wake"))
        .arg("--config")
        .arg(config)
        .arg("--print-serve-port")
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"8443\n");
}
