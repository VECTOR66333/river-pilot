#![cfg(unix)]
//! Bare `river-pilot-daemon phones enable` and `river-pilot-daemon phones disable` on a
//! fresh install (`RIVER_PILOT_HOME` with neither `phones.toml` nor
//! `connections.toml`).
#![allow(
    clippy::disallowed_methods,
    reason = "tests start the programs they test directly"
)]

mod common;

use std::process::Command;
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use common::run;
use river_pilot_daemon::{Dirs, control};

const WAIT: Duration = Duration::from_secs(30);

fn cli(args: &[&str]) -> Result<std::process::Output> {
    Command::new(env!("CARGO_BIN_EXE_river-pilot-daemon"))
        .args(args)
        .output()
        .with_context(|| format!("running river-pilot-daemon {}", args.join(" ")))
}

fn ok(args: &[&str]) -> Result<String> {
    let output = cli(args)?;
    ensure!(
        output.status.success(),
        "river-pilot-daemon {} failed ({}): {}",
        args.join(" "),
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    Ok(String::from_utf8(output.stdout)?)
}

fn status() -> Result<serde_json::Value> {
    Ok(serde_json::from_str(&ok(&["phones", "--json"])?)?)
}

#[tokio::test(flavor = "multi_thread")]
async fn bare_phones_enable_and_disable_on_a_fresh_install_never_wedge_phones_toml() -> Result<()> {
    let home = tempfile::Builder::new().tempdir_in("/tmp")?;
    let config_dir = home.path().join("config");
    fs_err::create_dir_all(&config_dir)?;
    let runtime = home.path().join("run");
    fs_err::create_dir_all(&runtime)?;
    let workspace = home.path().join("workspace");
    fs_err::create_dir_all(&workspace)?;
    // SAFETY: this is the only test in this binary and nothing has read the
    // environment yet; neither the daemon nor the commands it starts may
    // touch the user's directories.
    unsafe {
        common::seal(home.path());
        std::env::set_var("HOME", home.path());
        std::env::set_var("RIVER_PILOT_CONFIG_DIR", &config_dir);
        std::env::set_var("RIVER_PILOT_DATA_DIR", home.path().join("data"));
        std::env::set_var("XDG_STATE_HOME", home.path().join("state"));
        std::env::set_var("XDG_RUNTIME_DIR", &runtime);
    }
    let dirs = Dirs::from_env()?;
    common::assert_isolated(&dirs, home.path());
    fs_err::create_dir_all(&dirs.root)?;
    fs_err::write(
        &dirs.config,
        format!(
            "keepAwake = false\ndefaultWorkspace = {:?}\n",
            workspace.display()
        ),
    )?;
    let daemon = {
        let dirs = dirs.clone();
        tokio::spawn(async move { run(&dirs).await })
    };
    let deadline = tokio::time::Instant::now() + WAIT;
    while control::call(&dirs.socket, "status").is_err() {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "the daemon did not start"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let phones_file = dirs.config.with_file_name("phones.toml");
    let connections_file = dirs.config.with_file_name("connections.toml");

    tokio::task::spawn_blocking(move || -> Result<()> {
        let initial = status()?;
        ensure!(
            !connections_file.exists(),
            "fresh install must not create connections.toml on status"
        );
        ensure!(
            initial["connections"]["phones"] == false,
            "fresh status must report effective phones=false so older CLIs' `phones disable` persists explicit false: {initial}"
        );
        ensure!(initial["moving"].is_null(), "fresh: {initial}");

        // 1. Bare `phones disable` on a fresh install persists explicit
        //    `phones = false` in connections.toml (so a linked peer cannot
        //    auto-enable phones on demand) and never creates phones.toml.
        let disabled = ok(&["phones", "disable"])?;
        ensure!(
            disabled.contains("no longer connect"),
            "disable printed {disabled}"
        );
        ensure!(
            !phones_file.exists(),
            "disable on a fresh install created phones.toml"
        );
        ensure!(
            connections_file.exists(),
            "disable on a fresh install must persist explicit phones = false in connections.toml"
        );
        let disabled_connections = fs_err::read_to_string(&connections_file)?;
        ensure!(
            disabled_connections.contains("phones = false"),
            "fresh disable must write phones = false: {disabled_connections}"
        );
        let loaded_disabled = river_pilot_core::config::load(&dirs.config)?;
        ensure!(
            loaded_disabled.connections.as_ref().and_then(|c| c.phones) == Some(false),
            "fresh disable must load back as explicit Some(false): {:?}",
            loaded_disabled.connections
        );
        let after_disable = status()?;
        ensure!(
            after_disable["moving"].is_null(),
            "fresh install wedged into moving after disable: {after_disable}"
        );
        ensure!(
            after_disable["connections"]["phones"] == false
                && after_disable["endpoint"]["state"] == "off",
            "fresh disable status: {after_disable}"
        );

        // 1b. After `phones disable` on a fresh install, a linked personal peer
        //     requesting `PhonePairOffer` over the daemon's real link socket is
        //     refused and never re-enables phones.
        {
            use river_pilot_core::link::wire::{
                CallId, ClientId, ControlMsg, Hello, LINK_LEVEL, Line, Outcome, PROTOCOL, Role,
                encode,
            };
            use river_pilot_core::session::Request;
            use std::io::{BufRead, BufReader, Write};
            use std::os::unix::net::UnixStream;

            // Exact NIST P-256 generator point G (FIPS 186-4 §D.1.2.3), base64url no-pad.
            let g_bytes: [u8; 65] = [
                0x04, 0x6b, 0x17, 0xd1, 0xf2, 0xe1, 0x2c, 0x42, 0x47, 0xf8, 0xbc, 0xe6, 0xe5, 0x63,
                0xa4, 0x40, 0xf2, 0x77, 0x03, 0x7d, 0x81, 0x2d, 0xeb, 0x33, 0xa0, 0xf4, 0xa1, 0x39,
                0x45, 0xd8, 0x98, 0xc2, 0x96, 0x4f, 0xe3, 0x42, 0xe2, 0xfe, 0x1a, 0x7f, 0x9b, 0x8e,
                0xe7, 0xeb, 0x4a, 0x7c, 0x0f, 0x9e, 0x16, 0x2b, 0xce, 0x33, 0x57, 0x6b, 0x31, 0x5e,
                0xce, 0xcb, 0xb6, 0x40, 0x68, 0x37, 0xbf, 0x51, 0xf5,
            ];
            let g_b64 =
                base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, g_bytes);

            let mut stream = UnixStream::connect(&dirs.socket)?;
            stream.set_read_timeout(Some(WAIT))?;
            stream.set_write_timeout(Some(WAIT))?;
            let hello = Hello {
                role: Role::Control,
                client: ClientId::fresh(),
                protocol: PROTOCOL,
                host: "linked-hub-host".into(),
                name: "Laptop".into(),
                version: "test".into(),
                instance: "linked-hub-inst".into(),
                capabilities: river_pilot_core::peers::dial_capabilities(),
                link_level: LINK_LEVEL,
                shared: false,
                os: None,
                home: None,
            };
            writeln!(stream, "{}", encode(&Line::<ControlMsg>::Hello(hello)))?;
            let mut reader = BufReader::new(stream.try_clone()?);
            let mut line = String::new();
            reader.read_line(&mut line)?;
            let reply_hello: Line<ControlMsg> = serde_json::from_str(&line)?;
            ensure!(
                matches!(reply_hello, Line::Hello(_)),
                "expected peer hello reply, got {line}"
            );

            let call = Line::Msg(ControlMsg::Call {
                id: CallId(1),
                request: Request::PhonePairOffer { public_key: g_b64 },
                replay: false,
            });
            writeln!(stream, "{}", encode(&call))?;
            let outcome = loop {
                line.clear();
                let n = reader.read_line(&mut line)?;
                ensure!(n > 0, "daemon closed control link before replying");
                if let Ok(Line::Msg(ControlMsg::Reply {
                    id: CallId(1),
                    outcome,
                })) = serde_json::from_str::<Line<ControlMsg>>(&line)
                {
                    break outcome;
                }
            };
            match outcome {
                Outcome::Refused(error) => ensure!(
                    error.contains("Allow phones to connect"),
                    "expected explicit-disable refusal after fresh `phones disable`, got: {error}"
                ),
                Outcome::Ok(value) => {
                    anyhow::bail!(
                        "PhonePairOffer must be refused after fresh `phones disable`, got {value}"
                    )
                }
            }
            let still_off = status()?;
            ensure!(
                still_off["endpoint"]["state"] == "off"
                    && still_off["connections"]["phones"] == false,
                "refused PhonePairOffer must keep phones off: {still_off}"
            );
            let still_disk = fs_err::read_to_string(&connections_file)?;
            ensure!(
                still_disk.contains("phones = false"),
                "connections.toml must stay phones = false: {still_disk}"
            );
        }

        // 2. Bare `phones enable` on a fresh install writes connections.toml
        //    directly and never touches phones.toml.
        let enabled = ok(&["phones", "enable"])?;
        ensure!(
            enabled.contains("Phones may connect over Iroh"),
            "bare enable printed {enabled}"
        );
        ensure!(
            !phones_file.exists(),
            "bare enable on a fresh install created phones.toml"
        );
        let connections = fs_err::read_to_string(&connections_file)?;
        ensure!(
            connections.contains("phones = true"),
            "connections.toml holds {connections}"
        );
        let after_enable = status()?;
        ensure!(
            after_enable["moving"].is_null(),
            "fresh install should not be moving: {after_enable}"
        );
        ensure!(
            after_enable["connections"]["phones"] == true,
            "connections.phones not true: {after_enable}"
        );

        // 3. Disabling after enabling turns connections.toml off cleanly.
        let disabled = ok(&["phones", "disable"])?;
        ensure!(disabled.contains("no longer connect"), "{disabled}");
        let connections = fs_err::read_to_string(&connections_file)?;
        ensure!(
            connections.contains("phones = false"),
            "connections.toml after disable holds {connections}"
        );
        ensure!(
            !phones_file.exists(),
            "disable after enable created phones.toml"
        );
        Ok(())
    })
    .await??;

    daemon.abort();
    Ok(())
}
