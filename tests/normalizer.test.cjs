const { test } = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const { EventEmitter } = require('node:events');
const source = fs.readFileSync(require('node:path').join(__dirname, '../install.sh'), 'utf8')
  .split("<<'NORMALIZER_EOF'\n")[1].split('\nNORMALIZER_EOF')[0];
function harness(models=[{id:"gpt-6-astra"}], mode='ok') {
  let handler; const upstream=[];
  const state={mode,lookups:0,listening:false,destroyed:0};
  const http = {
    createServer(fn) { handler=fn; return { listen() { state.listening=true; } }; },
    request(options, fn) {
      const req=new EventEmitter();
      req.destroy=()=>{state.destroyed++;req.emit('error',new Error('destroyed'));};
      req.setTimeout=()=>req;
      req.end=(body)=>{
        const r=new EventEmitter(); r.statusCode=200; r.headers={};
        r.pipe=res=>res.end('{}');
        if(options.method==='POST') upstream.push({params:{body,headers:options.headers},url:options.path});
        if(options.method==='POST'&&state.reply){
          const {status,data}=state.reply(JSON.parse(body.toString()));
          r.statusCode=status;r.pipe=res=>res.end(data);fn(r);r.emit('data',Buffer.from(data));r.emit('end');return;
        }
        if(options.path==='/v1/models') {
          state.lookups++;
          if(state.mode==='stall')return;
          if(state.mode==='error'){req.emit('error',new Error('offline'));return;}
          if(state.mode==='abort'){fn(r);r.emit('aborted');return;}
          if(state.mode==='invalid'){fn(r);r.emit('data','{invalid');r.emit('end');return;}
        }
        fn(r); r.emit('data',Buffer.from(JSON.stringify({data:models}))); r.emit('end');
      };
      return req;
    }
  };
  const context={require(name) { if(name==='http')return http; if(name==='fs')return {readFileSync(){return 'fake-token';}}; return require(name); },
    setTimeout: (fn,ms)=>setTimeout(fn,Math.min(ms,25)), clearTimeout,
    process:{env:{HOME:'/test'}}, Buffer, console:{error(){}}, AbortController, fetch:async(url,params)=>{
      upstream.push({url,params});
      if(url.includes('copilot_internal')) return {ok:true,json:async()=>({token:'test',expires_at:9999999999,endpoints:{api:'https://copilot.test'}})};
      if(state.fetchMode==='stall') return new Promise((_,reject)=>params.signal.addEventListener('abort',()=>reject(params.signal.reason)));
      if(state.fetchMode==='stream-error') return {status:200,headers:new Map([['content-type','text/event-stream']]),
        body:new ReadableStream({start(c){c.enqueue(new TextEncoder().encode('data: {}\n\n'));c.error(new Error('upstream reset'));}})};
      return {status:200,headers:new Map(),body:null,text:async()=>'{"status":"completed"}'};
    }};
  vm.runInNewContext(source,context);
  return { upstream, state, eval(code) { return vm.runInNewContext(code,context); }, async post(model, url='/v1/responses', extra={}, headers={}) {
    const req=new EventEmitter();Object.assign(req,{method:'POST',url,headers});
    return new Promise(resolve=>{const res=new EventEmitter();Object.assign(res,{headersSent:false,writableEnded:false,destroyed:false,chunks:[],
      writeHead(status){this.status=status;this.headersSent=true;},
      write(c){this.chunks.push(c);return true;},
      end(body){if(body!==undefined)this.chunks.push(body);this.writableEnded=true;resolve({status:this.status,body:this.chunks.join('')});},
      destroy(){this.destroyed=true;resolve({status:this.status,destroyed:true,body:this.chunks.join('')});}});
      handler(req,res);req.emit('data',Buffer.from(JSON.stringify({model,...extra})));req.emit('end');});
  }, async get(url) {
    const req=new EventEmitter();Object.assign(req,{method:'GET',url,headers:{}});
    return new Promise(resolve=>{const res=new EventEmitter();Object.assign(res,{headersSent:false,writableEnded:false,destroyed:false,
      writeHead(status){this.status=status;this.headersSent=true;},
      end(body){this.writableEnded=true;resolve({status:this.status,body:String(body)});},destroy(){resolve({destroyed:true});}});
      handler(req,res);req.emit('end');});
  }};
}
test('dedicated reviewer fails locally with manual approval instructions, without token exchange', async()=>{
  for(const url of ['/responses','/v1/responses']){
    const h=harness();const r=await h.post('codex-auto-review',url);
    assert.equal(r.status,400);assert.equal(JSON.parse(r.body).error.code,'copilot_auto_review_unsupported');
    assert.match(r.body,/Ask for approval/);assert.equal(h.upstream.length,0);
  }
});
test('GPT selections keep their exact id and coding tools',async()=>{
  for(const model of ['gpt-6.2-astra','gpt-6.2-sol','gpt-6.1-sol','gpt-6.1-terra','gpt-6-astra','gpt-6-sol','gpt-6-luna','gpt-5.6-sol','gpt-5.6-terra','gpt-5.5','gpt-5.3-codex']){
    const h=harness();await h.post(model,'/v1/responses',{tools:[{type:'function',name:'shell'},{type:'web_search'}],service_tier:'priority'});
    const request=JSON.parse(h.upstream.at(-1).params.body.toString());
    assert.equal(request.model,model);assert.equal(request.tools.length,1);assert.equal(request.tools[0].name,'shell');assert.equal(request.service_tier,undefined);
  }
});

