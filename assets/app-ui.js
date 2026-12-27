'use strict';
// Look and feel shared by every page: icons, light and dark, the phone menu, messages, and phone-friendly forms and tables.
const iconPaths={sales:'M2 4h2l2.5 11H18l2-8H5M8 20h.01M17 20h.01',dashboard:'M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h6v6h-6z',inventory:'M3 8l9-5 9 5v8l-9 5-9-5zM3 8l9 5 9-5M12 13v8',home:'M3 11l9-7 9 7v9h-6v-6H9v6H3z',purchases:'M12 3v12M7 10l5 5 5-5M4 20h16',transfers:'M4 8h15l-4-4M20 16H5l4 4',expenses:'M3 6h18v12H3zM3 10h18',reports:'M5 20V10M12 20V4M19 20v-7',activity:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18M12 7v5l3 2',more:'M5 12h.01M12 12h.01M19 12h.01',plus:'M12 5v14M5 12h14',dark:'M20 14A8.5 8.5 0 0 1 10 4a8.5 8.5 0 1 0 10 10z',light:'M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8M12 2v2M12 20v2M2 12h2M20 12h2M5 5l1.5 1.5M17.5 17.5L19 19M5 19l1.5-1.5M17.5 6.5L19 5',out:'M10 4H5v16h5M15 8l4 4-4 4M19 12H9',payment:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18M8 12l3 3 5-6'};
const icon=n=>`<svg class="icon" ${n==='more'?'style="stroke-width:3.2" ':''}viewBox="0 0 24 24" aria-hidden="true"><path d="${iconPaths[n]}"/></svg>`;

const isDark=()=>document.documentElement.dataset.theme==='dark';
function showTheme(){const next=isDark()?'light':'dark';$('themeButton').innerHTML=icon(next);$('themeButton').setAttribute('aria-label',`Switch to ${next}`);document.querySelector('meta[name=theme-color]').content=isDark()?'#070f20':'#f6f7fa'}
function switchTheme(){document.documentElement.dataset.theme=isDark()?'light':'dark';try{localStorage.setItem('vtsm-theme',document.documentElement.dataset.theme)}catch{}showTheme()}

// Everything that does not fit in the phone menu.
function openMore(){const inBar=['dashboard','inventory','home','sales'],item=(ic,name,run,on)=>`<button class="${on?'active':''}" onclick="$('moreSheet').close();${run}">${icon(ic)}${name}</button>`;
$('moreSheet').innerHTML='<div class="grip"></div>'+item('payment','Receive a payment',"openSales('paymentPanel')")+item('sales','Recent sales',"openSales('recentPanel')")+visiblePages().filter(p=>!inBar.includes(p[0])).map(([id,n])=>item(id,n,`go('${id}')`,page===id)).join('')+'<hr>'+item(isDark()?'light':'dark',isDark()?'Light look':'Dark look','switchTheme()')+item('out','Sign out',"$('signOut').click()");$('moreSheet').showModal()}
function openSales(panel){if(page!=='sales')go('sales');$(panel)?.scrollIntoView()}

// Short messages at the bottom of the screen. Problems stay until tapped or replaced; good news fades by itself.
let toastTimer;
function toast(text,bad){document.querySelector('.toast')?.remove();clearTimeout(toastTimer);const b=document.createElement('button');b.className='toast'+(bad?' bad':'');b.setAttribute('role',bad?'alert':'status');b.textContent=text;b.onclick=()=>b.remove();document.body.append(b);if(!bad)toastTimer=setTimeout(()=>b.remove(),4000)}
const done=text=>toast(text),problem=text=>toast(text,true);

// Runs a save once, however many times the button is tapped.
async function once(button,save){if(button.disabled)return;const label=button.textContent;button.disabled=true;button.textContent='Saving…';try{await save()}catch(e){problem(e.message)}finally{button.disabled=false;button.textContent=label}}

