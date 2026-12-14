#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};

#[tauri::command]
async fn control(action: String, payload: Value) -> Result<Value, String> {
    if !matches!(action.as_str(), "status" | "setup" | "save" | "start" | "stop" | "password" | "autostart" | "logs" | "open_folder") {
        return Err("Неизвестная операция".into());
    }
    tauri::async_runtime::spawn_blocking(move || run(action, payload)).await.map_err(|e| e.to_string())?
}

#[cfg(target_os = "windows")]
fn run(action: String, payload: Value) -> Result<Value, String> {
    use std::os::windows::process::CommandExt;
    // The script is fixed at build time; untrusted fields travel only as JSON on stdin.
    let script = include_str!("server.ps1").lines().map(str::trim).filter(|line| !line.starts_with('#')).collect::<Vec<_>>().join("\n");
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let encoded = STANDARD.encode(bytes);
    if encoded.len() > 31500 { return Err("Служебный скрипт превышает лимит Windows.".into()); }
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = LOCK.lock().map_err(|_| "Блокировка операции недоступна")?;
    let windir = std::env::var_os("WINDIR").ok_or("WINDIR отсутствует")?;
    let powershell = std::path::PathBuf::from(windir).join("System32").join("WindowsPowerShell").join("v1.0").join("powershell.exe");
    let mut child = Command::new(powershell)
        .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", &encoded])
        .creation_flags(0x08000000)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| e.to_string())?;
    let request = serde_json::to_vec(&json!({"action":action,"payload":payload})).map_err(|e| e.to_string())?;
    {
        let mut input = child.stdin.take().ok_or("stdin недоступен")?;
        input.write_all(&request).map_err(|e| e.to_string())?;
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    let stdout = String::from_utf8_lossy(&out.stdout);
    let answer: Value = serde_json::from_str(stdout.trim()).map_err(|_| {
        format!("Windows PowerShell не вернул JSON. {}", String::from_utf8_lossy(&out.stderr).chars().take(1200).collect::<String>())
    })?;
    if answer.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(answer.get("data").cloned().unwrap_or(Value::Null))
    } else {
        Err(answer.get("error").and_then(Value::as_str).unwrap_or("Ошибка Windows").to_owned())
    }
}

#[cfg(not(target_os = "windows"))]
fn run(_: String, _: Value) -> Result<Value, String> {
    Err("LanDock поддерживает только Windows 10/11.".into())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![control])
        .run(tauri::generate_context!())
        .expect("LanDock failed to start");
}