test('Opus 5.5 resolves both live upstream spellings and picker suffixes',()=>{
  for(const id of ['claude-opus-5.5','claude-opus-5-5']){
    const h=harness([{id},{id:'claude-opus-4.8'}]);
    for(const input of ['claude-opus-5.5','claude-opus-5-5','claude-opus-5-5[1m]','claude-opus-5-5-20260301','opus','claude-opus'])
      assert.equal(h.eval(`normalize(${JSON.stringify(input)})`),id);
    const picker=h.eval(`forwardId(${JSON.stringify(id)})`);
    assert.equal(h.eval(`normalize(${JSON.stringify(picker)})`),id);
  }
});
test('Opus 5.5 is kept on a cold start and when exact is requested',()=>{
  for(const models of [[],[{id:'claude-opus-4.8'}]]){
    const h=harness(models);
    assert.equal(h.eval('normalize("claude-opus-5-5", true)'),'claude-opus-5.5');
    assert.equal(h.eval('normalize("claude-opus-5.5", true)'),'claude-opus-5.5');
    assert.equal(h.eval('normalize("claude-opus-4-8")'),'claude-opus-4.8');
    assert.equal(h.eval('normalize("gpt-6-astra")'),'gpt-6-astra');
  }
  assert.equal(harness([]).eval('normalize("claude-opus-5-5")'),'claude-opus-5.5');
});
test('an unserved Claude id falls back to the newest served id of its family (no 400)',async()=>{
  const h=harness([{id:'claude-opus-4.8'},{id:'claude-sonnet-4.6'},{id:'claude-haiku-4.5'}]);
  await h.eval('refreshModels()');
  assert.equal(h.eval('normalize("claude-opus-5-5")'),'claude-opus-4.8');
  assert.equal(h.eval('normalize("claude-sonnet-5-5")'),'claude-sonnet-4.6');
  assert.equal(h.eval('normalize("claude-haiku-5-5")'),'claude-haiku-4.5');
  assert.equal(h.eval('normalize("claude-fable-5-1")'),'claude-opus-4.8');
  assert.equal(h.eval('normalize("claude-haiku-5-5", true)'),'claude-haiku-5.5');
});
test('sonnet/haiku aliases and old ids map to served ids, newest first',async()=>{
  const ids=['claude-opus-5.5','claude-opus-4.8','claude-sonnet-5.5','claude-sonnet-4.6','claude-haiku-5.5','claude-haiku-4.5','claude-fable-5.2','claude-fable-5.1','claude-fable-5'];
  const h=harness(ids.map(id=>({id})));
  await h.eval('refreshModels()');
  const cases={sonnet:'claude-sonnet-5.5',haiku:'claude-haiku-5.5',opus:'claude-opus-5.5',fable:'claude-fable-5.2',
    'claude-sonnet-5-5':'claude-sonnet-5.5','claude-haiku-5-5':'claude-haiku-5.5','claude-haiku-5-5-20261001':'claude-haiku-5.5',
    'claude-sonnet-4-6':'claude-sonnet-4.6','claude-haiku-4-5':'claude-haiku-4.5','claude-haiku-4-5-20251001':'claude-haiku-4.5',
    'claude-opus-4-8[1m]':'claude-opus-4.8','claude-fable-5':'claude-fable-5','claude-fable-5-1':'claude-fable-5.1',
    'claude-3-5-haiku-20241022':'claude-haiku-5.5','claude-3-7-sonnet-latest':'claude-sonnet-5.5','gpt-6.1-sol':'gpt-6.1-sol'};
  for(const [input,expected] of Object.entries(cases)) assert.equal(h.eval(`normalize(${JSON.stringify(input)})`),expected,input);
  // Variant ids (e.g. fast/1m) never become the family default.
  const v=harness([{id:'claude-opus-4.8'},{id:'claude-opus-4.8-fast'}]);await v.eval('refreshModels()');
  assert.equal(v.eval('normalize("opus")'),'claude-opus-4.8');
});
test('cold start (no catalog) uses the dotted id or a built-in family default',()=>{
  const h=harness([]);
  for(const [input,expected] of [['sonnet','claude-sonnet-5.5'],['haiku','claude-haiku-5.5'],['claude-haiku-5-5','claude-haiku-5.5'],['claude-sonnet-4-6','claude-sonnet-4.6']])
    assert.equal(h.eval(`normalize(${JSON.stringify(input)})`),expected,input);
});
test('Messages honours x-cck-exact-model and does not forward the header',async()=>{
  const h=harness([{id:'claude-opus-4.8'}]);await h.eval('refreshModels()');
  await h.post('claude-opus-5-5','/v1/messages',{messages:[{role:'user',content:'hi'}]},{'x-cck-exact-model':'1'});
  let sent=h.upstream.at(-1);
  assert.equal(JSON.parse(sent.params.body.toString()).model,'claude-opus-5.5');
  assert.equal(sent.params.headers['x-cck-exact-model'],undefined);
  await h.post('claude-opus-5-5','/v1/messages',{messages:[{role:'user',content:'hi'}]});
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).model,'claude-opus-4.8');
});
test('haiku requests drop thinking/effort after alias mapping',async()=>{
  const h=harness([{id:'claude-haiku-5.5'}]);await h.eval('refreshModels()');
  await h.post('haiku','/v1/messages',{thinking:{type:'enabled',budget_tokens:1024},reasoning_effort:'high',messages:[{role:'user',content:'hi'}]});
  const body=JSON.parse(h.upstream.at(-1).params.body.toString());
  assert.equal(body.model,'claude-haiku-5.5');assert.equal(body.thinking,undefined);assert.equal(body.reasoning_effort,undefined);
});
test('output budget uses the built-in table when upstream has no limit',async()=>{
  for(const [id,stream,expected] of [['claude-sonnet-4.6',true,32000],['claude-haiku-4.5',true,64000],['claude-haiku-5.5',true,64000],
      ['claude-opus-5.5',true,64000],['claude-fable-5.1',true,64000],['claude-fable-5.2',true,64000],['claude-opus-4.5',true,32000],['claude-sonnet-4.6',false,16000]]){
    const h=harness([{id}]);await h.eval('refreshModels()');
    await h.post(id,'/v1/messages',{stream,max_tokens:1024,messages:[{role:'user',content:'ping'}]});
    assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).max_tokens,expected,id);
  }
  const h=harness([]);
  assert.equal(h.eval('outputCeiling("claude-sonnet-4-6")'),32000);
  assert.equal(h.eval('outputCeiling("gpt-6-astra")'),32000);
});
test('Messages forwards Opus 5.5 tools, thinking and upstream output limit',async()=>{
  const h=harness([{id:'claude-opus-5.5',capabilities:{limits:{max_output_tokens:128000}}}]);
  const extra={stream:true,thinking:{type:'adaptive'},tools:[{name:'read_file',input_schema:{type:'object'}}],
    tool_choice:{type:'auto'},messages:[{role:'user',content:'hello'}]};
  await h.post('claude-opus-5-5','/v1/messages',extra);
  const body=JSON.parse(h.upstream.at(-1).params.body.toString());
  assert.equal(body.model,'claude-opus-5.5'); assert.equal(body.max_tokens,128000);
  for(const k of ['thinking','tools','tool_choice','messages']) assert.deepEqual(body[k],extra[k]);
});

