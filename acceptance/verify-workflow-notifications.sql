-- All fixtures and queued work are uncommitted and rolled back. No emails or payments.
begin;
do $test$
declare
 director uuid; concierge uuid; other_concierge uuid; agent uuid;
 a uuid; b uuid; c uuid; k uuid; run public.commission_runs; item public.commission_items;
 blocked boolean; n integer; result jsonb; delivery record; deliveries integer:=0;
begin
 select id into director from public.profiles where lower(email)='brie@iautoagent.com';
 select id into concierge from public.profiles where active and archived_at is null and public.has_portal_role(id,'car_concierge') order by id limit 1;
 select id into other_concierge from public.profiles where active and archived_at is null and public.has_portal_role(id,'car_concierge') and id<>concierge order by id limit 1;
 perform set_config('request.jwt.claim.sub',director::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',director,'role','authenticated')::text,true);
 insert into public.car_concierge_assignments(title,concierge_id,assignment_type_code,status,hourly_rate,created_by,scheduled_by_profile_id,client_services_director_profile_id,scheduled_start_at,scheduled_end_at)
 values('Acceptance fixture',concierge,'photos_video','draft',20,director,director,director,now()+interval '30 minutes',now()+interval '60 minutes') returning id into a;
 update public.car_concierge_assignments set status='pending_acceptance',request_version=1 where id=a;
 perform set_config('request.jwt.claim.sub',other_concierge::text,true);
 blocked:=false;
 begin perform public.accept_car_concierge_assignment(a,1); exception when others then blocked:=true; end;
 if not blocked then raise exception 'Wrong concierge accepted assignment'; end if;
 perform set_config('request.jwt.claim.sub',concierge::text,true);
 blocked:=false;
 begin perform public.accept_car_concierge_assignment(a,0); exception when others then blocked:=true; end;
 if not blocked then raise exception 'Stale request accepted'; end if;
 result:=public.accept_car_concierge_assignment(a,1);
 if result->>'status'<>'accepted' then raise exception 'Acceptance failed';end if;
 blocked:=false;
 begin perform public.start_assignment(a,null,null,null);exception when others then blocked:=true;end;
 if not blocked then raise exception 'Missing location accepted';end if;
 perform public.start_assignment(a,38.6,-90.2,10);
 blocked:=false;
 begin perform public.end_assignment(a,38.6,-90.2,10);exception when others then blocked:=true;end;
 if not blocked then raise exception 'Missing vehicle ratings accepted';end if;
 update public.car_concierge_assignment_completion set interior_rating=4,exterior_rating=4,front_tires_rating=4,rear_tires_rating=4,interior_notes='Fixture',exterior_notes='Fixture',front_tires_notes='Fixture',rear_tires_notes='Fixture' where assignment_id=a;
 perform public.end_assignment(a,38.6,-90.2,10);
 if not exists(select 1 from public.car_concierge_assignments where id=a and status='completed' and completion_notification_status='pending') then raise exception 'Completion state or notification tracking failed';end if;
 if (select count(*) from public.car_concierge_assignment_locations where assignment_id=a)<>2 then raise exception 'GPS audit missing';end if;
 select id into k from public.request_additional_amount(a,'Acceptance expense',12.50,'Rollback only');
 blocked:=false;
 begin perform public.review_additional_amount(k,'approved','Unauthorized');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Concierge approved own expense';end if;
 perform set_config('request.jwt.claim.sub',director::text,true);
 perform public.review_additional_amount(k,'approved','Acceptance only');
 if not exists(select 1 from public.car_concierge_costs where id=k and status='approved' and approved_amount=12.50 and approved_by=director) then raise exception 'Approved cost mismatch';end if;
 blocked:=false;
 begin perform public.review_additional_amount(k,'denied','Duplicate review');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Duplicate expense review accepted';end if;

 -- Creation validation, decline explanation, reassignment, archive; no requests sent.
 perform set_config('request.jwt.claim.sub',director::text,true);
 insert into public.car_concierge_assignments(title,vehicle,concierge_id,assignment_type_code,status,hourly_rate,created_by,scheduled_by_profile_id,client_services_director_profile_id)
 values('Acceptance request fixture','2026 Internal Test',concierge,'photos_video','draft',20,director,director,director) returning id into c;
 blocked:=false;
 begin perform public.request_car_concierge_acceptance(c);exception when others then blocked:=true;end;
 if not blocked then raise exception 'Missing appointment accepted';end if;
 insert into public.car_concierge_assignment_appointments(assignment_id,appointment_type,sequence_number,scheduled_start_at,scheduled_end_at,location,contact_role,contact_name,contact_phone,contact_email,client_event_title,client_event_organizer_type,client_event_organizer_profile_id,client_event_organizer_calendar_id)
 values(c,'photos_video',1,now()+interval '1 day',now()+interval '25 hours','Internal fixture','seller','Internal fixture','555-0100','fixture@example.invalid','Acceptance fixture','admin',director,'primary');
 result:=public.request_car_concierge_acceptance(c);
 select request_version into n from public.car_concierge_assignments where id=c;
 perform set_config('request.jwt.claim.sub',concierge::text,true);
 blocked:=false;
 begin perform public.decline_car_concierge_assignment(c,n,'short');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Empty decline reason accepted';end if;
 perform public.decline_car_concierge_assignment(c,n,'Prior internal fixture appointment');
 if not exists(select 1 from public.car_concierge_assignments where id=c and status='declined_reassignment_required') then raise exception 'Decline state missing';end if;
 perform set_config('request.jwt.claim.sub',director::text,true);
 result:=public.reassign_car_concierge_assignment(c,other_concierge);
 if not exists(select 1 from public.car_concierge_assignments where id=c and concierge_id=other_concierge and status='pending_acceptance' and request_version=n+1) then raise exception 'Reassignment failed';end if;
 perform public.archive_car_concierge_assignment(c,director,'Rollback only mistaken assignment');
 if not exists(select 1 from public.car_concierge_assignments where id=c and is_deleted and deleted_by_profile_id=director) then raise exception 'Archive audit missing';end if;

 -- Cancellation boundaries, including an accepted assignment.
 for n in 1..3 loop
 insert into public.car_concierge_assignments(title,concierge_id,assignment_type_code,status,hourly_rate,created_by,scheduled_by_profile_id,scheduled_start_at,scheduled_end_at)
 values('Cancellation fixture',concierge,'photos_video','draft',20,director,director,now()+case n when 1 then interval '59 minutes' when 2 then interval '60 minutes' else interval '-1 minute' end,now()+interval '90 minutes') returning id into b;
 update public.car_concierge_assignments set status='pending_acceptance',request_version=1 where id=b;
 if n=1 then
 perform set_config('request.jwt.claim.sub',concierge::text,true);
 perform public.accept_car_concierge_assignment(b,1);
 blocked:=false;
 begin perform public.cancel_car_concierge_assignment(b,'Unauthorized');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Concierge canceled assignment';end if;
 perform set_config('request.jwt.claim.sub',director::text,true);
 end if;
 perform public.cancel_car_concierge_assignment(b,'Rollback acceptance cancellation');
 if (select cancellation_pay_eligible from public.car_concierge_assignments where id=b) is distinct from (n=1) then raise exception 'Cancellation boundary failed for case %',n;end if;
 end loop;
 -- Commission run validation and idempotency.
 run:=public.create_commission_run('2098-01-01','2098-01-15','Rollback fixture');
 if (public.create_commission_run('2098-01-01','2098-01-15','Duplicate')).id<>run.id then raise exception 'Duplicate commission run';end if;
 blocked:=false;
 begin perform public.create_commission_run('2098-02-15','2098-02-01','Invalid');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Reversed commission dates accepted';end if;
 select p.id into agent from public.profiles p where public.portal_profile_is_commission_eligible(p.id,'sell_smart') limit 1;
 if agent is null then raise exception 'No eligible commission recipient';end if;
 insert into public.commission_items(commission_run_id,agent_id,agent_category,program_code,lead_source_type,transaction_date,gross_profit,created_by)
 values(run.id,agent,'sellers_agent','sell_smart','company',current_date,1000,director) returning * into item;
 if item.commission_rate is null or item.total_commission<>round(1000*item.commission_rate/100,2) then raise exception 'Commission calculation failed';end if;
 perform set_config('request.jwt.claim.sub',concierge::text,true);
 blocked:=false;
 begin perform public.create_commission_run('2098-03-01','2098-03-15','Unauthorized');exception when others then blocked:=true;end;
 if not blocked then raise exception 'Concierge created commission run';end if;

 if (select count(*) from public.portal_workflow_notifications where assignment_id=a)<>2 then raise exception 'Completion and cost notifications not queued exactly once';end if;
 for delivery in select * from public.claim_portal_workflow_notifications(a,10) loop
   deliveries:=deliveries+1;
   if public.finish_portal_workflow_notification(delivery.id,gen_random_uuid(),true,null) then raise exception 'Stale notification lease accepted';end if;
   if not public.finish_portal_workflow_notification(delivery.id,delivery.lease_token,false,'Controlled failure') then raise exception 'Failure not recorded';end if;
 end loop;
 if deliveries<>2 then raise exception 'Exclusive claiming count incorrect';end if;
 if exists(select 1 from public.claim_portal_workflow_notifications(a,10)) then raise exception 'Retry delay was bypassed';end if;
 update public.portal_workflow_notifications set available_at=now() where assignment_id=a;
 deliveries:=0;
 for delivery in select * from public.claim_portal_workflow_notifications(a,10) loop
   deliveries:=deliveries+1;
   if delivery.attempt_count<>2 then raise exception 'Retry count not retained';end if;
   if not public.finish_portal_workflow_notification(delivery.id,delivery.lease_token,true,null) then raise exception 'Successful delivery not recorded';end if;
   if public.finish_portal_workflow_notification(delivery.id,delivery.lease_token,true,null) then raise exception 'Duplicate acknowledgement accepted';end if;
 end loop;
 if deliveries<>2 or not exists(select 1 from public.car_concierge_assignments where id=a and completion_notification_status='sent') then raise exception 'Final delivery aggregation failed';end if;
 if has_function_privilege('authenticated','public.claim_portal_workflow_notifications(uuid,integer)','execute') or has_function_privilege('anon','public.finish_portal_workflow_notification(uuid,uuid,boolean,text)','execute') then raise exception 'Worker RPC exposed';end if;

end $test$;
rollback;
select 'PASS: assignment acceptance, stale/wrong actor rejection, GPS, required ratings, completion tracking, expense review, cancellation boundaries and commission generation/calculation; all fixtures rolled back' as result;
