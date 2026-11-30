// Authenticated delivery of immutable notification snapshots. No historical backfill.
const JSON_HEADERS={'Access-Control-Allow-Methods':'POST, OPTIONS','Content-Type':'application/json','Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'authorization,apikey,content-type,x-client-info,x-portal-worker-secret'};
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers:JSON_HEADERS});
const required=(name:string)=>{const value=Deno.env.get(name);if(!value)throw Error(`Missing ${name}`);return value;};
async function rest(path:string,method='GET',body?:unknown){
 const key=required('SUPABASE_SERVICE_ROLE_KEY');
 const response=await fetch(required('SUPABASE_URL')+'/rest/v1/'+path,{method,headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},body:body===undefined?undefined:JSON.stringify(body)});
 const text=await response.text();if(!response.ok)throw Error(`Database request failed (${response.status})`);return text?JSON.parse(text):null;
}
export async function handler(req:Request):Promise<Response>{
 if(req.method==='OPTIONS')return new Response('ok',{headers:JSON_HEADERS});
 if(req.method!=='POST')return reply({ok:false,error:'Use POST'},405);
 try{
  const body=await req.json().catch(()=>({}));
  const secret=required('GOOGLE_CALENDAR_SYNC_SECRET');
  const trusted=req.headers.get('x-portal-worker-secret')===secret;
  let assignmentId:string|null=null;
  if(!trusted){
   const authorization=req.headers.get('authorization')||'';
   if(!authorization.startsWith('Bearer '))return reply({ok:false,error:'Sign in required'},401);
   const auth=await fetch(required('SUPABASE_URL')+'/auth/v1/user',{headers:{Authorization:authorization,apikey:required('SUPABASE_SERVICE_ROLE_KEY')}});
   if(!auth.ok)return reply({ok:false,error:'Sign in required'},401);
   const user=await auth.json();
   assignmentId=String(body.assignment_id||'');
   if(!/^[0-9a-f-]{36}$/i.test(assignmentId))return reply({ok:false,error:'An assignment is required'},400);
   const [profiles,assignments,roles]=await Promise.all([
    rest('profiles?select=id,active,archived_at&id=eq.'+encodeURIComponent(user.id)),
    rest('car_concierge_assignments?select=id,concierge_id,is_deleted&id=eq.'+encodeURIComponent(assignmentId)),
    rest('profile_roles?select=role_code&active=eq.true&profile_id=eq.'+encodeURIComponent(user.id))
   ]);
   if(!profiles[0]?.active||profiles[0]?.archived_at||!assignments[0]||assignments[0].is_deleted)return reply({ok:false,error:'Not authorized'},403);
   if(assignments[0].concierge_id!==user.id&&!roles.some((r:any)=>r.role_code==='client_services_director'))return reply({ok:false,error:'Not authorized'},403);
  }else if(body.assignment_id){
   assignmentId=String(body.assignment_id);
   if(!/^[0-9a-f-]{36}$/i.test(assignmentId))return reply({ok:false,error:'Invalid assignment'},400);
  }
  const jobs=await rest('rpc/claim_portal_workflow_notifications','POST',{p_assignment_id:assignmentId,p_limit:10});
  const results=[];
  for(const job of jobs){
   let success=false,error:string|null=null;
   try{
    const response=await fetch(required('GOOGLE_CALENDAR_WEB_APP_URL'),{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({...job.payload,secret,operation:'send_notification',notification_id:job.id,notification_type:job.notification_type,recipient_email:job.recipient_email,email_subject:job.email_subject}),signal:AbortSignal.timeout(45000)});
    const delivery=await response.json();
    if(!response.ok||delivery.ok!==true||delivery.sent!==true)throw Error(delivery.error||'Mail integration did not confirm delivery');
    success=true;
   }catch(e){error=e instanceof Error?e.message:String(e);}
   const recorded=await rest('rpc/finish_portal_workflow_notification','POST',{p_id:job.id,p_lease_token:job.lease_token,p_success:success,p_error:error});
   results.push({id:job.id,sent:success,recorded,error});
  }
  const statuses=assignmentId?await rest('portal_workflow_notifications?select=status&assignment_id=eq.'+encodeURIComponent(assignmentId)):null;
  const deliveryComplete=statuses?statuses.length>0&&statuses.every((n:any)=>n.status==='sent'):null;
  return reply({ok:results.every(x=>x.sent&&x.recorded),processed:results.length,delivery_complete:deliveryComplete,results});
 }catch(e){console.error('Workflow delivery failed',e instanceof Error?e.message:String(e));return reply({ok:false,error:'Workflow delivery could not be completed; queued records remain available for retry.'},500);}
}
Deno.serve(handler);
