const vm=require('node:vm'), fs=require('node:fs'), assert=require('node:assert/strict');
process.chdir(require('node:path').join(__dirname,'..'));
class El{
 constructor(id=''){this.id=id;this.value='';this.checked=false;this.hidden=false;this.disabled=false;this.textContent='';this.children=[];this.dataset={};this.listeners={};this.classList={toggle(){}};}
 get options(){return this.children}
 append(...els){for(const e of els)this.children.push(e);if(!this.value&&els[0]?.value)this.value=els[0].value;}
 replaceChildren(){this.children=[];this.value='';}
 addEventListener(type,fn){this.listeners[type]=fn;}
 async fire(type='click'){return this.listeners[type]?.({preventDefault(){}});}
}
(async()=>{
const html=fs.readFileSync('ui/index.html','utf8');const nodes=Object.fromEntries([...html.matchAll(/id="([^"]+)"/g)].map(m=>[m[1],new El(m[1])]));
const pages=['dashboard','settings','logs','help'].map(id=>nodes[id]);
const nav=pages.map(p=>{const n=new El();n.dataset.page=p.id;return n});
nodes.port.value='2222';nodes.mode.value='write';
const document={getElementById:id=>nodes[id],querySelectorAll:q=>q==='.page'?pages:nav,createElement:()=>new El(),createTextNode:t=>t,documentElement:new El()};
const state={admin:true,installed:false,managed:false,configured:false,running:false,auto:false,settings:null,addresses:[{ip:'192.168.1.100',name:'Ethernet'}],account:'landock_sftp',folder:'test'};
const calls=[];
const context={document,console,localStorage:{getItem:()=>null,setItem(){}},navigator:{clipboard:{writeText:async()=>{}}},window:{__TAURI__:{core:{invoke:async(_,req)=>{
 const {action,payload}=req;calls.push(action);
 if(action==='setup'){assert(payload.password.length>=12);Object.assign(state,{installed:true,managed:true,configured:true,settings:{ip:payload.ip,port:payload.port,mode:payload.mode}});}
 if(action==='start')state.running=true;if(action==='stop')state.running=false;if(action==='save')Object.assign(state.settings,payload);if(action==='autostart')state.auto=payload.enabled;
 if(action==='logs')return [{time:'2026-12-14',message:'mock'}];
 return structuredClone(state);
}}}}};
vm.runInNewContext(fs.readFileSync('ui/app.js','utf8'),context);
await new Promise(r=>setImmediate(r));
assert.equal(nodes['server-state'].textContent,'Требуется настройка');assert(nodes.start.disabled);
nodes['initial-password'].value='mock-password-123!';nodes.consent.checked=true;
await nodes['config-form'].fire('submit');
assert(nodes.notice.textContent.startsWith('Настройки сохранены.'));assert(nodes.start.disabled);
state.admin=false;await nodes.refresh.fire();assert(!nodes.start.disabled);
await nodes.start.fire();assert.equal(nodes['server-state'].textContent,'Сервер запущен');assert.equal(nodes.uri.textContent,'sftp://192.168.1.100:2222');
await nodes.stop.fire();assert.equal(nodes['server-state'].textContent,'Сервер остановлен');
state.admin=true;await nodes.refresh.fire();nodes.mode.value='read';await nodes['config-form'].fire('submit');assert.equal(nodes.access.textContent,'Только чтение');
await nodes['load-logs'].fire();assert.equal(nodes['log-list'].children.length,1);
await nodes.theme.fire();assert.equal(document.documentElement.dataset.theme,'dark');
assert.deepEqual(calls,['status','setup','status','start','stop','status','save','logs']);console.log('UI JavaScript mock test passed.');
})().catch(e=>{console.error(e);process.exit(1)});
