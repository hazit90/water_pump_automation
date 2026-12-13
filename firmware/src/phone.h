#pragma once
// Self-contained, usable in a browser on a phone with no internet.
static const char phonePage[] = R"html(<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Water Pump</title>
<style>
:root{color-scheme:light dark;font:17px system-ui;background:#eef5fb;color:#152738}
body{margin:0;min-height:100svh;display:grid;place-items:center}
main{width:min(86%,360px);text-align:center}h1{font-size:1.2rem}
output{display:grid;place-items:center;margin:2rem auto;width:190px;height:190px;border:6px solid #55a9fa;border-radius:50%;font:600 2.8rem system-ui;font-variant-numeric:tabular-nums}
button{font:600 1.12rem system-ui;border:0;background:#0065ce;color:white;border-radius:4rem;padding:1rem;width:100%}
button.stop{background:#c62e29}button:disabled{opacity:.5}p{min-height:3rem}small{display:block;margin:1.2rem auto}
@media(prefers-color-scheme:dark){:root{background:#101a24;color:#edf5ff}}
</style>
<main><h1>Water Pump</h1><output>–</output><p role="status">Connecting…</p>
<button disabled>Start filling</button><small>Direct Wi-Fi</small></main>
<script>
const button=document.querySelector('button'), dial=document.querySelector('output'), note=document.querySelector('p');
let state, seen=0, busy=false, cooldown=0, uncertain=false, pendingUntil=0, target=null;
function clock(s){return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')}
async function update(action=''){
 if(busy)return;
 busy=true;
 const abort=new AbortController(), timer=setTimeout(()=>abort.abort(),2600);
 if(action){button.disabled=true;uncertain=true;pendingUntil=Date.now()+7000;target=!state.running}
 try{
  const response=await fetch(action||'/status',{method:action?'POST':'GET',cache:'no-store',headers:{'X-Pump':'direct'},signal:abort.signal});
  if(!response.ok)throw Error();
  const next=await response.json();
  if(next.device!=='waterpump'||typeof next.running!=='boolean')throw Error();
  if(action||state&&state.running!==next.running)cooldown=Date.now()+(next.running?650:2100);
  state=next;seen=Date.now();
  if(action||state.running===target||seen>pendingUntil)uncertain=false;
  dial.textContent=state.running?clock(state.elapsed_s):'Off';
  note.textContent=uncertain?'Checking the last command…':state.running?'Filling · Safety stop at '+clock(state.limit_s):state.last?'Last run · '+clock(state.last.duration_s):'Ready to fill';
  button.textContent=state.running?'Stop':'Start filling';
  button.className=state.running?'stop':'';
  button.disabled=uncertain||seen<cooldown;
 }catch{
  button.disabled=true;dial.textContent='–';
  note.textContent=uncertain||state?.running?'Connection lost. Pump may still be running.':'Reconnecting to the pump…';
 }finally{clearTimeout(timer);busy=false}
}
button.onclick=()=>{
 if(busy||button.disabled||Date.now()-seen>3000||Date.now()<cooldown)return;
 update(state.running?'/stop?session='+state.session:'/start?t='+Math.floor(Date.now()/1000)+'&up='+state.uptime_s+'&limit_s=1800')
};
setInterval(()=>update(),1000);update();
</script></html>)html";
