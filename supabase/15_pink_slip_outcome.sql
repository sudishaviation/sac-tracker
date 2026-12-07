-- 15: Pink slip keeps its own record; the decision after it is entered separately ("After the pink slip").
-- Final outcome = interview result, or the decision after the pink slip.
begin;
update step_templates set fields = '[
  {"k":"result","l":"Interview result","t":"select","o":["Approved","Pink slip","Refused"]},
  {"k":"date","l":"Interview result date","t":"date"},
  {"k":"ps_info","l":"Pink slip: additional information requested","t":"check","show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_bank","l":"Pink slip: sponsor bank statements (24 months)","t":"check","show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_admin","l":"Pink slip: administrative processing","t":"check","show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_online","l":"Pink slip: online presence review (social links public)","t":"check","show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_sent","l":"Documents sent to embassy on","t":"date","show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_final","l":"After the pink slip — final decision","t":"select","o":["Waiting","Approved","Refused"],"show":{"k":"result","v":["Pink slip"]}},
  {"k":"ps_final_date","l":"Final decision date","t":"date","show":{"k":"result","v":["Pink slip"]}},
  {"k":"refusal_reason","l":"Refusal reason","t":"select","o":["214(b)","Other"],"show":[{"k":"result","v":["Refused"]},{"k":"ps_final","v":["Refused"]}]},
  {"k":"next_time","l":"What will be different next time","t":"text","show":[{"k":"result","v":["Refused"]},{"k":"ps_final","v":["Refused"]}]}
]'::jsonb
where key = 'visa_result';

-- the round history keeps the final outcome and the pink slip date
create or replace function public.admin_start_round(p_student uuid, p_type text, p_program text, p_intake int, p_reset text[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare s students; vr jsonb; iv jsonb; i20 jsonb; ri jsonb; entry jsonb; first_fresh boolean; outcome text; ps boolean;
begin
  if not is_admin() then raise exception 'NOT_ALLOWED'; end if;
  if p_type not in ('reapply','program','postpone') then raise exception 'BAD_TYPE'; end if;
  select * into s from students where id = p_student;
  if not found then raise exception 'NOT_FOUND'; end if;
  select data into vr from student_steps where student_id = p_student and step_key = 'visa_result';
  select data into iv from student_steps where student_id = p_student and step_key = 'visa_interview';
  select data into i20 from student_steps where student_id = p_student and step_key = 'i20_received';
  select data into ri from student_steps where student_id = p_student and step_key = 'i20_reissue';
  ps := coalesce(vr->>'result', '') = 'Pink slip';
  outcome := case when ps then coalesce(nullif(nullif(vr->>'ps_final', ''), 'Waiting'), 'Pink slip') else vr->>'result' end;
  entry := jsonb_strip_nulls(jsonb_build_object(
    'round', s.round, 'next', p_type, 'at', current_date,
    'program', (select short_name from programs where id = s.program_id),
    'intake', (select label from intakes where id = s.intake_id),
    'sevis_id', coalesce(nullif(ri->>'sevis_id', ''), i20->>'sevis_id'),
    'result', outcome, 'pink_slip', case when ps then vr->>'date' end,
    'reason', vr->>'refusal_reason', 'date', case when ps then vr->>'ps_final_date' else vr->>'date' end,
    'interview', iv->>'when', 'next_time', vr->>'next_time',
    'fresh_i20', 'i20_reissue' = any(p_reset)));
  first_fresh := 'i20_reissue' = any(p_reset)
    and not exists (select 1 from jsonb_array_elements(s.visa_history) e where (e->>'fresh_i20')::boolean);
  update student_steps set status = 'todo', data = '{}'::jsonb, done_at = null, updated_by = 'sac', updated_at = now()
   where student_id = p_student and step_key = any(p_reset);
  if 'doc_financial' = any(p_reset) then
    update student_steps set status = 'todo', done_at = null, data = data || '{"financial":false}'::jsonb, updated_by = 'sac', updated_at = now()
     where student_id = p_student and step_key = 'doc_transcripts';
  end if;
  if first_fresh then
    insert into student_steps (student_id, step_key, status, data, updated_by, updated_at)
      values (p_student, 'i20_reissue', 'todo', '{"waived":true}'::jsonb, 'sac', now())
      on conflict (student_id, step_key) do update set status = 'todo', data = '{"waived":true}'::jsonb, done_at = null, updated_by = 'sac', updated_at = now();
  end if;
  update students set
    round = round + 1,
    visa_attempt = visa_attempt + case when p_type = 'reapply' then 1 else 0 end,
    visa_history = visa_history || entry,
    program_id = coalesce(p_program, program_id),
    intake_id = coalesce(p_intake, intake_id),
    change_request = null,
    status = case when status in ('visa_refused','deferred') then 'active' else status end,
    last_activity_at = now()
  where id = p_student;
  insert into activity_log(student_id, actor, action) values (p_student, 'sac', 'started round ' || (s.round + 1) || ' (' || p_type || ')');
  return entry;
end $$;
commit;
