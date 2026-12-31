use rust_fuego_wallet::embedded;
use std::time::Duration;

#[test]
fn the_library_logs_warnings_only_unless_told_otherwise() {
    std::env::remove_var("RUST_LOG");
    let dir = tempfile::tempdir().unwrap();
    let config = serde_json::json!({
        "data_dir": dir.path(), "mode": "remote",
        "remote_host": "127.0.0.1", "remote_port": 1,
    });
    assert_eq!(embedded::start(&config.to_string())["ok"], true);
    assert_eq!(log::max_level(), log::LevelFilter::Warn);
    embedded::stop(Duration::from_secs(1));
}