test('non-streaming budgets respect live ceilings, including invalid metadata',async()=>{
  for(const [limit,expected] of [[8192,8192],[128000,16000],[0,16000],[-1,16000],['8192',16000]]){
    const h=harness([{id:'claude-opus-5.5',capabilities:{limits:{max_output_tokens:limit}}}]);
    await h.post('claude-opus-5-5','/v1/messages',{stream:false,max_tokens:1024,messages:[{role:'user',content:'ping'}]});
    assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).max_tokens,expected);
  }
});
test('stalled discovery is bounded, shared, and does not block startup',async()=>{
  const h=harness([], 'stall');
  const first=h.eval('refreshModels()');
  assert.equal(first,h.eval('refreshModels()'));
  await first;
  assert.equal(h.state.lookups,1);assert.equal(h.state.destroyed,1);
  assert.equal(h.state.listening,true);
  // With no model list yet, every request retries discovery (like main did).
  await h.post('gpt-6-astra');
  assert.equal(h.state.lookups,2);
  h.state.mode='ok';
  await h.post('gpt-6-astra');
  assert.equal(h.state.lookups,3);
  await h.post('gpt-6-astra');
  assert.equal(h.state.lookups,3);
});
test('with a valid model list, a failed refresh backs off for 30s',async()=>{
  const h=harness([{id:'claude-opus-5.5'}]);
  await h.eval('refreshModels()');
  assert.equal(h.state.lookups,1);
  h.state.mode='error';
  h.eval('lastFetch = 0');
  await h.post('gpt-6-astra');
  assert.equal(h.state.lookups,2);
  await h.post('gpt-6-astra');
  assert.equal(h.state.lookups,2);
  assert.equal(h.eval('normalize("opus")'),'claude-opus-5.5');
});
test('/responses: idle upstream is aborted with a 502, stream errors end the response',async()=>{
  const h=harness();
  h.state.fetchMode='stall';
  const stalled=await h.post('gpt-6-astra');
  assert.equal(stalled.status,502);assert.match(stalled.body,/no upstream activity/);
  h.state.fetchMode='stream-error';
  const broken=await h.post('gpt-6-astra');
  assert.equal(broken.status,200);assert.equal(broken.destroyed,true);
});
test('failed refreshes preserve cached model ids and recover on a later refresh',async()=>{
  const h=harness([{id:'claude-opus-5-5'}]);
  await h.eval('refreshModels()');
  for(const mode of ['stall','abort','error','invalid']){
    h.state.mode=mode;
    await h.eval('refreshModels()');
    assert.equal(h.eval('normalize("claude-opus-5.5")'),'claude-opus-5-5');
  }
  h.state.mode='ok';
  await h.eval('refreshModels()');
  assert.equal(h.state.lookups,6);
});

test('real stalled HTTP discovery still lets the normalizer start', {timeout:8000}, async()=>{
  const http=require('node:http');
  const {spawn}=require('node:child_process');
  const upstream=http.createServer((_req,_res)=>{});
  await new Promise(resolve=>upstream.listen(0,'127.0.0.1',resolve));
  const script=source.replace('const UPSTREAM_PORT = 4141;',`const UPSTREAM_PORT = ${upstream.address().port};`)
    .replace('const LISTEN_PORT = 4142;','const LISTEN_PORT = 0;');
  const child=spawn(process.execPath,['-e',script],{stdio:['ignore','ignore','pipe']});
  let deadline;
  try {
    await new Promise((resolve,reject)=>{
      let log='';
      deadline=setTimeout(()=>reject(new Error('normalizer never started')),7000);
      child.on('error',reject);
      child.on('exit',code=>reject(new Error(`normalizer exited early: ${code}`)));
      child.stderr.on('data',chunk=>{log+=chunk;if(log.includes('model-normalizer listening'))resolve();});
    });
  } finally {
    clearTimeout(deadline);
    const exited=new Promise(resolve=>child.once('close',resolve));
    child.kill();await exited;
    upstream.closeAllConnections();await new Promise(resolve=>upstream.close(resolve));
  }
});

