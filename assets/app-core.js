
'use strict';
const SUPABASE_URL='https://rdvvajebhgindwwlpkkd.supabase.co';
const SUPABASE_KEY='sb_publishable_Fs593oLoZLkeZ6gYibLKmA_lfUuse4d';
const sb=window.supabase?.createClient(SUPABASE_URL,SUPABASE_KEY,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}});
const $=id=>document.getElementById(id), esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const money=n=>'GH₵ '+Number(n||0).toLocaleString('en-GH',{minimumFractionDigits:2,maximumFractionDigits:2});
const pages=[['sales','Sales'],['dashboard','Overview'],['inventory','Inventory'],['home','Home arrangement'],['purchases','Purchases'],['transfers','Stock transfers'],['expenses','Expenses'],['reports','Reports'],['activity','Activity log']];
let session=null,profile=null,page='sales',importResult=null,db={sizes:[],inventory:[],sales:[],saleItems:[],saleCosts:[],payments:[],purchases:[],expenses:[],transfers:[],activity:[],batches:[],specialExpenses:[],rack:[],moves:[]},reportMonth=new Date().toISOString().slice(0,7),pendingImport=null;
function roleOwner(){return profile?.role==='owner'}
function visiblePages(){return roleOwner()?pages:pages.filter(p=>['sales','dashboard','inventory','home'].includes(p[0]))}
function nav(){const button=(id,label,cls='',body=icon(id))=>`<button class="${cls} ${page===id?'active':''}" onclick="go('${id}')">${body}${label}</button>`;$('pageTitle').textContent=pages.find(p=>p[0]===page)[1];$('sideNav').innerHTML=visiblePages().map(([id,n])=>button(id,n)).join('');const inBar=['dashboard','inventory','sales','home'];$('mobileNav').innerHTML=button('dashboard','Overview')+button('inventory','Inventory')+button('sales','New sale','sell',`<span>${icon('plus')}</span>`)+button('home','Home')+`<button class="${inBar.includes(page)?'':'active'}" onclick="openMore()">${icon('more')}More</button>`}
function go(p){if(!visiblePages().some(x=>x[0]===p))p='sales';page=p;render();window.scrollTo(0,0)}
function setStatus(id,msg,kind=''){const el=$(id);if(el){el.className='status '+kind;el.textContent=msg}}
async function start(){showTheme();if(!sb){setStatus('authStatus','Could not load the Supabase client. Check your internet connection and refresh.','error');return;}const {data:{session:s}}=await sb.auth.getSession();if(s)await enter(s);else showLogin();sb.auth.onAuthStateChange((_event,s)=>{if(!s&&session)showLogin()})}
function showLogin(){session=null;profile=null;$('authView').classList.remove('hidden');$('appView').classList.add('hidden');$('mobileNav').classList.add('hidden')}
async function enter(s){session=s;setStatus('authStatus','Checking account…');const {data:p,error}=await sb.from('profiles').select('full_name,role,is_active').eq('id',s.user.id).single();if(error||!p||!p.is_active){await sb.auth.signOut();setStatus('authStatus','Account profile is inactive or unavailable. Ask the owner to verify the Supabase profile.','error');return;}profile=p;$('authView').classList.add('hidden');$('appView').classList.remove('hidden');$('mobileNav').classList.remove('hidden');$('topUser').textContent=(p.full_name||s.user.email)+' · '+p.role;$('sideUser').textContent=(p.full_name||s.user.email)+' · '+p.role;try{await loadData();render()}catch(e){$('pageContent').innerHTML='<div class="notice error">Database setup is incomplete or a table could not be read. Apply the VTSM full integration migration in Supabase SQL Editor, then refresh this page. Details: '+esc(e.message)+'</div>';}}
$('signIn').onclick=async()=>{const email=$('email').value.trim(),password=$('password').value;if(!email||!password)return setStatus('authStatus','Enter your email and password.','error');$('signIn').disabled=true;setStatus('authStatus','Signing in…');const {data,error}=await sb.auth.signInWithPassword({email,password});$('signIn').disabled=false;if(error){setStatus('authStatus','Sign-in failed: '+error.message,'error');return;}await enter(data.session)};
$('signOut').onclick=async()=>{await sb.auth.signOut();};
async function must(q){const {data,error}=await q;if(error)throw error;return data||[]}
// The database returns at most 1,000 rows per request, so read in pages.
async function fetchAll(query,size=1000){const out=[];for(let i=0;;i+=size){const part=await must(query().range(i,i+size-1));out.push(...part);if(part.length<size)return out;}}
async function fetchInChunks(table,columns,column,ids,chunkSize=75){
 const out=[];
 for(let i=0;i<ids.length;i+=chunkSize){
  const part=await must(sb.from(table).select(columns).in(column,ids.slice(i,i+chunkSize)));
  out.push(...part);
 }
 return out;
}
// Orders tyre sizes by rim (the last number), then width, then profile. Sizes with no readable rim go last.
const sizeParts=v=>{const s=String(v||''),rim=s.match(/(\d\d(?:\.\d+)?)\D*$/),n=s.match(/\d+/g)||[];return [rim?Number(rim[1]):Infinity,Number(n[0]||0),n.length>2?Number(n[1]):0]};
function compareSizes(a,b){const x=sizeParts(a),y=sizeParts(b);for(let i=0;i<3;i++)if(x[i]!==y[i])return x[i]<y[i]?-1:1;return String(a).localeCompare(String(b))}
async function loadData(){
 db.rack=await must(sb.from('home_rack').select('id,rack_row,rim_group,position,size,quantity,listed_quantity,trimmed_to,place').order('rack_row').order('position').order('id'));
 db.rack.sort((a,b)=>compareSizes(a.size,b.size));
 db.moves=await must(sb.from('home_moves').select('id,moved_at,size,quantity,from_place,to_place').order('moved_at',{ascending:false}).limit(50));
 const [sizes,inv,sales]=await Promise.all([
  must(sb.from('tyre_sizes').select('id,size').eq('is_active',true).order('size')),
  must(sb.from('inventory').select('id,tyre_size_id,location_code,quantity,tyre_sizes(size)').order('location_code')),
  fetchAll(()=>sb.from('sales').select('id,sale_date,customer_name,total_amount,created_by,payment_status_known,paid_before_app,notes').eq('status','completed').order('sale_date',{ascending:false}).order('id'))
 ]);
 db.sizes=sizes.sort((a,b)=>compareSizes(a.size,b.size));db.inventory=inv;db.sales=sales;
 const saleIds=sales.map(x=>x.id);
 db.saleItems=saleIds.length?await fetchInChunks('sale_items','id,sale_id,tyre_size_id,location_code,quantity,unit_selling_price','sale_id',saleIds):[];
 const itemIds=db.saleItems.map(x=>x.id);
 db.saleCosts=roleOwner()&&itemIds.length?await fetchInChunks('sale_item_costs','sale_item_id,unit_cost,total_cost','sale_item_id',itemIds):[];
 db.payments=saleIds.length?await fetchInChunks('sale_payments','sale_id,amount,method,received_at','sale_id',saleIds):[];
 if(roleOwner()){
  const [costs,purchases,expenses,transfers,activity]=await Promise.all([
   fetchAll(()=>sb.from('stock_batches').select('id,inventory_id,quantity,unit_cost,received_at,seq,supplier_name,purchase_id').gt('quantity',0).order('received_at').order('seq')),
   must(sb.from('purchases').select('id,purchase_date,supplier_name,total_cost,notes,source_row,purchase_items(quantity,unit_cost,location_code,tyre_sizes(size))').eq('status','completed').order('purchase_date',{ascending:false}).limit(2000)),
   must(sb.from('expenses').select('id,expense_date,description,amount,category,payment_method,source_row,original_date,date_treatment').eq('status','completed').order('expense_date',{ascending:false,nullsFirst:false}).limit(2000)),
   must(sb.from('stock_transfers').select('id,transfer_date,from_location,to_location,notes').order('transfer_date',{ascending:false}).limit(200)),
   must(sb.from('activity_log').select('id,action,details,created_at,actor_id').order('created_at',{ascending:false}).limit(200))
  ]);db.batches=costs;db.purchases=purchases;db.expenses=expenses.filter(x=>x.category!=='Special');db.specialExpenses=expenses.filter(x=>x.category==='Special');db.transfers=transfers;db.activity=activity;
 } else {db.batches=[];db.purchases=[];db.expenses=[];db.specialExpenses=[];db.transfers=[];db.activity=[];}
}
function saleInfo(s){const items=db.saleItems.filter(i=>i.sale_id===s.id);const payments=db.payments.filter(p=>p.sale_id===s.id);const paid=Number(s.paid_before_app||0)+payments.reduce((a,p)=>a+Number(p.amount),0);const costs=items.map(i=>db.saleCosts.find(c=>c.sale_item_id===i.id));const costKnown=roleOwner()&&costs.length===items.length&&costs.every(c=>c&&c.unit_cost!==null);const cost=costKnown?items.reduce((a,i)=>{const c=db.saleCosts.find(z=>z.sale_item_id===i.id);return a+Number(c.total_cost??(Number(c.unit_cost)*Number(i.quantity)))},0):null;return {...s,items,qty:items.reduce((a,i)=>a+Number(i.quantity),0),paid,balance:Number(s.total_amount)-paid,cost,costKnown,profit:costKnown?Number(s.total_amount)-cost:null}}
const stockQty=()=>db.inventory.reduce((a,x)=>a+Number(x.quantity),0);
function render(){nav();editing=null;let html='';try{
 if(page==='dashboard')html=dashboardPage();
 if(page==='inventory')html=inventoryPage();
 if(page==='home')html=homePage();
 if(page==='sales')html=salesPage();
 if(page==='purchases')html=purchasesPage();
 if(page==='transfers')html=transfersPage();
 if(page==='expenses')html=expensesPage();
 if(page==='reports')html=reportsPage();
 if(page==='import')html=importPage();
 if(page==='activity')html=activityPage();
 }catch(e){html=`<div class="notice error">Could not display this section: ${esc(e.message)}</div>`;}
 $('pageContent').innerHTML=html;enhance();if($('homeSearch'))findSize(homeQuery);if($('stockTable'))filterStock(stockQuery);if($('saleLoc'))fillPlaces('sale');if($('transferFrom'))fillPlaces('transfer');}
