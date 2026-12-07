-- 12: Close a case (status "withdrawn" shown as "Closed"), Google review step,
--     fee waiver + amount per student, lead sources.
begin;

-- Close a case
alter table public.students add column if not exists closed_on date;
alter table public.students add column if not exists closed_note text;

-- Lead sources (fixed list; "Other" may carry a note as "Other: …")
alter table public.students drop constraint if exists students_lead_source_check;
alter table public.students add constraint students_lead_source_check check (
  lead_source is null or lead_source like 'Other:%' or lead_source in
  ('Referral (friend / student / family)','Instagram','Facebook','Google Ads','Website','TikTok','Expo',
   'Walk-in / office','Seminar / school visit','Other'));

-- SAC fees: amount is no longer in the title; SAC can set an amount per student or waive the fee
update step_templates set title = 'SAC service fee – 1st instalment',
  fields = '[{"k":"ref","l":"Payment reference","t":"text"},
             {"k":"amount","l":"Amount for this student (NPR) — blank = standard","t":"number","admin":true},
             {"k":"waived","l":"Waived by SAC (special offer)","t":"check","admin":true}]'::jsonb
where key = 'sac_fee_1';
update step_templates set title = 'SAC service fee – 2nd instalment (payable only after your visa is issued)',
  fields = '[{"k":"ref","l":"Payment reference","t":"text"},
             {"k":"amount","l":"Amount for this student (NPR) — blank = standard","t":"number","admin":true},
             {"k":"waived","l":"Waived by SAC (special offer)","t":"check","admin":true}]'::jsonb
where key = 'sac_fee_2';

-- Google review (shown to the student only after the visa is approved; optional, honour-based)
insert into step_templates (key, partner, track, stage, sort, title, help, actor, needs_verify, optional, fields, fee_key, depends_on, expect_min, expect_max, badge, active, min_attempt)
values ('google_review', 'HAA', 'visa', 7, 3, 'Share your experience on Google',
  'Congratulations on your visa! If SAC helped you, please share your honest experience on Google. It takes a minute and helps future pilots find guidance they can trust. [Write a Google review](https://share.google/BlXIXJC8VBUyiL0qX)',
  'student', false, true, '[{"k":"done","l":"I have shared my review","t":"check"}]'::jsonb,
  null, null, null, null, null, true, 1)
on conflict (key) do nothing;

-- Data: Santosh's 1st instalment waived (special offer); old 25k + 25k plan for Sristi and Shivam
insert into student_steps (student_id, step_key, status, data, updated_by, updated_at)
  select id, 'sac_fee_1', 'na', '{"waived":true}'::jsonb, 'sac', now() from students where code = 'SAC-RDDNM'
  on conflict (student_id, step_key) do update set status = 'na', data = student_steps.data || '{"waived":true}'::jsonb, done_at = null, updated_by = 'sac', updated_at = now();
insert into student_steps (student_id, step_key, status, data, updated_by, updated_at)
  select id, 'sac_fee_2', 'todo', '{"amount":25000}'::jsonb, 'sac', now() from students where code in ('SAC-SXX3V','SAC-GSZS9')
  on conflict (student_id, step_key) do update set data = student_steps.data || '{"amount":25000}'::jsonb, updated_by = 'sac', updated_at = now();

-- First payment step no longer has an amount field
update step_templates set help = 'Your first payment to HAA, made from your HAA payment portal (you need your NOCs to transfer from Nepal). HAA invoices all later payments directly — you do not need to track them here.'
where key = 'tuition_transfer';

commit;