// --- real HTTP: idle timeout vs. long streams, upstream resets ------------
async function freePort(){const http=require('node:http');const s=http.createServer();await new Promise(r=>s.listen(0,'127.0.0.1',r));const p=s.address().port;await new Promise(r=>s.close(r));return p;}
async function withNormalizer(onMessages, fn){
  const http=require('node:http');const os=require('node:os');const path=require('node:path');
  const {spawn}=require('node:child_process');
  const upstream=http.createServer((req,res)=>{
    if(req.url.startsWith('/v1/models')){res.writeHead(200,{'content-type':'application/json'});res.end(JSON.stringify({data:[{id:'claude-opus-5.5'}]}));return;}
    req.resume();req.on('end',()=>onMessages(req,res));
  });
  await new Promise(r=>upstream.listen(0,'127.0.0.1',r));
  const port=await freePort();
  const script=source.replace('const UPSTREAM_PORT = 4141;',`const UPSTREAM_PORT = ${upstream.address().port};`)
    .replace('const LISTEN_PORT = 4142;',`const LISTEN_PORT = ${port};`)
    .replace('const UPSTREAM_IDLE_MS = 300000;','const UPSTREAM_IDLE_MS = 400;');
  assert.notEqual(script,source);
  const home=fs.mkdtempSync(path.join(os.tmpdir(),'cck-norm-'));
  const child=spawn(process.execPath,['-e',script],{stdio:['ignore','ignore','pipe'],env:{...process.env,HOME:home}});
  let log='';child.stderr.on('data',c=>log+=c);
  try{
    await new Promise((resolve,reject)=>{const t=setTimeout(()=>reject(new Error('no start')),5000);
      child.stderr.on('data',()=>{if(log.includes('listening')){clearTimeout(t);resolve();}});child.on('exit',c=>reject(new Error('exit '+c)));});
    await fn(port,()=>log);
  } finally {
    const exited=new Promise(r=>child.once('close',r));child.kill();await exited;
    upstream.closeAllConnections();await new Promise(r=>upstream.close(r));fs.rmSync(home,{recursive:true,force:true});
  }
}
function postMessages(port){
  const http=require('node:http');
  return new Promise((resolve)=>{
    const started=Date.now();let data='';
    const req=http.request({host:'127.0.0.1',port,path:'/v1/messages',method:'POST',headers:{'content-type':'application/json'}},(res)=>{
      res.on('data',c=>data+=c);
      res.on('end',()=>resolve({status:res.statusCode,data,complete:true,ms:Date.now()-started}));
      res.on('error',()=>resolve({status:res.statusCode,data,complete:false,ms:Date.now()-started}));
      res.on('aborted',()=>{});
    });
    req.on('error',(e)=>resolve({error:e.message,data,complete:false,ms:Date.now()-started}));
    req.end(JSON.stringify({model:'claude-opus-5-5',stream:true,messages:[{role:'user',content:'hi'}]}));
  });
}
test('a long stream that keeps sending survives the idle timeout',{timeout:10000},async()=>{
  await withNormalizer((req,res)=>{
    res.writeHead(200,{'content-type':'text/event-stream'});let n=0;
    const t=setInterval(()=>{res.write(`data: ${n}\n\n`);if(++n===8){clearInterval(t);res.end('data: [DONE]\n\n');}},150);
  },async(port)=>{
    const r=await postMessages(port);
    assert.equal(r.complete,true);assert.ok(r.ms>=1000,`stream lasted ${r.ms}ms`);
    assert.match(r.data,/data: 7/);assert.match(r.data,/\[DONE\]/);
  });
});
test('a stalled upstream is cut after the idle timeout; a reset does not crash the proxy',{timeout:10000},async()=>{
  let mode='stall';
  await withNormalizer((req,res)=>{
    if(mode==='stall'){res.writeHead(200,{'content-type':'text/event-stream'});res.write('data: first\n\n');return;}
    if(mode==='reset'){res.writeHead(200,{'content-type':'text/event-stream'});res.write('data: x\n\n');setTimeout(()=>res.socket.destroy(),50);return;}
    res.writeHead(200,{'content-type':'application/json'});res.end('{"ok":true}');
  },async(port,log)=>{
    const stalled=await postMessages(port);
    assert.equal(stalled.complete,false);assert.match(stalled.data,/first/);
    assert.ok(stalled.ms>=350&&stalled.ms<3000,`cut after ${stalled.ms}ms`);
    mode='reset';
    const reset=await postMessages(port);
    assert.equal(reset.complete,false);
    mode='ok';
    const ok=await postMessages(port);
    assert.equal(ok.status,200);assert.equal(ok.data,'{"ok":true}');
    assert.match(log(),/no upstream activity/);
  });
});

// Live /v1/models of a Copilot account with no Claude models (VPS run 2026-10-08).
const LIVE_NO_CLAUDE=['gpt-3.5-turbo','gpt-3.5-turbo-0613','gpt-4','gpt-4-0125-preview','gpt-4-0613','gpt-4.1','gpt-4.1-2025-04-14',
  'gpt-41-copilot','gpt-4o','gpt-4o-2024-05-13','gpt-4o-2024-08-06','gpt-4o-2024-11-20','gpt-4o-mini','gpt-4o-mini-2024-07-18',
  'gpt-4-o-preview','gpt-5.3-codex','gpt-5.4','gpt-5.4-mini','gpt-5.5','gpt-5.6-luna','gpt-5.6-sol','gpt-5.6-sol-fast','gpt-5.6-terra',
  'gpt-5-mini','gpt-6.1-sol','gpt-6-astra','gpt-6-luna','gpt-6-sol','grok-4.5','grok-4.6','grok-4.7','mai-code-1.1-flash',
  'text-embedding-3-small','text-embedding-3-small-inference','text-embedding-ada-002','trajectory-compaction'];