const wideColumns=['Payment','Details','Cost and supplier','What happened'];
// Upgrades the plain controls and tables of the page just drawn. Safe to run again on the same page.
function enhance(){
 document.querySelectorAll('select.seg:not(.hidden)').forEach(s=>{const box=document.createElement('div');box.className='seg';box.setAttribute('role','group');box.setAttribute('aria-label',s.previousElementSibling?.textContent||'');for(const o of s.options){const b=document.createElement('button');b.type='button';b.textContent=o.textContent;b.value=o.value;b.onclick=()=>{s.value=o.value;s.dispatchEvent(new Event('change',{bubbles:true}))};box.append(b)}s.classList.add('hidden');s.after(box)});
 document.querySelectorAll('input.step').forEach(i=>{i.classList.remove('step');const box=document.createElement('div');box.className='stepper';i.before(box);const add=(sign,n,name)=>{const b=document.createElement('button');b.type='button';b.textContent=sign;b.setAttribute('aria-label',name);b.onclick=()=>{i.value=Math.max(Number(i.min||0),Math.floor(Number(i.value)||0)+n);i.dispatchEvent(new Event('input',{bubbles:true}))};box.append(b)};add('−',-1,'One less');box.append(i);add('+',1,'One more')});
 document.querySelectorAll('#pageContent table:not(.rack)').forEach(t=>{const heads=[...t.querySelectorAll('thead th')].map(h=>h.textContent);if(heads.length<4)return;t.classList.add('tocards');for(const tr of t.tBodies[0].rows)if(!tr.classList.contains('editrow'))[...tr.cells].forEach((td,n)=>{if(heads[n])td.dataset.label=heads[n];else td.classList.add('act');td.classList.toggle('wide',wideColumns.includes(heads[n]))})});
 syncSegments()}
function syncSegments(){document.querySelectorAll('select.seg').forEach(s=>s.nextElementSibling?.querySelectorAll('button').forEach(b=>b.setAttribute('aria-pressed',b.value===s.value)))}
document.addEventListener('change',syncSegments);

// Tyre size search for the Sales and Transfers forms: type digits, tap the size, and see what is in stock.
const pickerField=form=>`<div class="field"><label for="${form}Search">Tyre size</label><input id="${form}Search" type="search" inputmode="numeric" autocomplete="off" placeholder="Type the numbers, e.g. 2055516" oninput="pickList('${form}',this.value)"><select id="${form}Size" class="hidden" onchange="fillPlaces('${form}')"><option value="">Choose a size</option>${db.sizes.map(s=>`<option value="${s.id}">${esc(s.size)}</option>`).join('')}</select><div class="picks" id="${form}Picks"></div></div>`;
const stockAt=(id,loc)=>Number(db.inventory.find(x=>x.tyre_size_id===id&&x.location_code===loc)?.quantity||0);
const pickRow=(form,s,chosen)=>`<button type="button" class="${chosen?'chosen':''}" onclick="pickSize('${form}','${s.id}')"><b>${esc(s.size)}</b><span>${stockAt(s.id,'shop')+stockAt(s.id,'home')?`Shop ${stockAt(s.id,'shop')} · Home ${stockAt(s.id,'home')}`:'None in stock'}</span></button>`;
function pickList(form,v){const q=plain(v),hits=q?db.sizes.filter(s=>plain(s.size).includes(q)):[];if(hits.length===1&&plain(hits[0].size)===q)return pickSize(form,hits[0].id);
if($(form+'Size').value){$(form+'Size').value='';fillPlaces(form)}
$(form+'Picks').innerHTML=hits.slice(0,8).map(s=>pickRow(form,s)).join('')+(hits.length>8?`<span class="small muted">${hits.length-8} more. Keep typing.</span>`:q&&!hits.length?'<span class="small muted">No matching size.</span>':'')}
function pickSize(form,id){const s=db.sizes.find(x=>x.id===id);$(form+'Size').value=id;$(form+'Search').value=s.size;$(form+'Picks').innerHTML=pickRow(form,s,true);
// A size kept in only one place can only come from there.
const from=$(form==='sale'?'saleLoc':'transferFrom'),other=from.value==='shop'?'home':'shop';if(!stockAt(id,from.value)&&stockAt(id,other)){from.value=other;from.dispatchEvent(new Event('change',{bubbles:true}))}else fillPlaces(form)}
