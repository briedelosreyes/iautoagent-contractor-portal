CREATE OR REPLACE FUNCTION public.enforce_car_concierge_assignment_state_machine()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
    v_old_status text := lower(coalesce(old.status, ''));
    v_new_status text := lower(coalesce(new.status, ''));
begin
    -- Archived assignments are protected by Query 36B.
    -- Do not interfere with the one-time active -> archived update.
    if old.is_deleted = false and new.is_deleted = true then
        return new;
    end if;

    -- Normalize empty status values.
    if v_new_status = '' then
        raise exception 'Assignment status is required.';
    end if;

    -- --------------------------------------------------------
    -- Automatically synchronize timestamps and statuses.
    -- --------------------------------------------------------

    -- Starting an accepted assignment by setting started_at
    -- automatically moves it into in_progress.
    if old.started_at is null
       and new.started_at is not null
       and v_old_status = 'accepted'
       and v_new_status = 'accepted' then
        new.status := 'in_progress';
        v_new_status := 'in_progress';
    end if;

    -- Moving an accepted assignment into in_progress automatically
    -- supplies the start timestamp when the caller omitted it.
    if v_old_status = 'accepted'
       and v_new_status = 'in_progress'
       and new.started_at is null then
        new.started_at := now();
    end if;

    -- Ending an in-progress assignment by setting ended_at
    -- automatically moves it into completed.
    if old.ended_at is null
       and new.ended_at is not null
       and v_old_status = 'in_progress'
       and v_new_status = 'in_progress' then
        new.status := 'completed';
        v_new_status := 'completed';
    end if;

    -- Moving an in-progress assignment into completed automatically
    -- supplies the end timestamp when the caller omitted it.
    if v_old_status = 'in_progress'
       and v_new_status = 'completed'
       and new.ended_at is null then
        new.ended_at := now();
    end if;

    -- Refresh after any automatic normalization.
    v_new_status := lower(coalesce(new.status, ''));

    -- --------------------------------------------------------
    -- Validate status transitions.
    -- Same-status updates remain permitted.
    -- --------------------------------------------------------

    if v_new_status is distinct from v_old_status then
        if not (
            (v_old_status = 'draft'
                and v_new_status in ('pending_acceptance', 'cancelled'))

            or

            (v_old_status = 'pending_acceptance'
                and v_new_status in (
                    'accepted',
                    'declined_reassignment_required',
                    'cancelled'
                ))

            or

            (v_old_status = 'declined_reassignment_required'
                and v_new_status in ('pending_acceptance', 'cancelled'))

            or

            (v_old_status = 'accepted'
                and v_new_status in ('in_progress', 'cancelled'))

            or

            (v_old_status = 'in_progress'
                and v_new_status = 'completed')

            or

            (v_old_status = 'completed'
                and v_new_status = 'paid')
        ) then
            raise exception
                'Invalid assignment status transition: % -> %.',
                old.status,
                new.status;
        end if;
    end if;

    -- --------------------------------------------------------
    -- Enforce timestamp/status consistency.
    -- --------------------------------------------------------

    if v_new_status in (
        'draft',
        'pending_acceptance',
        'declined_reassignment_required',
        'accepted',
        'cancelled'
    ) and new.started_at is not null then
        raise exception
            'Assignment status % cannot have a started_at timestamp.',
            new.status;
    end if;

    if v_new_status in ('in_progress', 'completed', 'paid')
       and new.started_at is null then
        raise exception
            'Assignment status % requires started_at.',
            new.status;
    end if;

    if v_new_status in (
        'draft',
        'pending_acceptance',
        'declined_reassignment_required',
        'accepted',
        'in_progress',
        'cancelled'
    ) and new.ended_at is not null then
        raise exception
            'Assignment status % cannot have an ended_at timestamp.',
            new.status;
    end if;

    if v_new_status in ('completed', 'paid')
       and new.ended_at is null then
        raise exception
            'Assignment status % requires ended_at.',
            new.status;
    end if;

    if new.ended_at is not null
       and new.started_at is null then
        raise exception
            'ended_at cannot be populated without started_at.';
    end if;

    if new.ended_at is not null
       and new.started_at is not null
       and new.ended_at < new.started_at then
        raise exception
            'ended_at cannot be earlier than started_at.';
    end if;

    -- Paid is terminal.
    if v_old_status = 'paid'
       and (
           v_new_status is distinct from v_old_status
           or new.started_at is distinct from old.started_at
           or new.ended_at is distinct from old.ended_at
       ) then
        raise exception
            'Paid assignments are lifecycle-locked.';
    end if;

    return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.cancel_car_concierge_assignment(p_assignment_id uuid,p_reason text)
RETURNS public.car_concierge_assignments LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
declare a public.car_concierge_assignments; actor uuid:=auth.uid(); director boolean;
begin
if actor is null then raise exception 'You must be signed in.'; end if;
if nullif(btrim(p_reason),'') is null then raise exception 'A cancellation reason is required.'; end if;
select * into a from public.car_concierge_assignments where id=p_assignment_id for update;
if not found or a.is_deleted then raise exception 'The assignment could not be found.'; end if;
director:=public.has_portal_role(actor,'client_services_director');
if not (director or (public.has_portal_role(actor,'listing_agent') and a.assignment_type_code='showing' and a.scheduled_by_profile_id=actor)) then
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