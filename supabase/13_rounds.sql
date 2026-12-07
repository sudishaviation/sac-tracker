-- 13: "Rounds" — reapply for the visa, change program or postpone the start date.
--     Students can request a change; SAC starts a new round. Old I-20 / visa records are kept in history.
--     Visa track goes from 7 to 6 stages (visa decision moves to 6 Taxi, SAC 2nd instalment to 3 Security).
begin;

alter table public.students add column if not exists round int not null default 1;
alter table public.students add column if not exists change_request jsonb;

-- payload: rounds instead of visa attempts decide which steps show
create or replace function public._payload(sid uuid, viewer text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'viewer', viewer,
    'student', (
      select jsonb_strip_nulls(jsonb_build_object(
        'code', s.code, 'full_name', s.full_name, 'status', s.status,
        'status_reason', case when viewer='student' then s.status_reason end,
        'email', case when viewer='student' then s.email end,
        'phone', case when viewer='student' then s.phone end,
        'parent_token', case when viewer='student' then s.parent_token end,
        'ack_terms_at', s.ack_terms_at, 'ack_consent_at', s.ack_consent_at,
        'visa_type', s.visa_type, 'haa_student_id', s.haa_student_id,
        'start_date', s.start_date, 'expected_end_date', s.expected_end_date,
        'visa_attempt', s.visa_attempt, 'visa_history', s.visa_history,
        'round', s.round, 'change_request', s.change_request,
        'created_at', s.created_at))
      from students s where s.id = sid),
    'program', (select to_jsonb(p) from programs p join students s on s.program_id = p.id where s.id = sid),
    'intake',  (select to_jsonb(i) from intakes i join students s on s.intake_id = i.id where s.id = sid),
    'steps', coalesce((
      select jsonb_agg(jsonb_build_object(
        'key', t.key, 'track', t.track, 'stage', t.stage, 'sort', t.sort, 'title', t.title, 'help', t.help,
        'actor', t.actor, 'needs_verify', t.needs_verify, 'optional', t.optional, 'fields', t.fields,
        'fee_key', t.fee_key, 'depends_on', t.depends_on, 'expect_min', t.expect_min, 'expect_max', t.expect_max,
        'badge', t.badge,
        'status', coalesce(ss.status, 'todo'), 'data', coalesce(ss.data, '{}'::jsonb), 'done_at', ss.done_at)
        order by t.track, t.stage, t.sort)
      from step_templates t
      join students s on s.id = sid
      left join programs p on p.id = s.program_id
      left join student_steps ss on ss.student_id = sid and ss.step_key = t.key
      where t.active and t.partner = coalesce(p.partner, 'HAA') and coalesce(t.min_attempt, 1) <= s.round), '[]'::jsonb),
    'fees',    coalesce((select jsonb_agg(to_jsonb(f) order by f.sort) from fees f), '[]'::jsonb),
    'doctors', coalesce((select jsonb_agg(to_jsonb(d) order by d.grp, d.sort) from doctors d where d.active), '[]'::jsonb),
    'intakes', coalesce((select jsonb_agg(to_jsonb(i) order by i.start_month) from intakes i where i.active), '[]'::jsonb),
    'settings', coalesce((select jsonb_object_agg(key, value) from settings), '{}'::jsonb)
  );
$$;

