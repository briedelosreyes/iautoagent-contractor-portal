CREATE OR REPLACE FUNCTION public.claim_portal_workflow_notifications(p_assignment_id uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 10)
 RETURNS SETOF portal_workflow_notifications
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with exhausted as (update public.portal_workflow_notifications set status='failed',lease_token=null,lease_until=null,last_error=coalesce(last_error,'Delivery lease expired after the final attempt; review before resending.') where status='processing' and lease_until<now() and attempt_count>=8 returning id), candidates as (
 select id from public.portal_workflow_notifications
 where ((status in ('pending','error') and available_at<=now()) or (status='processing' and lease_until<now()))
 and attempt_count<8 and (p_assignment_id is null or assignment_id=p_assignment_id)
 order by created_at for update skip locked limit least(greatest(p_limit,1),20)
 ) update public.portal_workflow_notifications n set status='processing',attempt_count=n.attempt_count+1,
 lease_token=gen_random_uuid(),lease_until=now()+interval '5 minutes'
 from candidates c where n.id=c.id returning n.*;
$function$
;