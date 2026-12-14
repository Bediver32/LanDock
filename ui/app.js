"use strict";
const $ = id => document.getElementById(id);
const call = (action, payload = {}) => window.__TAURI__.core.invoke("control", {action, payload});
let state = null, busy = false;
const titles = {dashboard:"Обзор сервера",settings:"Настройки сервера",logs:"Журнал событий",help:"Подключение устройств"};
function page(name) {
  document.querySelectorAll(".page").forEach(p => p.hidden = p.id !== name);
  document.querySelectorAll(".nav").forEach(n => n.classList.toggle("active", n.dataset.page === name));
  $("heading").textContent = titles[name];
}
function notice(message, error = false) {
  $("notice").hidden = !message;
  $("notice").textContent = message || "";
  $("notice").classList.toggle("error", error);
}
function render() {
  if (!state) return;
  const s=state.settings;
  $("server-state").textContent = state.running ? (state.managed ? "Сервер запущен" : "Сторонний сервер запущен") : state.configured ? "Сервер остановлен" : "Требуется настройка";
  $("server-note").textContent = !state.admin ? "Запусти LanDock от имени администратора." : !state.managed && state.installed ? "Обнаружен сторонний OpenSSH. LanDock не будет менять его настройки." : state.running ? "Служба Windows работает. Проверь подключение по SFTP." : "Настрой сервер перед подключением устройств.";
  $("ip-display").textContent = s?.ip || "—";
  $("port-display").textContent = s?.port || "—";
  $("uri").textContent = s ? `sftp://${s.ip}:${s.port}` : "—";
  $("folder").textContent = state.folder || "—";
  $("account").textContent = state.account || "—";
  $("ssh-version").textContent = state.serverVersion || "—";
  $("fingerprint").textContent = state.fingerprint || "—";
  $("access").textContent = s ? (s.mode === "read" ? "Только чтение" : "Чтение и запись") : "—";
  const prev = $("ip").value;
  $("ip").replaceChildren();
  for (const a of state.addresses || []) {
    const opt = document.createElement("option");
    opt.value = a.ip; opt.textContent = `${a.name} · ${a.ip}`;
    $("ip").append(opt);
  }
  if (!$("ip").options.length) { const opt=document.createElement("option"); opt.value=""; opt.textContent="Нет частной сети"; $("ip").append(opt); }
  if ([...$("ip").options].some(o=>o.value===s?.ip)) $("ip").value=s.ip;
  else if ([...$("ip").options].some(o=>o.value===prev)) $("ip").value=prev;
  if(s) { $("port").value=s.port; $("mode").value=s.mode; }
  $("setup-fields").hidden=state.configured;
  $("initial-password").required=!state.configured;
  $("consent").required=!state.configured;
  $("save").textContent=state.configured?"Сохранить настройки":"Настроить сервер";
  $("auto").checked=state.auto;
  updateDisabled();
}
function updateDisabled(){
  const ready=!!state?.configured && !!state?.managed;
  const admin=!!state?.admin;
  $("refresh").disabled=busy;
  $("start").disabled=busy||!admin||!ready||state.running;
  $("stop").disabled=busy||!admin||!ready||!state.running;
  $("save").disabled=busy||!admin||(!state?.managed&&!!state?.installed)||!!state?.running||!$("ip").value;
  $("open").disabled=busy||!admin||!ready;
  $("copy").disabled=busy||!ready;
  $("password-button").disabled=busy||!admin||!ready;
  $("auto").disabled=busy||!admin||!ready;
  $("load-logs").disabled=busy||!admin||!ready;
}
async function operation(action,payload={},success=""){
  if(busy)return;
  busy=true;updateDisabled();notice(action==="setup"?"Устанавливаем и настраиваем OpenSSH. Это может занять несколько минут…":"Выполняется операция…");
  try{
    const result=await call(action,payload);
    if(action==="logs"){
      $("log-list").replaceChildren();
      if(!result?.length)$("log-list").textContent="Записей пока нет.";
      for(const item of result||[]){const entry=document.createElement("div");entry.className="event";const time=document.createElement("strong");time.textContent=item.time;entry.append(time,document.createTextNode(item.message||""));$("log-list").append(entry);}
    }else if(action!=="open_folder"){state=result;render();}
    notice(success);
  }catch(e){notice(String(e),true);}
  finally{busy=false;updateDisabled();}
}
document.querySelectorAll(".nav").forEach(n=>n.addEventListener("click",()=>page(n.dataset.page)));
$("refresh").addEventListener("click",()=>operation("status"));
$("start").addEventListener("click",()=>operation("start",{},"Служба запущена. Проверь соединение с другого устройства."));
$("stop").addEventListener("click",()=>operation("stop",{},"Сервер остановлен."));
$("copy").addEventListener("click",async()=>{try{await navigator.clipboard.writeText($("uri").textContent);notice("Адрес скопирован.");}catch{notice("Не удалось скопировать. Выдели адрес вручную.",true);}});
$("open").addEventListener("click",()=>operation("open_folder"));
$("ip").addEventListener("change",updateDisabled);
$("config-form").addEventListener("submit",async e=>{e.preventDefault();if(!state)return;const payload={ip:$("ip").value,port:Number($("port").value),mode:$("mode").value};const action=state.configured?"save":"setup";if(action==="setup"){if(!$("consent").checked)return;payload.password=$("initial-password").value;$("initial-password").value="";$("consent").checked=false;}await operation(action,payload,"Настройки сохранены.");});
$("password-form").addEventListener("submit",async e=>{e.preventDefault();const password=$("new-password").value;$("new-password").value="";await operation("password",{password},"Пароль изменен.");});
$("auto").addEventListener("change",()=>operation("autostart",{enabled:$("auto").checked},"Настройка автозапуска сохранена."));
$("load-logs").addEventListener("click",()=>operation("logs"));
$("theme").addEventListener("click",()=>{const t=document.documentElement.dataset.theme==="dark"?"light":"dark";document.documentElement.dataset.theme=t;try{localStorage.setItem("theme",t);}catch{}});
try{document.documentElement.dataset.theme=localStorage.getItem("theme")||"light";}catch{}
updateDisabled();
if(window.__TAURI__?.core)operation("status");else notice("Предпросмотр интерфейса. Для управления сервером запусти Windows-приложение LanDock.",true);
