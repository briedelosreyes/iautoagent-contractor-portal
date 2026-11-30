import fs from 'node:fs/promises';
import vm from 'node:vm';
import {stripTypeScriptTypes} from 'node:module';
import assert from 'node:assert/strict';
export async function verifyWorkflowWorker(path){
 const source=await fs.readFile(path,'utf8');
 const js=stripTypeScriptTypes(source.replace('export async function handler','async function handler'),{mode:'strip'});
 const env={SUPABASE_URL:'https://fixture.invalid',SUPABASE_SERVICE_ROLE_KEY:'fixture-key',GOOGLE_CALENDAR_SYNC_SECRET:'fixture-secret',GOOGLE_CALENDAR_WEB_APP_URL:'https://mail.fixture.invalid'};
 let sent=0;let owner='other';let deliveryStatus='error';
 const context={console,Request,Response,AbortSignal,Deno:{env:{get:key=>env[key]},serve(){}},fetch:async url=>{
  if(String(url).endsWith('/auth/v1/user'))return Response.json({id:'caller'});
  if(String(url).includes('/profiles?'))return Response.json([{id:'caller',active:true,archived_at:null}]);
  if(String(url).includes('/car_concierge_assignments?'))return Response.json([{id:'00000000-0000-0000-0000-000000000001',concierge_id:owner,is_deleted:false}]);
  if(String(url).includes('/profile_roles?'))return Response.json([]);
  if(String(url).includes('rpc/claim_portal_workflow_notifications'))return Response.json([]);
  if(String(url).includes('/portal_workflow_notifications?'))return Response.json([{status:deliveryStatus}]);
  sent++;throw Error('Unexpected delivery');
 }};
 vm.createContext(context);vm.runInContext(js,context);
 const request=body=>new Request('https://fixture.invalid',{method:'POST',headers:{Authorization:'Bearer fixture','Content-Type':'application/json'},body:JSON.stringify(body)});
 const id='00000000-0000-0000-0000-000000000001';
 assert.equal((await context.handler(new Request('https://fixture.invalid',{method:'POST',body:'{}'}))).status,401);
 assert.equal((await context.handler(request({assignment_id:id}))).status,403);
 owner='caller';
 const pending=await (await context.handler(request({assignment_id:id}))).json();
 assert.equal(pending.ok,true);assert.equal(pending.delivery_complete,false);
 deliveryStatus='sent';
 const done=await (await context.handler(request({assignment_id:id}))).json();
 assert.equal(done.delivery_complete,true);
 assert.equal(sent,0);
 return {passed:4,checks:['Anonymous caller rejected','Unrelated account rejected','Backoff is reported as pending, not delivered','Sent state is reported accurately without a second email']};
}
