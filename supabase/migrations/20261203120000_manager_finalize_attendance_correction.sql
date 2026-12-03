-- Manager/owner directly edits an employee's pending attendance correction and finalizes it.
create or replace function public.manager_finalize_attendance_request(
  p_request_id uuid,
  p_check_in timestamptz,
  p_check_out timestamptz,
  p_review_reason text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor text := public._require_admin();
  v_request public.attendance_correction_requests%rowtype;
  v_old public.attendance_records%rowtype;
  v_new public.attendance_records%rowtype;
begin
  if p_check_in is null then raise exception 'check_in_required'; end if;
  if length(btrim(coalesce(p_review_reason, ''))) < 3 then
    raise exception 'review_reason_required';
  end if;
  if length(btrim(p_review_reason)) > 500 then
    raise exception 'review_reason_too_long';
  end if;
  if p_check_in > now() + interval '5 minutes'
     or (p_check_out is not null and p_check_out > now() + interval '5 minutes') then
    raise exception 'attendance_time_in_future';
  end if;
  if p_check_out is not null and p_check_out <= p_check_in then
    raise exception 'invalid_time_range';
  end if;

  select * into v_request
  from public.attendance_correction_requests cr
  where cr.id = p_request_id
  for update;

  if not found then raise exception 'correction_request_not_found'; end if;
  if v_request.status <> 'pending' then raise exception 'correction_request_already_reviewed'; end if;
  if v_request.record_id is null then raise exception 'attendance_record_missing'; end if;

  select * into v_old
  from public.attendance_records a
  where a.id = v_request.record_id
    and a.employee_id = v_request.employee_id
  for update;

  if not found then raise exception 'attendance_record_missing'; end if;

  -- This workflow edits the times of the existing attendance day, not the attendance date.
  if (p_check_in at time zone 'Asia/Tehran')::date <>
     (v_old.check_in at time zone 'Asia/Tehran')::date then
    raise exception 'attendance_date_cannot_change';
  end if;
  if p_check_out is not null and
     (p_check_out at time zone 'Asia/Tehran')::date <>
     (v_old.check_in at time zone 'Asia/Tehran')::date then
    raise exception 'attendance_date_cannot_change';
  end if;

  update public.attendance_records
  set check_in = p_check_in,
      check_out = p_check_out,
      edited = true,
      needs_review = case when p_check_out is not null then false else needs_review end
  where id = v_request.record_id
  returning * into v_new;

  insert into public.audit_log(
    admin_email, action, employee_id, record_id, old_data, new_data, reason
  )
  values (
    v_actor, 'finalize_attendance_correction',
    v_request.employee_id, v_request.record_id,
    to_jsonb(v_old), to_jsonb(v_new),
    'Employee request: ' || v_request.reason || ' | Final review: ' || btrim(p_review_reason)
  );

  update public.attendance_correction_requests
  set requested_check_in = p_check_in,
      requested_check_out = p_check_out,
      status = 'approved',
      reviewed_by = v_actor,
      reviewed_at = now(),
      review_reason = btrim(p_review_reason)
  where id = p_request_id;

  return true;
end;
$$;

revoke all on function public.manager_finalize_attendance_request(uuid,timestamptz,timestamptz,text) from public, anon;
grant execute on function public.manager_finalize_attendance_request(uuid,timestamptz,timestamptz,text) to authenticated;