test('picker view (GET /v1/models via :4142) keeps every non-Claude id from a live list',async()=>{
  const h=harness(LIVE_NO_CLAUDE.map(id=>({id,object:'model'})));
  const r=await h.get('/v1/models');
  assert.equal(r.status,200);
  assert.deepEqual(JSON.parse(r.body).data.map(m=>m.id),LIVE_NO_CLAUDE);
  // Claude ids are still re-spelled and variants hidden when present.
  const c=harness([{id:'gpt-6-astra'},{id:'claude-opus-5.5'},{id:'claude-opus-5.5-high'}]);
  assert.deepEqual(JSON.parse((await c.get('/v1/models')).body).data.map(m=>m.id),['gpt-6-astra','claude-opus-5-5-20260301']);
});
test('no Claude models on the account: clear error instead of a raw 400, nothing forwarded',async()=>{
  const h=harness(LIVE_NO_CLAUDE.map(id=>({id})));await h.eval('refreshModels()');
  for(const [model,headers] of [['sonnet',{}],['haiku',{}],['opus',{}],['claude-opus-5-5',{'x-cck-exact-model':'1'}],['claude-haiku-4-5[1m]',{}]]){
    const before=h.upstream.length;
    const r=await h.post(model,'/v1/messages',{messages:[{role:'user',content:'hi'}]},headers);
    assert.equal(r.status,400,model);
    const e=JSON.parse(r.body);
    assert.equal(e.type,'error');assert.equal(e.error.code,'copilot_no_claude_models');
    assert.match(e.error.message,/no Claude models enabled; ask your org admin to enable them in Copilot policy/);
    assert.equal(h.upstream.length,before,model);
  }
  // GPT over Responses and non-Claude Messages requests are unaffected.
  await h.post('gpt-6-astra','/v1/responses');
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).model,'gpt-6-astra');
  const before=h.upstream.length;
  await h.post('gpt-4.1','/v1/messages',{messages:[{role:'user',content:'hi'}]});
  assert.equal(h.upstream.length,before+1);
});
test('no false "no Claude" error on a cold start or when Claude is served',async()=>{
  for(const models of [[],[{id:'gpt-6-astra'},{id:'claude-haiku-4.5'}]]){
    const h=harness(models);await h.eval('refreshModels()');
    if(!models.length) h.state.mode='error';
    const before=h.upstream.length;
    await h.post('haiku','/v1/messages',{messages:[{role:'user',content:'hi'}]});
    assert.equal(h.upstream.length,before+1);
  }
});

// GitHub changelog 2026-10-15: Claude Opus 4.8 (except individual annual plans)
// and Claude Opus 5 are deprecated 2026-11-16; suggested alternative Opus 5.5.
test('retired Opus ids fall back to the newest served Opus once the catalog drops them',async()=>{
  const h=harness([{id:'claude-opus-5.5'},{id:'claude-sonnet-5.5'},{id:'claude-haiku-5.5'}]);await h.eval('refreshModels()');
  for(const id of ['claude-opus-4-8','claude-opus-4.8','claude-opus-4-8[1m]','claude-opus-4-8-20260301','claude-opus-5','claude-opus-5-20260301','claude-opus-5[1m]'])
    assert.equal(h.eval(`normalize(${JSON.stringify(id)})`),'claude-opus-5.5',id);
  // Annual-plan seats that keep Opus 4.8 still get exactly what they asked for.
  const annual=harness([{id:'claude-opus-4.8'},{id:'claude-opus-5.5'}]);await annual.eval('refreshModels()');
  assert.equal(annual.eval('normalize("claude-opus-4-8")'),'claude-opus-4.8');
});
const NOT_SUPPORTED=JSON.stringify({error:{message:JSON.stringify({error:{message:'The requested model is not supported.',code:'model_not_supported',param:'model',type:'invalid_request_error'}}),type:'error'}});
function retiringUpstream(h,gone){
  h.state.reply=(j)=>gone.includes(j.model)?{status:400,data:NOT_SUPPORTED}:{status:200,data:JSON.stringify({type:'message',model:j.model})};
}
test('stale catalog: a retired Opus that Copilot rejects is retried once on the newest served Opus',async()=>{
  // copilot-api caches /models at startup, so after 2026-11-16 it can still list the retired ids.
  const h=harness([{id:'claude-opus-4.8'},{id:'claude-opus-5'},{id:'claude-opus-5.5'}]);await h.eval('refreshModels()');
  retiringUpstream(h,['claude-opus-4.8','claude-opus-5']);
  for(const [input,failed] of [['claude-opus-4-8','claude-opus-4.8'],['claude-opus-5','claude-opus-5']]){
    const before=h.upstream.length;
    const r=await h.post(input,'/v1/messages',{stream:true,messages:[{role:'user',content:'hi'}]});
    assert.equal(r.status,200,input);
    const sent=h.upstream.slice(before).map(u=>JSON.parse(u.params.body.toString()));
    assert.deepEqual(sent.map(b=>b.model),[failed,'claude-opus-5.5'],input);
    assert.equal(sent[1].max_tokens,64000);
    // Now known to be gone: the next request goes straight to Opus 5.5 and the picker hides it.
    const again=h.upstream.length;
    await h.post(input,'/v1/messages',{messages:[{role:'user',content:'hi'}]});
    assert.deepEqual(h.upstream.slice(again).map(u=>JSON.parse(u.params.body.toString()).model),['claude-opus-5.5']);
  }
  const picker=JSON.parse((await h.get('/v1/models')).body).data.map(m=>m.id);
  assert.deepEqual(picker,['claude-opus-5-5-20260301']);
  // The rejection expires, so an id Copilot serves again is used again.
  h.eval('rejected.set("claude-opus-4.8", Date.now() - REJECTED_TTL_MS - 1)');
  assert.equal(h.eval('normalize("claude-opus-4-8")'),'claude-opus-4.8');
});
test('model_not_supported retry never happens in exact mode, for other 400s, or without a served alternative',async()=>{
  const h=harness([{id:'claude-opus-4.8'},{id:'claude-opus-5.5'}]);await h.eval('refreshModels()');
  retiringUpstream(h,['claude-opus-4.8']);
  let before=h.upstream.length;
  let r=await h.post('claude-opus-4-8','/v1/messages',{messages:[{role:'user',content:'hi'}]},{'x-cck-exact-model':'1'});
  assert.equal(r.status,400);assert.match(r.body,/model_not_supported/);assert.equal(h.upstream.length,before+1);
  h.state.reply=()=>({status:400,data:'{"error":{"message":"prompt is too long","type":"error"}}'});
  before=h.upstream.length;
  r=await h.post('claude-opus-5-5','/v1/messages',{messages:[{role:'user',content:'hi'}]});
  assert.equal(r.status,400);assert.match(r.body,/prompt is too long/);assert.equal(h.upstream.length,before+1);
  // Only the retired id is served (stale): nothing to retry on, the real error is returned.
  const only=harness([{id:'claude-opus-4.8'}]);await only.eval('refreshModels()');
  retiringUpstream(only,['claude-opus-4.8']);
  r=await only.post('opus','/v1/messages',{messages:[{role:'user',content:'hi'}]});
  assert.equal(r.status,400);assert.match(r.body,/model_not_supported/);assert.equal(only.upstream.length,1);
});
test('GPT-5.6 Terra is never silently substituted over Responses',async()=>{
  const h=harness([{id:'gpt-6.1-sol'},{id:'gpt-6-astra'}]);await h.eval('refreshModels()');
  await h.post('gpt-5.6-terra','/v1/responses');
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).model,'gpt-5.6-terra');
});

