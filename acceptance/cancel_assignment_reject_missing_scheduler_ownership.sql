CREATE OR REPLACE FUNCTION public.cancel_car_concierge_assignment(p_assignment_id uuid,p_reason text)
RETURNS public.car_concierge_assignments LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
declare a public.car_concierge_assignments; actor uuid:=auth.uid(); director boolean;
begin
if actor is null then raise exception 'You must be signed in.'; end if;
if nullif(btrim(p_reason),'') is null then raise exception 'A cancellation reason is required.'; end if;
select * into a from public.car_concierge_assignments where id=p_assignment_id for update;
if not found or a.is_deleted then raise exception 'The assignment could not be found.'; end if;
director:=public.has_portal_role(actor,'client_services_director');
if not coalesce(director or (public.has_portal_role(actor,'listing_agent') and a.assignment_type_code='showing' and a.scheduled_by_profile_id=actor),false) then
raise exception 'Only the Director of Operations or the Listing Agent who booked this Showing may cancel it.' using errcode='42501';
end if;
if a.started_at is not null or a.status not in ('draft','pending_acceptance','declined_reassignment_required','accepted') then raise exception 'Only an unstarted assignment can be cancelled.'; end if;
update public.car_concierge_assignments set status='cancelled',cancelled_at=now(),cancelled_by_profile_id=actor,cancellation_reason=btrim(p_reason),cancellation_source=case when director then 'client_services_director' else 'listing_agent' end where id=p_assignment_id returning * into a;
update public.car_concierge_assignment_appointments set
client_calendar_sync_status=case when client_google_event_id is not null then 'pending_cancel' else client_calendar_sync_status end,
concierge_calendar_sync_status=case when concierge_google_event_id is not null then 'pending_cancel' else concierge_calendar_sync_status end
where assignment_id=p_assignment_id;
return a;
end $$;
REVOKE ALL ON FUNCTION public.cancel_car_concierge_assignment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cancel_car_concierge_assignment(uuid,text) TO authenticated,service_role;