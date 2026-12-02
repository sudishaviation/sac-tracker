-- 09: visa decision (Approved / Pink slip / Refused), 2nd visa attempt, M-1 removed from forms.
begin;

alter table public.students add column if not exists visa_attempt int not null default 1;
alter table public.students add column if not exists visa_history jsonb not null default '[]'::jsonb;
alter table public.step_templates add column if not exists min_attempt int not null default 1;

-- payload: new student fields; hide steps that only apply from a later attempt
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
      where t.active and t.partner = coalesce(p.partner, 'HAA') and coalesce(t.min_attempt, 1) <= s.visa_attempt), '[]'::jsonb),
    'fees',    coalesce((select jsonb_agg(to_jsonb(f) order by f.sort) from fees f), '[]'::jsonb),
    'doctors', coalesce((select jsonb_agg(to_jsonb(d) order by d.grp, d.sort) from doctors d where d.active), '[]'::jsonb),
    'intakes', coalesce((select jsonb_agg(to_jsonb(i) order by i.start_month) from intakes i where i.active), '[]'::jsonb),
    'settings', coalesce((select jsonb_object_agg(key, value) from settings), '{}'::jsonb)
  );
$$;

-- Visa decision step
update step_templates set
  title = 'Visa decision',
  help  = 'SAC updates this after your interview. A “pink slip” is not a refusal: the embassy just needs something more from you.',
  fields = '[
   {"k":"result","l":"Decision","t":"select","o":["Approved","Pink slip","Refused"]},
   {"k":"date","l":"Decision date","t":"date"},
   {"k":"ps_info","l":"Additional information requested","t":"check","show":{"k":"result","v":["Pink slip"]}},
   {"k":"ps_bank","l":"Sponsor bank statements (24 months)","t":"check","show":{"k":"result","v":["Pink slip"]}},
   {"k":"ps_admin","l":"Administrative processing","t":"check","show":{"k":"result","v":["Pink slip"]}},
   {"k":"ps_online","l":"Online presence review (social links public)","t":"check","show":{"k":"result","v":["Pink slip"]}},
   {"k":"ps_sent","l":"Documents sent to embassy on","t":"date","show":{"k":"result","v":["Pink slip"]}},
   {"k":"refusal_reason","l":"Refusal reason","t":"select","o":["214(b)","Other"],"show":{"k":"result","v":["Refused"]}},
   {"k":"next_time","l":"What will be different next time","t":"text","show":{"k":"result","v":["Refused"]}}
  ]'::jsonb
where key = 'visa_result';

-- Extra step shown only from the 2nd attempt
insert into step_templates (key, partner, track, stage, sort, title, help, actor, needs_verify, optional, fields, fee_key, depends_on, expect_min, expect_max, badge, active, min_attempt)
values ('i20_reissue', 'HAA', 'visa', 6, 0, 'New I-20 received (2nd attempt)',
  'After a refusal your school can issue a new I-20, often with a new start date. HAA usually does this once at no cost. SAC will ask them.',
  'both', false, false,
  '[{"k":"date","l":"Received on","t":"date"},{"k":"start","l":"New start date","t":"date"}]'::jsonb,
  null, null, null, null, null, true, 2)
on conflict (key) do nothing;

-- Existing data: wording + status semantics (done only when Approved)
update student_steps set data = jsonb_set(data, '{result}', '"Approved"') where step_key = 'visa_result' and data->>'result' = 'Granted';
update student_steps set status = 'pending', done_at = null where step_key = 'visa_result' and data->>'result' in ('Refused', 'Pink slip');

-- Start the 2nd attempt (team only). Max attempts from settings (default 2).
create or replace function public.admin_start_attempt2(p_student uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s students; vr jsonb; iv jsonb; maxa int; entry jsonb;
begin
  if not is_admin() then raise exception 'NOT_ALLOWED'; end if;
  select * into s from students where id = p_student;
  if not found then raise exception 'NOT_FOUND'; end if;
  maxa := coalesce((select value::int from settings where key = 'max_visa_attempts'), 2);
  if s.visa_attempt >= maxa then raise exception 'NO_MORE_ATTEMPTS'; end if;
  select data into vr from student_steps where student_id = p_student and step_key = 'visa_result';
  if coalesce(vr->>'result', '') <> 'Refused' then raise exception 'NOT_REFUSED'; end if;
  select data into iv from student_steps where student_id = p_student and step_key = 'visa_interview';
  entry := jsonb_build_object('attempt', s.visa_attempt, 'result', vr->>'result', 'reason', vr->>'refusal_reason',
                              'date', vr->>'date', 'next_time', vr->>'next_time', 'interview', iv->>'when');
  update student_steps set status = 'todo', data = '{}'::jsonb, done_at = null, updated_by = 'sac', updated_at = now()
    where student_id = p_student and step_key in ('ds160','visa_fee','interview_prep','visa_interview','visa_result','i20_reissue');
  update students set visa_attempt = visa_attempt + 1, visa_history = visa_history || entry,
    status = case when status = 'visa_refused' then 'active' else status end, last_activity_at = now()
    where id = p_student;
  return entry;
end $$;
revoke execute on function public.admin_start_attempt2(uuid) from public, anon, authenticated;
grant  execute on function public.admin_start_attempt2(uuid) to authenticated;

-- Settings / M-1 clean-up (Susheel's record is kept as is)
insert into settings (key, value, label) values ('max_visa_attempts', '2', 'Maximum visa attempts per student')
  on conflict (key) do nothing;
delete from settings where key = 'm1_note';
update programs set active = false where id in ('haa-m1-airplane', 'haa-m1-heli');
update students set internal_notes = trim(both E'\n' from coalesce(internal_notes, '') || E'\nM-1 visa') where code = 'SAC-XMHW8' and coalesce(internal_notes, '') not like '%M-1 visa%';

commit;

-- 09b: Pre-Flight Academy renamed "Ground School Zero" (same page, same step key; ticks are kept)
update step_templates set
  title = 'Read Ground School Zero (our free ground school)',
  help  = 'Our free online ground-school guide for aspiring pilots: 10 modules on regulations, training pathways, costs and core flight topics. A must-read before you go further. [Open Ground School Zero](https://sudishaviation.com.np/pre-flight-academy/)',
  fields = '[{"k":"read","t":"check","l":"I have read Ground School Zero"}]'::jsonb
where key = 'preflight_academy';