// --- Gemini API (Antigravity CLI / Gemini CLI) -> chat completions ----------
const GEM_MODELS=[{id:'gpt-6-astra'},{id:'gemini-4-neon'}];
const sse=(...chunks)=>chunks.map(c=>'data: '+JSON.stringify(c)+'\n\n').join('')+'data: [DONE]\n\n';
const sseEvents=body=>body.split('\r\n\r\n').filter(Boolean).map(e=>JSON.parse(e.replace(/^data: /,'')));
test('Gemini model listing shows served gemini ids; unknown ids resolve to gemini-4-neon',async()=>{
  const h=harness([...GEM_MODELS,{id:'claude-opus-5.5'}]);
  const list=JSON.parse((await h.get('/v1beta/models')).body);
  assert.deepEqual(list.models.map(m=>m.name),['models/gemini-4-neon']);
  assert.ok(list.models[0].supportedGenerationMethods.includes('streamGenerateContent'));
  const one=JSON.parse((await h.get('/v1beta/models/gemini-3.1-pro-preview')).body);
  assert.equal(one.name,'models/gemini-3.1-pro-preview');assert.equal(one.version,'gemini-4-neon');
  for(const [asked,want] of [['gemini-3.1-pro-preview','gemini-4-neon'],['gemini-4-neon-high','gemini-4-neon'],['models/gemini-4-neon','gemini-4-neon']])
    assert.equal(h.eval(`geminiModel(${JSON.stringify(asked)})`),want);
  assert.equal(h.eval('geminiModel("gemini-3.1-pro-preview", true)'),'gemini-3.1-pro-preview');
});
test('generateContent translates system, tools, tool turns (agy role=model results) and config',async()=>{
  const h=harness(GEM_MODELS);
  h.state.reply=()=>({status:200,data:JSON.stringify({id:'r1',model:'gemini-4-neon',
    choices:[{finish_reason:'tool_calls',message:{role:'assistant',content:'',reasoning_opaque:'SIG2',
      tool_calls:[{id:'call_2',type:'function',function:{name:'run_command',arguments:'{"CommandLine":"ls"}'}}]}}],
    usage:{prompt_tokens:10,completion_tokens:5,total_tokens:15,reasoning_tokens:3,prompt_tokens_details:{cached_tokens:4}}})});
  const r=await h.post(undefined,'/v1beta/models/gemini-3.1-pro-preview:generateContent?key=abc',{
    systemInstruction:{parts:[{text:'You are Antigravity.'}]},
    contents:[
      {role:'user',parts:[{text:'read a.txt'}]},
      {role:'model',parts:[{text:'thinking…',thought:true},{functionCall:{id:'call_1',name:'read_file',args:{Path:'/a.txt'}},thoughtSignature:'SIG1'}]},
      {role:'model',parts:[{functionResponse:{id:'call_1',name:'read_file',response:{output:'hello'}}}]},
    ],
    tools:[{functionDeclarations:[
      {name:'read_file',description:'Read',parametersJsonSchema:{$schema:'https://json-schema.org/draft/2020-12/schema',type:'object',properties:{Path:{type:'string'}}}},
      {name:'run_command',parameters:{type:'OBJECT',properties:{CommandLine:{type:'STRING'}},required:['CommandLine']}}]}],
    toolConfig:{functionCallingConfig:{mode:'ANY'}},
    generationConfig:{maxOutputTokens:65536,temperature:0.2,stopSequences:['END'],thinkingConfig:{includeThoughts:false,thinkingLevel:'HIGH'}},
  },{'x-goog-api-key':'abc'});
  const up=h.upstream.at(-1);assert.equal(up.url,'/v1/chat/completions');
  const j=JSON.parse(up.params.body.toString());
  assert.equal(j.model,'gemini-4-neon');assert.equal(j.stream,false);
  assert.deepEqual(j.messages.map(m=>m.role),['system','user','assistant','tool']);
  assert.equal(j.messages[0].content,'You are Antigravity.');
  assert.equal(j.messages[2].content,null);assert.equal(j.messages[2].reasoning_opaque,'SIG1');
  assert.deepEqual(j.messages[2].tool_calls,[{id:'call_1',type:'function',function:{name:'read_file',arguments:'{"Path":"/a.txt"}'}}]);
  assert.deepEqual(j.messages[3],{role:'tool',tool_call_id:'call_1',content:'hello'});
  assert.equal(j.tools[0].function.parameters.$schema,undefined);
  assert.deepEqual(JSON.parse(JSON.stringify(h.eval('geminiSchema({type:"OBJECT"})'))),{type:'object',properties:{}});
  assert.equal(j.tools[1].function.parameters.type,'object');assert.equal(j.tools[1].function.parameters.properties.CommandLine.type,'string');
  assert.equal(j.tool_choice,'required');assert.equal(j.max_tokens,65536);assert.equal(j.temperature,0.2);
  assert.deepEqual(j.stop,['END']);assert.equal(j.reasoning_effort,'high');
  assert.equal(r.status,200);
  const g=JSON.parse(r.body);const c=g.candidates[0];
  assert.equal(c.finishReason,'STOP');
  assert.deepEqual(c.content.parts,[{functionCall:{id:'call_2',name:'run_command',args:{CommandLine:'ls'}},thoughtSignature:'SIG2'}]);
  assert.deepEqual(g.usageMetadata,{promptTokenCount:10,candidatesTokenCount:5,totalTokenCount:15,thoughtsTokenCount:3,cachedContentTokenCount:4});
});
test('functionResponse without ids pairs with the previous calls by name; images become image_url',async()=>{
  const h=harness(GEM_MODELS);
  h.state.reply=()=>({status:200,data:JSON.stringify({choices:[{finish_reason:'stop',message:{content:'Red'}}]})});
  await h.post(undefined,'/v1beta/models/gemini-4-neon:generateContent',{contents:[
    {role:'user',parts:[{text:'go'}]},
    {role:'model',parts:[{functionCall:{name:'a',args:{}}},{functionCall:{name:'b',args:{}}}]},
    {role:'user',parts:[{functionResponse:{name:'b',response:{x:1}}},{functionResponse:{name:'a',response:{output:'A'}}}]},
    {role:'user',parts:[{text:'colour?'},{inlineData:{mimeType:'image/png',data:'AAAA'}}]},
  ]});
  const j=JSON.parse(h.upstream.at(-1).params.body.toString());
  const ids=j.messages[1].tool_calls.map(t=>t.id);
  assert.equal(j.messages[2].tool_call_id,ids[1]);assert.equal(j.messages[2].content,'{"x":1}');
  assert.equal(j.messages[3].tool_call_id,ids[0]);assert.equal(j.messages[3].content,'A');
  assert.deepEqual(j.messages[4].content,[{type:'text',text:'colour?'},{type:'image_url',image_url:{url:'data:image/png;base64,AAAA'}}]);
});
test('streamGenerateContent?alt=sse streams text, assembles tool calls and carries the signature',async()=>{
  const h=harness(GEM_MODELS);
  h.state.reply=()=>({status:200,data:sse(
    {id:'s1',choices:[{index:0,delta:{role:'assistant',reasoning_text:'hmm'}}]},
    {choices:[{index:0,delta:{content:'Listing '}}]},
    {choices:[{index:0,delta:{tool_calls:[{index:0,id:'call_9',type:'function',function:{name:'run_command',arguments:'{"Command'}}]}}]},
    {choices:[{index:0,delta:{tool_calls:[{index:0,function:{arguments:'Line":"ls"}'}}],reasoning_opaque:'SIG'}}]},
    {choices:[{index:0,finish_reason:'tool_calls',delta:{}}],usage:{prompt_tokens:7,completion_tokens:2,total_tokens:9}})});
  const r=await h.post(undefined,'/v1beta/models/gemini-4-neon:streamGenerateContent?alt=sse',
    {contents:[{role:'user',parts:[{text:'ls'}]}],generationConfig:{thinkingConfig:{includeThoughts:true}}});
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).stream,true);
  const ev=sseEvents(r.body);
  assert.deepEqual(ev[0].candidates[0].content.parts,[{text:'hmm',thought:true}]);
  assert.deepEqual(ev[1].candidates[0].content.parts,[{text:'Listing '}]);
  const last=ev.at(-1);
  assert.deepEqual(last.candidates[0].content.parts,[{functionCall:{id:'call_9',name:'run_command',args:{CommandLine:'ls'}},thoughtSignature:'SIG'}]);
  assert.equal(last.candidates[0].finishReason,'STOP');assert.equal(last.usageMetadata.totalTokenCount,9);
  assert.equal(last.responseId,'s1');
});
test('streamGenerateContent without alt=sse returns a JSON array; thoughts hidden unless asked',async()=>{
  const h=harness(GEM_MODELS);
  h.state.reply=()=>({status:200,data:sse({choices:[{index:0,delta:{reasoning_text:'secret',content:'po'}}]},
    {choices:[{index:0,delta:{content:'ng'},finish_reason:'length'}]})});
  const r=await h.post(undefined,'/v1beta/models/gemini-4-neon:streamGenerateContent',{contents:[{role:'user',parts:[{text:'x'}]}]});
  const arr=JSON.parse(r.body);assert.ok(Array.isArray(arr));
  assert.equal(arr.map(e=>e.candidates[0].content.parts.map(p=>p.text).join('')).join(''),'pong');
  assert.ok(!r.body.includes('secret'));assert.equal(arr.at(-1).candidates[0].finishReason,'MAX_TOKENS');
});
test('Gemini route: upstream errors come back in Gemini error shape; bad JSON is a 400',async()=>{
  const h=harness(GEM_MODELS);
  h.state.reply=()=>({status:400,data:JSON.stringify({error:{message:'model is not supported',code:'model_not_supported'}})});
  const r=await h.post(undefined,'/v1beta/models/gemini-4-neon:generateContent',{contents:[{role:'user',parts:[{text:'x'}]}]});
  assert.equal(r.status,400);const e=JSON.parse(r.body).error;
  assert.equal(e.status,'INVALID_ARGUMENT');assert.match(e.message,/gemini-4-neon.*not supported/);
  assert.equal(h.eval('isRejected("gemini-4-neon")'),true);
  const ct=await h.post(undefined,'/v1beta/models/gemini-4-neon:countTokens',{contents:[{role:'user',parts:[{text:'abcdefgh'}]}]});
  assert.equal(ct.status,200);assert.ok(JSON.parse(ct.body).totalTokens>0);
});
test('Gemini routes leave /v1/models and Messages/chat paths untouched',async()=>{
  const h=harness(GEM_MODELS);
  const r=await h.get('/v1/models');assert.equal(r.status,200);
  assert.ok(JSON.parse(r.body).data.some(m=>m.id==='gemini-4-neon'));
  await h.post('gemini-4-neon','/v1/chat/completions',{messages:[{role:'user',content:'hi'}]});
  const up=h.upstream.at(-1);assert.equal(up.url,'/v1/chat/completions');
  assert.equal(JSON.parse(up.params.body.toString()).model,'gemini-4-neon');
});