-- student: ask SAC for a change (reapply / program / postpone / stop); p_type null cancels the request
create or replace function public.student_request_change(p_token text, p_type text, p_note text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare sid uuid := _session_student(p_token);
begin
  if p_type is not null and p_type not in ('reapply','program','postpone','stop') then raise exception 'NOT_ALLOWED'; end if;
  update students set change_request = case when p_type is null then null
         else jsonb_build_object('type', p_type, 'note', left(coalesce(p_note, ''), 500), 'at', now()) end,
         last_activity_at = now()
   where id = sid;
  insert into activity_log(student_id, actor, action)
    values (sid, 'student', case when p_type is null then 'cancelled change request' else 'requested change: ' || p_type end);
  return _payload(sid, 'student');
end $$;
revoke execute on function public.student_request_change(text, text, text) from public;
grant  execute on function public.student_request_change(text, text, text) to anon, authenticated;

-- admin: start a new round. Archives the current program / intake / I-20 / visa result, resets the chosen steps.
create or replace function public.admin_start_round(p_student uuid, p_type text, p_program text, p_intake int, p_reset text[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare s students; vr jsonb; iv jsonb; i20 jsonb; ri jsonb; entry jsonb; first_fresh boolean;
begin
  if not is_admin() then raise exception 'NOT_ALLOWED'; end if;
  if p_type not in ('reapply','program','postpone') then raise exception 'BAD_TYPE'; end if;
  select * into s from students where id = p_student;
  if not found then raise exception 'NOT_FOUND'; end if;
  select data into vr from student_steps where student_id = p_student and step_key = 'visa_result';
  select data into iv from student_steps where student_id = p_student and step_key = 'visa_interview';
  select data into i20 from student_steps where student_id = p_student and step_key = 'i20_received';
  select data into ri from student_steps where student_id = p_student and step_key = 'i20_reissue';
  entry := jsonb_strip_nulls(jsonb_build_object(
    'round', s.round, 'next', p_type, 'at', current_date,
    'program', (select short_name from programs where id = s.program_id),
    'intake', (select label from intakes where id = s.intake_id),
    'sevis_id', coalesce(nullif(ri->>'sevis_id', ''), i20->>'sevis_id'),
    'result', vr->>'result', 'reason', vr->>'refusal_reason', 'date', vr->>'date',
    'interview', iv->>'when', 'next_time', vr->>'next_time',
    'fresh_i20', 'i20_reissue' = any(p_reset)));
  first_fresh := 'i20_reissue' = any(p_reset)
    and not exists (select 1 from jsonb_array_elements(s.visa_history) e where (e->>'fresh_i20')::boolean);

  update student_steps set status = 'todo', data = '{}'::jsonb, done_at = null, updated_by = 'sac', updated_at = now()
   where student_id = p_student and step_key = any(p_reset);
  if first_fresh then   -- SAC asks HAA for the first fresh I-20 at no cost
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
revoke execute on function public.admin_start_round(uuid, text, text, int, text[]) from public, anon, authenticated;
grant  execute on function public.admin_start_round(uuid, text, text, int, text[]) to authenticated;
drop function if exists public.admin_start_attempt2(uuid);

-- ---------- journey layout: 6 visa stages ----------
-- 2 Check-in: COMPASS 2nd result if the 1st was not passed
update step_templates set fields = '[{"k":"result","l":"Result","t":"select","o":["Booked","Taken – awaiting result","Passed","Not passed"]},
  {"k":"result2","l":"2nd test result","t":"select","o":["Booked","Taken – awaiting result","Passed","Not passed"],"show":{"k":"result","v":["Not passed"]}}]'::jsonb
where key = 'compass';

-- 3 Security: HAA application, HAA fees (one step, three ticks), SAC 1st and 2nd instalments
update step_templates set title = 'HAA application submitted & portals active', fee_key = null,
  fields = '[{"k":"submitted","l":"Application submitted","t":"check"},{"k":"portals","l":"Student portal, payment portal & HAA email active","t":"check"}]'::jsonb
where key = 'haa_application';
update step_templates set stage = 3, sort = 2, title = 'HAA fees paid', fee_key = null,
  help = 'Pay through your HAA payment portal. The USD 100 registration fee is refundable by HAA to the account that paid it (this can take time).',
  fields = '[{"k":"app","l":"Application fee — USD 50","t":"check","fee":"haa_app"},
             {"k":"reg","l":"Student registration fee — USD 100 (refundable)","t":"check","fee":"haa_registration"},
             {"k":"proc","l":"International processing fee — USD 300","t":"check","fee":"haa_processing"}]'::jsonb
where key = 'haa_fees';
update step_templates set stage = 3, sort = 3 where key = 'sac_fee_1';
update step_templates set stage = 3, sort = 4 where key = 'sac_fee_2';
update step_templates set fields = (select jsonb_agg(case when f->>'k' = 'waived' then f || '{"na":true}'::jsonb else f end) from jsonb_array_elements(fields) f)
where key in ('sac_fee_1','sac_fee_2');

-- existing data: HAA fees already paid -> tick all three; HAA application done -> application fee ticked
insert into student_steps (student_id, step_key, status, data, updated_by, updated_at)
  select a.student_id, 'haa_fees', 'todo', '{"app":true}'::jsonb, 'sac', now()
  from student_steps a where a.step_key = 'haa_application' and a.status = 'done'
  on conflict (student_id, step_key) do update set data = student_steps.data || '{"app":true}'::jsonb;
update student_steps set data = data || '{"app":true,"reg":true,"proc":true}'::jsonb where step_key = 'haa_fees' and status = 'done';

-- 4 Boarding: acceptance letters only
update step_templates set stage = 4, sort = 1 where key = 'pre_acceptance';
update step_templates set stage = 4, sort = 2 where key = 'official_acceptance';

-- 5 Pushback: I-20, fresh I-20 (round 2+), SEVIS, TSA
insert into fees (key, label, amount, currency, payee, refundable, note, sort)
values ('i20_reissue', 'Fresh I-20 (reissue)', null, 'USD', 'Hillsboro Aero Academy', false,
        'SAC asks HAA to issue the first fresh I-20 at no cost. A later reissue may have a fee — ask SAC.', 14)
on conflict (key) do nothing;
update step_templates set stage = 5, sort = 2, min_attempt = 2, title = 'Fresh I-20 received',
  help = 'Needed when you reapply, change program or move your start date. SAC asks HAA to issue the first one at no cost. Your SEVIS fee stays valid for 12 months from payment; if the new I-20 has a new SEVIS ID, SAC helps you request a free fee transfer.',
  fee_key = 'i20_reissue',
  fields = '[{"k":"start","l":"New start date","t":"date"},{"k":"sevis_id","l":"New SEVIS ID (if it changed)","t":"text"},
             {"k":"amount","l":"Fee for this student (USD) — blank = ask SAC","t":"number","admin":true},
             {"k":"waived","l":"Fee waived (first fresh I-20 is free)","t":"check","admin":true}]'::jsonb
where key = 'i20_reissue';
update step_templates set stage = 5, sort = 3 where key = 'sevis_fee';
update step_templates set stage = 5, sort = 4 where key = 'tsa_fee';

-- 6 Taxi: DS-160 & visa fee, interview prep, interview, decision, Google review
update step_templates set stage = 6, sort = 1 where key = 'ds160';
update step_templates set stage = 6, sort = 2 where key = 'interview_prep';
update step_templates set stage = 6, sort = 3 where key = 'visa_interview';
update step_templates set stage = 6, sort = 4 where key = 'visa_result';
update step_templates set stage = 6, sort = 5 where key = 'google_review';

-- after a 2nd refusal the door stays open, but only after meeting SAC in person
update settings set label = 'Visa attempts before an in-person meeting with SAC is needed' where key = 'max_visa_attempts';

commit;
