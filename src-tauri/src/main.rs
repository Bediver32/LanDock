#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use tauri::Manager;
use std::io::Write;
use std::process::{Command, Stdio};

#[tauri::command]
async fn control(app: tauri::AppHandle, action: String, mut payload: Value) -> Result<Value, String> {
    if !matches!(action.as_str(), "status" | "setup" | "save" | "start" | "stop" | "password" | "autostart" | "logs" | "open_folder") {
        return Err("Неизвестная операция".into());
    }
    let engine = app.path().resolve("engine/sftpgo.exe", tauri::path::BaseDirectory::Resource).map_err(|e| e.to_string())?;
    tauri::async_runtime::spawn_blocking(move || {
        if matches!(action.as_str(), "setup" | "password") {
            let password = payload.get("password").and_then(Value::as_str).ok_or("Введите пароль")?;
            if password.chars().count() < 12 || password.as_bytes().len() > 72 {
                return Err("Пароль должен содержать от 12 символов и не более 72 байт.".into());
            }
            let hash = bcrypt::hash_with_result(password, 12).map_err(|e| e.to_string())?.format_for_version(bcrypt::Version::TwoA);
            let obj = payload.as_object_mut().ok_or("Неверные параметры")?;
            obj.remove("password");
            obj.insert("password_hash".to_owned(), Value::String(hash));
        }
        run(action, payload, engine)
    }).await.map_err(|e| e.to_string())?
}

#[cfg(target_os = "windows")]
fn run(action: String, payload: Value, engine: std::path::PathBuf) -> Result<Value, String> {
    use std::os::windows::process::CommandExt;
    // Only the compiled-in script is decoded as code. JSON is read separately as data.
    // Passing the script through stdin avoids Windows' command-line length limit.
    let bootstrap = r#"[Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false); $line = [Console]::In.ReadLine(); $global:LanDockRequest = [Console]::In.ReadToEnd(); & ([ScriptBlock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($line))))"#;
    let bytes: Vec<u8> = bootstrap.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let encoded = STANDARD.encode(bytes);
    let script = STANDARD.encode(include_str!("server.ps1").as_bytes());
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = LOCK.lock().map_err(|_| "Блокировка операции недоступна")?;
    let windir = std::env::var_os("WINDIR").ok_or("WINDIR отсутствует")?;
    let powershell = std::path::PathBuf::from(windir).join("System32").join("WindowsPowerShell").join("v1.0").join("powershell.exe");
    let mut child = Command::new(powershell)
        .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", &encoded])
        .creation_flags(0x08000000)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| e.to_string())?;
    let request = serde_json::to_vec(&json!({"action":action,"payload":payload,"engine":engine})).map_err(|e| e.to_string())?;
    {
        let mut input = child.stdin.take().ok_or("stdin недоступен")?;
        input.write_all(script.as_bytes()).map_err(|e| e.to_string())?;
        input.write_all(b"\n").map_err(|e| e.to_string())?;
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
fn run(_: String, _: Value, _: std::path::PathBuf) -> Result<Value, String> {
    Err("LanDock поддерживает только Windows 10/11.".into())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![control])
        .run(tauri::generate_context!())
        .expect("LanDock failed to start");
}