// GitHub changelog 2026-12-21: Claude Opus 5.6 and Claude Sonnet 5.6 are GA in
// Copilot (gradual rollout). Opus 5.6 is off by default for Business/Enterprise
// unless an admin enables its policy, so seats can still serve only 5.5.
test('Claude 5.6 resolves both spellings and picker suffixes when served',async()=>{
  const h=harness([{id:'claude-opus-5.6'},{id:'claude-opus-5.5'},{id:'claude-sonnet-5.6'},{id:'claude-sonnet-5.5'}]);
  await h.eval('refreshModels()');
  for(const [input,want] of [['claude-opus-5-6','claude-opus-5.6'],['claude-opus-5.6','claude-opus-5.6'],['claude-opus-5-6[1m]','claude-opus-5.6'],
      ['claude-opus-5-6-20260301','claude-opus-5.6'],['opus','claude-opus-5.6'],['claude-sonnet-5-6','claude-sonnet-5.6'],
      ['claude-sonnet-5.6','claude-sonnet-5.6'],['sonnet','claude-sonnet-5.6'],['claude-opus-5-5','claude-opus-5.5'],['claude-sonnet-5-5','claude-sonnet-5.5']])
    assert.equal(h.eval(`normalize(${JSON.stringify(input)})`),want,input);
  // Dash-form upstream spelling is kept when that is what the catalog lists.
  const d=harness([{id:'claude-opus-5-6'},{id:'claude-sonnet-5-6'}]);await d.eval('refreshModels()');
  assert.equal(d.eval('normalize("claude-opus-5.6")'),'claude-opus-5-6');
  assert.equal(d.eval('normalize("sonnet")'),'claude-sonnet-5-6');
});
test('Claude 5.6 falls back to the newest served 5.5 when the account lacks 5.6',async()=>{
  const h=harness([{id:'claude-opus-5.5'},{id:'claude-sonnet-5.5'},{id:'claude-haiku-5.5'}]);await h.eval('refreshModels()');
  for(const [input,want] of [['claude-opus-5-6','claude-opus-5.5'],['claude-opus-5.6','claude-opus-5.5'],['opus','claude-opus-5.5'],
      ['claude-sonnet-5-6','claude-sonnet-5.5'],['sonnet','claude-sonnet-5.5']])
    assert.equal(h.eval(`normalize(${JSON.stringify(input)})`),want,input);
  // Exact mode (self-tests) never substitutes, so the smoke test sees the real 5.6 failure.
  assert.equal(h.eval('normalize("claude-opus-5-6", true)'),'claude-opus-5.6');
  await h.post('claude-opus-5-6','/v1/messages',{messages:[{role:'user',content:'hi'}]});
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).model,'claude-opus-5.5');
  await h.post('claude-opus-5-6','/v1/messages',{messages:[{role:'user',content:'hi'}]},{'x-cck-exact-model':'1'});
  assert.equal(JSON.parse(h.upstream.at(-1).params.body.toString()).model,'claude-opus-5.6');
  // Cold start keeps 5.5 as the built-in family default (safe for seats without 5.6).
  const cold=harness([]);
  assert.equal(cold.eval('normalize("opus")'),'claude-opus-5.5');
  assert.equal(cold.eval('normalize("sonnet")'),'claude-sonnet-5.5');
});
test('output budget for Claude 5.6 uses the built-in 64k table entry',async()=>{
  for(const id of ['claude-opus-5.6','claude-sonnet-5.6']){
    const h=harness([{id}]);await h.eval('refreshModels()');
    assert.equal(h.eval(`outputCeiling(${JSON.stringify(id)})`),64000,id);
    assert.equal(h.eval(`outputCeiling(${JSON.stringify(id.replace('.','-'))})`),64000,id);
  }
});
// GitHub changelog 2026-12-18: Gemini Helium is GA in Copilot (Pro and up).
test('Gemini preference is gemini-4-neon, then gemini-helium, then the newest gemini-*',async()=>{
  const both=harness([{id:'gemini-helium'},{id:'gemini-4-neon'},{id:'gemini-4-carbon'}]);await both.eval('refreshModels()');
  assert.equal(both.eval('geminiModel("gemini-3.1-pro-preview")'),'gemini-4-neon');
  assert.equal(both.eval('geminiModel("gemini-helium")'),'gemini-helium');   // an explicit served id is kept
  const helium=harness([{id:'gemini-4-carbon'},{id:'gemini-helium'},{id:'gemini-4-hydrogen'}]);await helium.eval('refreshModels()');
  for(const asked of ['gemini-4-neon','gemini-3.1-pro-preview','gemini-4-neon-high'])
    assert.equal(helium.eval(`geminiModel(${JSON.stringify(asked)})`),'gemini-helium',asked);
  assert.equal(helium.eval('geminiModel("gemini-4-neon", true)'),'gemini-4-neon');
  const one=JSON.parse((await helium.get('/v1beta/models/gemini-4-neon')).body);
  assert.equal(one.version,'gemini-helium');
  // Neither preferred model: alphabetical-last gemini-* as before.
  const other=harness([{id:'gemini-4-carbon'},{id:'gemini-4-hydrogen'}]);await other.eval('refreshModels()');
  assert.equal(other.eval('geminiModel("gemini-4-neon")'),'gemini-4-hydrogen');
  // Cold start: unknown names still map to the Neon default.
  assert.equal(harness([]).eval('geminiModel("Gemini 4 Neon (High)")'),'gemini-4-neon');
});
