//! rex-view SESSION_ID BLOCK_ID [OWN_SESSION_ID]: the pane, shown a second time in the terminal this runs in. The pane itself stays where it
//! is. Everything typed goes to it, except Ctrl+Q, which closes this view, and with
//! OWN_SESSION_ID the whole floating window it is in: see close_window.
//!
//! Made from rex-attach 0.3.0 by Varant Arabian (MIT, see LICENSE.rex-attach): one given pane, no menus, no network, and the
//! focus of the pane's own tab is left alone.

mod control;
mod data;
mod filter;
mod server;
mod tty;

use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

use control::Control;
use server::Server;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (session, block, own) = match args.as_slice() {
        [session, block] => (session, block, None),
        [session, block, own] => (session, block, Some(own.as_str())),
        _ => {
            eprintln!("usage: rex-view SESSION_ID BLOCK_ID [OWN_SESSION_ID]\n\nCtrl+Q closes the view; the pane goes on.");
            std::process::exit(2);
        }
    };
    let result = run(session, block, own).await;
    tty::restore();
    if let Err(error) = result {
        eprintln!("rex-view: {error:#}");
        std::process::exit(1);
    }
}

async fn run(session: &str, block: &str, own: Option<&str>) -> Result<()> {
    if std::env::var("REX_BLOCK").is_ok_and(|b| b == block) {
        return Err(anyhow!("a pane cannot show itself"));
    }
    let server = Server::resolve()?;
    let ctl = Control::connect(&server).await?;
    ctl.call("session.attach", json!({"session_id": session})).await?;

    let _raw = tty::RawMode::enter()?;
    let (keys_tx, mut keys) = mpsc::channel::<Vec<u8>>(64);
    tty::spawn_stdin(keys_tx);
    let mut winch = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::window_change())?;

    claim_and_resize(&ctl, session, block).await?;
    let mut stream = tokio::spawn(data::stream(ctl.clone(), server.clone(), session.to_owned(), block.to_owned()));
    let mut typed = Utf8Buffer::default();
    let mut last = Instant::now();
    loop {
        tokio::select! {
            ended = &mut stream => return ended.map_err(|e| anyhow!("stream task: {e}"))?,
            _ = winch.recv() => claim_and_resize(&ctl, session, block).await?,
            bytes = keys.recv() => {
                let Some(bytes) = bytes else { return Ok(()) };
                let mut send = Vec::new();
                let mut close = false;
                for key in filter::split(&bytes) {
                    if filter::is_close(key) {
                        close = true;
                        break;
                    }
                    if !filter::is_answer(key) {
                        send.extend_from_slice(key);
                    }
                }
                // The app may have taken the size while you looked at the pane's own tab: typing here takes it back.
                if !send.is_empty() && last.elapsed() > Duration::from_secs(1) {
                    claim_and_resize(&ctl, session, block).await?;
                }
                last = Instant::now();
                if let Some(text) = typed.push(&send) {
                    ctl.call(
                        "com.superlogical.terminal.write",
                        json!({"session_id": session, "block_id": block, "args": {"data": text}}),
                    ).await?;
                }
                if close {
                    if let (Some(own), Ok(me)) = (own, std::env::var("REX_BLOCK")) {
                        // Whatever goes wrong there, the view itself closes.
                        let _ = tokio::time::timeout(Duration::from_secs(2), close_window(&ctl, own, &me)).await;
                    }
                    return Ok(());
                }
            }
        }
    }
}

/// Closes the floating window this view is in, with the shells opened beside it. A pane that still runs something stays, and
/// the window with it; so does one that cannot be asked.
async fn close_window(ctl: &Control, session: &str, me: &str) -> Result<()> {
    ctl.call("session.attach", json!({"session_id": session})).await?;
    let view = ctl.call("session.view", json!({"session_id": session})).await?;
    let Some((layer, beside)) = beside(&view, me) else { return Ok(()) };
    let mut idle = Vec::new();
    for block in &beside {
        let asked = ctl.call("com.superlogical.terminal.process", json!({"session_id": session, "block_id": block})).await;
        if asked.is_ok_and(|p| at_prompt(&p)) {
            idle.push(block);
        }
    }
    if idle.len() == beside.len() {
        ctl.call("session.close_layer", json!({"session_id": session, "layer_id": layer})).await?;
        return Ok(());
    }
    for block in idle {
        ctl.call("block.close", json!({"session_id": session, "block_id": block})).await?;
    }
    Ok(())
}

/// The floating layer that holds this pane, and the other panes in it.
fn beside(view: &Value, me: &str) -> Option<(String, Vec<String>)> {
    let layers = view["windows"].as_array()?.iter().filter_map(|w| w["layers"].as_array()).flatten();
    for layer in layers.filter(|l| l["kind"] != "tiled") {
        let ids: Vec<&str> = layer["blocks"].as_array()?.iter().filter_map(|b| b["block_id"].as_str()).collect();
        if ids.contains(&me) {
            let others = ids.into_iter().filter(|id| *id != me).map(str::to_owned).collect();
            return Some((layer["layer_id"].as_str()?.to_owned(), others));
        }
    }
    None
}

/// The shell itself is in the foreground, so no command is running.
fn at_prompt(process: &Value) -> bool {
    let pid = |of: &str| process[of]["pid"].as_i64();
    pid("child").is_some() && pid("child") == pid("foreground")
}

/// The pane takes the size of this terminal while it is shown here. When this program ends, the size goes back to the next
/// client in line, which is the app.
async fn claim_and_resize(ctl: &Control, session: &str, block: &str) -> Result<()> {
    let (columns, rows) = tty::size();
    ctl.call("session.own_block", json!({"session_id": session, "block_ids": [block], "mode": "take"})).await?;
    ctl.call("com.superlogical.terminal.resize", json!({"session_id": session, "block_id": block, "args": {"columns": columns, "rows": rows}})).await?;
    Ok(())
}

/// Holds back an incomplete UTF-8 sequence until the rest of it is read.
#[derive(Default)]
struct Utf8Buffer(Vec<u8>);

impl Utf8Buffer {
    fn push(&mut self, bytes: &[u8]) -> Option<String> {
        self.0.extend_from_slice(bytes);
        let valid = match std::str::from_utf8(&self.0) {
            Ok(_) => self.0.len(),
            Err(e) if e.error_len().is_none() => e.valid_up_to(),
            Err(_) => {
                let text = String::from_utf8_lossy(&self.0).into_owned();
                self.0.clear();
                return Some(text);
            }
        };
        if valid == 0 {
            return None;
        }
        let rest = self.0.split_off(valid);
        let text = String::from_utf8(std::mem::replace(&mut self.0, rest)).ok()?;
        Some(text)
    }
}
