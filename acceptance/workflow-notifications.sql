-- Forward-only delivery. This does not backfill or send historical notifications.
create table public.portal_workflow_notifications (
 id uuid primary key default gen_random_uuid(),
 assignment_id uuid not null references public.car_concierge_assignments(id),
 cost_id uuid references public.car_concierge_costs(id),
 notification_type text not null check(notification_type in ('assignment_completed','additional_cost_submitted')),
 dedup_key text not null unique,
 recipient_email text not null,
 email_subject text not null,
 payload jsonb not null,
 status text not null default 'pending' check(status in ('pending','processing','sent','error','failed')),
 attempt_count integer not null default 0,
 available_at timestamptz not null default now(),
 lease_token uuid,
 lease_until timestamptz,
 last_error text,
 created_at timestamptz not null default now(),
 sent_at timestamptz
);
alter table public.portal_workflow_notifications enable row level security;
revoke all on public.portal_workflow_notifications from anon,authenticated;
grant select on public.portal_workflow_notifications to authenticated;
grant all on public.portal_workflow_notifications to service_role;
create policy "Director reviews workflow delivery" on public.portal_workflow_notifications
 for select to authenticated using(public.portal_actor_has_role('client_services_director'));
create index portal_workflow_delivery_ready on public.portal_workflow_notifications(available_at,created_at)
 where status in ('pending','error','processing');
create index portal_workflow_delivery_assignment on public.portal_workflow_notifications(assignment_id);
create index portal_workflow_delivery_cost on public.portal_workflow_notifications(cost_id) where cost_id is not null;

create function public.queue_portal_workflow_notification() returns trigger
language plpgsql security definer set search_path='' as $$
declare a public.car_concierge_assignments; d public.profiles; c public.profiles;
 details jsonb; body jsonb; kind text; source_key text; subject text; cost uuid; recipient record;
begin
 if tg_table_name='car_concierge_assignments' then
   if new.status<>'completed' or old.status='completed' or new.is_deleted then return new;end if;
   a:=new;kind:='assignment_completed';source_key:=a.id::text;
   select to_jsonb(x) into details from public.car_concierge_assignment_completion x where x.assignment_id=a.id;
 else
   if new.request_source<>'contractor_request' or new.status<>'pending' then return new;end if;
   select * into a from public.car_concierge_assignments where id=new.assignment_id;
   if a.is_deleted then return new;end if;
   kind:='additional_cost_submitted';cost:=new.id;source_key:=cost::text;
 end if;
 select * into d from public.profiles where id=a.client_services_director_profile_id and active and archived_at is null;
 if d.id is null or not public.has_portal_role(d.id,'client_services_director') then
   select p.* into d from public.profiles p where p.active and p.archived_at is null and public.has_portal_role(p.id,'client_services_director') order by p.id limit 1;
 end if;
 if d.id is null or nullif(btrim(d.email),'') is null then raise exception 'Configure an active Director of Operations email before submitting this workflow.';end if;
 select * into c from public.profiles where id=a.concierge_id;
 subject:=case when kind='assignment_completed' then 'iAutoAgent assignment completed #' else 'iAutoAgent additional cost submitted #' end||a.assignment_number;
 body:=jsonb_build_object('assignment_id',a.id,'assignment_number',a.assignment_number,'assignment_type',a.assignment_type_code,'vehicle',a.vehicle,'car_concierge_name',c.full_name,'completed_at',a.ended_at,'completion_details',coalesce(details,'{}'::jsonb));
 if kind='additional_cost_submitted' then
   body:=body||jsonb_build_object('cost_id',new.id,'amount',new.amount,'description',new.description,'notes',new.notes,'submitted_at',new.submitted_at);
 end if;
 for recipient in
   select lower(d.email) as email
   union
   select lower(l.email) from public.car_concierge_listing_agents l where kind='assignment_completed' and l.id=a.listing_agent_id and l.active and nullif(btrim(l.email),'') is not null
 loop
   insert into public.portal_workflow_notifications(assignment_id,cost_id,notification_type,dedup_key,recipient_email,email_subject,payload)
   values(a.id,cost,kind,kind||':'||source_key||':'||recipient.email,recipient.email,subject,body)
   on conflict(dedup_key) do nothing;
 end loop;
 return new;
end $$;
revoke all on function public.queue_portal_workflow_notification() from public,anon,authenticated;
create trigger queue_assignment_completion_delivery after update of status on public.car_concierge_assignments
 for each row execute function public.queue_portal_workflow_notification();
create trigger queue_additional_cost_delivery after insert on public.car_concierge_costs
 for each row execute function public.queue_portal_workflow_notification();

create function public.claim_portal_workflow_notifications(p_assignment_id uuid default null,p_limit integer default 10)
returns setof public.portal_workflow_notifications language sql security definer set search_path='' as $$
 with candidates as (
 select id from public.portal_workflow_notifications
 where ((status in ('pending','error') and available_at<=now()) or (status='processing' and lease_until<now()))
 and attempt_count<8 and (p_assignment_id is null or assignment_id=p_assignment_id)
 order by created_at for update skip locked limit least(greatest(p_limit,1),20)
 ) update public.portal_workflow_notifications n set status='processing',attempt_count=n.attempt_count+1,
 lease_token=gen_random_uuid(),lease_until=now()+interval '5 minutes'
 from candidates c where n.id=c.id returning n.*;
$$;
revoke all on function public.claim_portal_workflow_notifications(uuid,integer) from public,anon,authenticated;
grant execute on function public.claim_portal_workflow_notifications(uuid,integer) to service_role;

create function public.finish_portal_workflow_notification(p_id uuid,p_lease_token uuid,p_success boolean,p_error text default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare n public.portal_workflow_notifications; aggregate_status text;
begin
 select * into n from public.portal_workflow_notifications where id=p_id for update;
 if not found or n.status<>'processing' or n.lease_token is distinct from p_lease_token then return false;end if;
 update public.portal_workflow_notifications set
 status=case when p_success then 'sent' when attempt_count>=8 then 'failed' else 'error' end,
 sent_at=case when p_success then now() else null end,
 last_error=case when p_success then null else left(coalesce(p_error,'Delivery failed'),2000) end,
 available_at=now()+make_interval(secs=>least(3600,(30*power(2,least(n.attempt_count,7)))::integer)),
 lease_token=null,lease_until=null where id=n.id;
 if n.notification_type='assignment_completed' then
   select case when bool_and(status='sent') then 'sent' when bool_or(status='sent') then 'partial_error' else 'error' end into aggregate_status
   from public.portal_workflow_notifications where assignment_id=n.assignment_id and notification_type='assignment_completed';
   update public.car_concierge_assignments set completion_notification_status=aggregate_status,
   completion_notification_sent_at=case when aggregate_status='sent' then now() else null end,
   completion_notification_error=case when aggregate_status='sent' then null else p_error end,
   completion_notification_attempt_count=greatest(completion_notification_attempt_count,n.attempt_count),
   completion_notification_last_attempt_at=now() where id=n.assignment_id;
 end if;
 return true;
end $$;
revoke all on function public.finish_portal_workflow_notification(uuid,uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.finish_portal_workflow_notification(uuid,uuid,boolean,text) to service_role;
