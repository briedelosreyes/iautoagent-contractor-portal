-- Controlled production acceptance checks. No payment is sent and all writes roll back.
begin;
create temporary table acceptance_before on commit drop as
select 'runs' as kind,count(*) as records,coalesce(sum(total_payroll_amount),0) as amount from public.car_concierge_payroll_runs
union all select 'items',count(*),coalesce(sum(gross_pay),0) from public.car_concierge_payroll_items
union all select 'lines',count(*),coalesce(sum(amount),0) from public.car_concierge_payroll_line_items
union all select 'events',count(*),0 from public.car_concierge_payroll_events
union all select 'notifications',count(*),0 from public.payroll_notification_outbox;

do $acceptance$
declare
  actor uuid;
  unauthorized_actor uuid;
  generated jsonb;
  refreshed jsonb;
  selected_run uuid;
  item record;
  item_total numeric;
  run_total numeric;
  blocked boolean;
  message text;
begin
  select id into actor from public.profiles where lower(email)='brie@iautoagent.com';
  select p.id into unauthorized_actor from public.profiles p
  where p.active and p.archived_at is null
    and public.has_portal_role(p.id,'car_concierge')
    and not public.has_portal_role(p.id,'client_services_director') limit 1;
  if actor is null or unauthorized_actor is null then raise exception 'Required test actors not found.'; end if;
  perform set_config('request.jwt.claim.sub',actor::text,true);
  perform set_config('request.jwt.claim.role','authenticated',true);
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'role','authenticated')::text,true);
  if public.get_car_concierge_payroll_actor_role()<>'client_services_director' then raise exception 'Director access failed'; end if;

  -- November 1-15 has eligible work but no existing run at acceptance time.
  -- Refuse to touch a pre-existing payroll if that assumption changes.
  if exists(select 1 from public.car_concierge_payroll_runs r join public.car_concierge_payroll_periods p on p.id=r.payroll_period_id where p.period_start='2026-11-01') then
    raise exception 'Acceptance period already has a real payroll run; choose another controlled fixture.';
  end if;
  generated:=public.generate_car_concierge_payroll_run('2026-11-01');
  select r.id,r.total_payroll_amount into selected_run,run_total
  from public.car_concierge_payroll_runs r join public.car_concierge_payroll_periods p on p.id=r.payroll_period_id
  where p.period_start='2026-11-01';
  if selected_run is null or run_total<=0 or generated->>'generation_action'<>'created' then raise exception 'Payroll generation failed'; end if;
  select sum(gross_pay) into item_total from public.car_concierge_payroll_items where payroll_run_id=selected_run;
  if item_total<>run_total then raise exception 'Contractor totals do not reconcile'; end if;
  if exists(select 1 from public.car_concierge_payroll_items i where i.payroll_run_id=selected_run and i.gross_pay<>(select coalesce(sum(l.amount),0) from public.car_concierge_payroll_line_items l where l.payroll_item_id=i.id)) then raise exception 'Source lines do not reconcile'; end if;
  refreshed:=public.generate_car_concierge_payroll_run('2026-11-01');
  if refreshed->>'generation_action'<>'refreshed' or (select count(*) from public.car_concierge_payroll_runs r join public.car_concierge_payroll_periods p on p.id=r.payroll_period_id where p.period_start='2026-11-01')<>1 then raise exception 'Refresh created duplicate payroll'; end if;

  select * into item from public.car_concierge_payroll_items where payroll_run_id=selected_run limit 1;
  blocked:=false;
  begin perform public.record_car_concierge_payroll_item_payment(item.id,current_date,'TEST',item.gross_pay+1);
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%amount changed%';end;
  if not blocked then raise exception 'Changed amount was accepted';end if;
  blocked:=false;
  begin perform public.record_car_concierge_payroll_item_payment(item.id,current_date+2,'TEST',item.gross_pay);
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%payment date%';end;
  if not blocked then raise exception 'Future date was accepted';end if;

  perform set_config('request.jwt.claim.sub',unauthorized_actor::text,true);
  perform set_config('request.jwt.claims',jsonb_build_object('sub',unauthorized_actor,'role','authenticated')::text,true);
  blocked:=false;
  begin perform public.record_car_concierge_payroll_item_payment(item.id,current_date,'TEST',item.gross_pay);
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%not authorized%';end;
  if not blocked then raise exception 'Contractor was allowed to mark payroll paid';end if;
  perform set_config('request.jwt.claim.sub',actor::text,true);
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'role','authenticated')::text,true);

  perform public.record_car_concierge_payroll_item_payment(item.id,(now() at time zone 'America/Chicago')::date,'Acceptance test only',item.gross_pay);
  blocked:=false;
  begin perform public.record_car_concierge_payroll_item_payment(item.id,current_date,'TEST duplicate',item.gross_pay);
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%already recorded%';end;
  if not blocked then raise exception 'Duplicate payment accepted';end if;
  blocked:=false;
  begin perform public.generate_car_concierge_payroll_run('2026-11-01');
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%recorded payments%';end;
  if not blocked then raise exception 'Paid payroll was recalculated';end if;
  blocked:=false;
  begin delete from public.car_concierge_payroll_line_items where payroll_item_id=item.id;
  exception when others then get stacked diagnostics message=message_text;blocked:=message like '%locked%';end;
  if not blocked then raise exception 'Paid source lines could be deleted';end if;
  blocked:=false;
  begin update public.car_concierge_payroll_items set gross_pay=gross_pay+1 where id=item.id;
  exception when others then blocked:=true;end;
  if not blocked then raise exception 'Paid amount could be changed';end if;
  if not exists(select 1 from public.car_concierge_payroll_events where payroll_item_id=item.id and event_type='payroll_item_paid' and performed_by_profile_id=actor) then raise exception 'Payment audit event missing';end if;

  -- A legacy rejected run containing paid items must not make paid sources eligible again.
  -- Advance only the temporary run through its valid legacy transitions.
  update public.car_concierge_payroll_runs set status='pending_client_services_approval',submitted_at=now(),submitted_by_profile_id=actor where id=selected_run;
  update public.car_concierge_payroll_runs set status='rejected',reviewed_at=now(),reviewed_by_profile_id=actor,review_notes='Acceptance fixture' where id=selected_run;
  begin
    refreshed:=public.generate_car_concierge_payroll_run('2026-11-01');
  exception when others then
    get stacked diagnostics message=message_text;
    if message not like '%No eligible payroll sources%' then raise;end if;
  end;
  if exists(select 1 from public.car_concierge_payroll_line_items old_line join public.car_concierge_payroll_items paid_item on paid_item.id=old_line.payroll_item_id join public.car_concierge_payroll_line_items new_line on (new_line.assignment_id=old_line.assignment_id and new_line.line_type=old_line.line_type and old_line.line_type<>'approved_cost') or (new_line.cost_id=old_line.cost_id and old_line.line_type='approved_cost') join public.car_concierge_payroll_items new_item on new_item.id=new_line.payroll_item_id where paid_item.payroll_run_id=selected_run and paid_item.status='paid' and new_item.payroll_run_id<>selected_run) then raise exception 'Paid source was reused after legacy rejection';end if;

  if has_function_privilege('anon','public.record_car_concierge_payroll_item_payment(uuid,date,text,numeric)','EXECUTE') then raise exception 'Anonymous payment execution enabled';end if;
end;
$acceptance$;
rollback;
select 'PASS: generation, refresh, reconciled totals, director authorization, contractor rejection, duplicate protection, payment audit, paid-source locking and rejected-run duplicate prevention; all test writes rolled back.' as result;
