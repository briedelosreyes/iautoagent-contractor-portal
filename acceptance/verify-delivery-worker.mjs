import fs from 'node:fs/promises';
import vm from 'node:vm';
import {stripTypeScriptTypes} from 'node:module';
import assert from 'node:assert/strict';

export async function verifyWorker(path) {
  const source=await fs.readFile(path,'utf8');
  const js=stripTypeScriptTypes(source.replace(/^import .*;\n/gm,''),{mode:'strip'});
  const context={console,Request,Response,crypto,Date,fetch:()=>{throw Error('Unexpected real network call');},Deno:{env:{get:()=> 'fixture-secret'},serve(){}}};
  vm.createContext(context);vm.runInContext(js,context);
  vm.runInContext(`
    var calls=[];
    var assignmentStatus='accepted';
    getAssignmentBundle=async()=>({assignment:{id:'assignment',status:assignmentStatus},appointments:[{id:'appointment',client_event_organizer_calendar_id:'primary',client_google_event_id:'event',client_calendar_sync_status:'synced'}]});
    buildClientTitle=()=> 'Internal fixture';
    buildClientDescription=()=> 'Internal fixture';
    buildClientGuests=()=> ['fixture@example.invalid'];
    callAppsScript=async payload=>{calls.push(payload);return {ok:true,event_id:'event',calendar_id:'primary'};};
    readCurrentQueueJob=async()=>({enqueue_version:1,claimed_version:1});
    completeJob=async()=>({queue_status:'succeeded'});
    var admin={from:()=>({update:()=>({eq:async()=>({error:null})})})};
    var fixtureJob={id:'job',assignment_id:'assignment',appointment_id:'appointment',target_type:'appointment',audience:'appointment_client',enqueue_version:1,claimed_version:1};
  `,context);
  const checks=[];
  for(const action of ['create','update','cancel']){
    await vm.runInContext(`processAppointmentJob(admin,{...fixtureJob,desired_action:'${action}'},'worker')`,context);
    const payload=context.calls.at(-1);
    assert.equal(payload.send_updates,action==='update'?'none':'all');
    assert.equal(payload.create_google_meet,false);
    assert.equal(payload.conference_data,null);
    checks.push(`${action} uses the correct recipient-update setting and no-Meet payload`);
  }
  const count=context.calls.length;
  vm.runInContext("assignmentStatus='completed'",context);
  const stale=await vm.runInContext("processAppointmentJob(admin,{...fixtureJob,desired_action:'create'},'worker')",context);
  assert.equal(stale.skipped,true);assert.equal(context.calls.length,count);
  checks.push('Completed-assignment invitation backlog is skipped without sending');
  const denied=await vm.runInContext("handler(new Request('https://fixture.invalid',{method:'POST',headers:{'Content-Type':'application/json'},body:'{}'}))",context);
  assert.equal(denied.status,401);
  checks.push('Worker rejects an unauthenticated request');
  return {passed:checks.length,checks};
}

export async function verifyWorkflowUI(path){
  const html=await fs.readFile(path,'utf8');
  const line=name=>html.split('\n').find(x=>x.includes(`async function ${name}(`));
  const notices=[];let refreshed=0;
  const ctx={E:{portalNotice:{}},setLoading(){},setNotice(_,message){notices.push(message);},supabaseClient:{rpc:async()=>({error:null})},releaseInvitations:async()=>{throw Error('fixture unavailable');},loadData:async()=>{refreshed++;},renderView(){}};
  vm.createContext(ctx);vm.runInContext(line('acceptAssignment'),ctx);
  await ctx.acceptAssignment('fixture',1,{});
  assert(notices.at(-1).startsWith('Assignment accepted.'));
  assert.equal(refreshed,1);
  const rpcCalls=[];ctx.prompt=()=> '  Internal test cancellation  ';ctx.confirm=()=>true;ctx.supabaseClient.rpc=async(name,args)=>{rpcCalls.push({name,args});return {error:null};};
  vm.runInContext(line('cancelAssignment'),ctx);await ctx.cancelAssignment('fixture',{textContent:'Cancel'});
  assert.equal(rpcCalls[0].name,'cancel_car_concierge_assignment');
  assert.equal(rpcCalls[0].args.p_reason,'Internal test cancellation');
  ctx.prompt=()=> ' ';await ctx.cancelAssignment('fixture',{textContent:'Cancel'});assert.equal(rpcCalls.length,1);
  return {passed:3,checks:['Delivery error preserves successful assignment acceptance','Cancellation uses the authorized RPC and trimmed reason','Empty cancellation reason sends no request']};
}
