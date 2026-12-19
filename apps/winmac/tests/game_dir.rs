use std::fs;
use std::process::Command;

#[test]
fn configured_game_directory() {
    let root = std::env::temp_dir().join(format!("winmac game dir {}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let config = root.join("winmac.toml");
    let mut cli = Command::new(env!("CARGO_BIN_EXE_winmac"));
    cli.current_dir(&root)
        .env("WINMAC_CONFIG", &config)
        .env_remove("WINMAC_GAME_DIR")
        .env("WINMAC_CACHE_DIR", root.join("cache"))
        .env("WINMAC_DATA_DIR", root.join("data"))
        .env_remove("WINMAC_TEST_TITLES")
        .arg("config");

    fs::write(root.join("mock.exe"), b"mock").unwrap();
    for (path, reason) in [
        #[cfg(unix)] // On Windows this could name a real directory.
        (r"D:\winmac-data\game", "example"),
        ("missing game", "does not exist"),
        ("mock.exe", "not a directory"),
    ] {
        fs::write(&config, format!("[paths]\ngame_dir = '{path}'")).unwrap();
        let output = cli.output().unwrap();
        let error = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "{output:?}");
        for expected in ["game_dir", path, reason, "WINMAC_GAME_DIR"] {
            assert!(error.contains(expected), "{error}");
        }
    }

    // An environment override wins over the file, including on a linked volume.
    let game = root.join("External Disk");
    fs::create_dir(&game).unwrap();
    #[cfg(unix)]
    let game = {
        let link = root.join("linked game");
        std::os::unix::fs::symlink(game, &link).unwrap();
        link
    };
    let output = cli.env("WINMAC_GAME_DIR", game).output().unwrap();
    fs::remove_dir_all(root).unwrap();
    assert!(output.status.success(), "{output:?}");
}

#[test]
fn explicit_exe_takes_precedence_over_stale_game_dir() {
    let root = std::env::temp_dir().join(format!("winmac explicit exe {}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let exe = root.join("mock.exe");
    fs::write(&exe, b"mock").unwrap();
    fs::write(root.join("winmac.toml"), "[paths]\ngame_dir = 'stale'").unwrap();
    // No --execute. Stop at the platform check or the invalid mock image.
    let output = Command::new(env!("CARGO_BIN_EXE_winmac"))
        .current_dir(&root)
        .env_remove("WINMAC_CONFIG")
        .env_remove("WINMAC_GAME_DIR")
        .arg("run")
        .arg(&exe)
        .output()
        .unwrap();
    fs::remove_dir_all(&root).unwrap();
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(
        error.contains("warning: game_dir") && error.contains("stale"),
        "{error}"
    );
    assert!(error.contains(&exe.display().to_string()), "{error}");
    #[cfg(not(windows))]
    assert!(error.contains("running titles requires Windows"), "{error}");
}
