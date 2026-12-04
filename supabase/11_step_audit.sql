-- 11: Step audit. 33 steps -> 24. Date fields removed (the system stamps the completion date).
-- Merged steps keep their data; old steps are hidden (active = false), never deleted.
begin;

-- helper: fold several old steps into one target step, per student
create or replace function pg_temp.merge_steps(target text, parts jsonb) returns void
language plpgsql as $$
declare st record; part jsonb; r student_steps; d jsonb; allc boolean; anyp boolean; mx date; anyrow boolean; counts boolean;
begin
  for st in select id from students loop
    d := coalesce((select data from student_steps where student_id = st.id and step_key = target), '{}'::jsonb);
    allc := true; anyp := false; mx := null; anyrow := false;
    for part in select value from jsonb_array_elements(parts) loop
      select * into r from student_steps where student_id = st.id and step_key = part->>'key';
      if r.step_key is not null then anyrow := true; end if;
      if part ? 'tick' then d := d || jsonb_build_object(part->>'tick', coalesce(r.status in ('done','pending','na'), false)); end if;
      if part ? 'copy' and r.data is not null then
        d := d || coalesce((select jsonb_object_agg(k, r.data->k) from jsonb_array_elements_text(part->'copy') k where r.data ? k), '{}'::jsonb);
      end if;
      counts := part ? 'tick' or part->>'key' = target;
      if counts and coalesce(r.status, 'todo') not in ('done','pending','na') then allc := false; end if;
      if counts and r.status = 'pending' then anyp := true; end if;
      if counts then mx := greatest(mx, r.done_at); end if;
    end loop;
    if anyrow then
      insert into student_steps (student_id, step_key, status, data, done_at, updated_by, updated_at)
      values (st.id, target, case when allc and anyp then 'pending' when allc then 'done' else 'todo' end, d,
              case when allc then coalesce(mx, current_date) end, 'sac', now())
      on conflict (student_id, step_key) do update
        set status = excluded.status, data = excluded.data, done_at = excluded.done_at, updated_at = now();
    end if;
  end loop;
end $$;

-- 1. Documents sent to SAC (transcripts + passport + financial)
select pg_temp.merge_steps('doc_transcripts', '[{"key":"doc_transcripts","tick":"transcripts"},{"key":"doc_passport","tick":"passport","copy":["passport_expiry"]},{"key":"doc_financial","tick":"financial","copy":["source"]}]');
update step_templates set title = 'Documents sent to SAC',
  help = 'Email clean scanned PDFs to SAC. Financial documents can be a bank student loan or a sponsor (parents or immediate family); they often take time, so tick them when ready.',
  fields = '[{"k":"transcripts","l":"+2 / High School transcripts & certificates","t":"check"},
             {"k":"passport","l":"Passport (information & address pages)","t":"check"},
             {"k":"financial","l":"Financial capability documents","t":"check"},
             {"k":"passport_expiry","l":"Passport expiry date","t":"date","admin":true},
             {"k":"source","l":"Funding source","t":"select","o":["Bank student loan","Sponsor – parents","Sponsor – immediate family","Mixed"],"admin":true}]'::jsonb
where key = 'doc_transcripts';

-- 2. HAA application + portals
select pg_temp.merge_steps('haa_application', '[{"key":"haa_application","tick":"submitted"},{"key":"haa_portals","tick":"portals"}]');
update step_templates set title = 'HAA application submitted (USD 50) & portals active',
  help = 'Fill the HAA international application (SAC helps you). HAA then creates your student portal, payment portal and HAA email. If the link does not work, contact SAC.',
  fields = '[{"k":"submitted","l":"Application submitted & USD 50 paid","t":"check"},
             {"k":"portals","l":"Student portal, payment portal & HAA email active","t":"check"}]'::jsonb
where key = 'haa_application';

-- 3. Official acceptance (+ documents uploaded to HAA)
select pg_temp.merge_steps('official_acceptance', '[{"key":"fin_docs_uploaded","tick":"uploaded"},{"key":"official_acceptance","tick":"accepted"}]');
update step_templates set title = 'Official acceptance received',
  help = 'Upload your transcripts, passport and financial documents to the HAA student portal. Acceptance usually follows in 2–3 business days.',
  depends_on = null,
  fields = '[{"k":"uploaded","l":"Documents uploaded to HAA portal","t":"check"},
             {"k":"accepted","l":"Official acceptance received","t":"check"}]'::jsonb
where key = 'official_acceptance';

-- 4. I-20 received (+ SEVIS ID)
select pg_temp.merge_steps('i20_received', '[{"key":"i20_received"},{"key":"sevis_id","copy":["sevis_id"]}]');
update step_templates set title = 'I-20 received',
  help = 'Usually 3–5 working days after the USD 400 is paid. Enter the SEVIS ID printed at the top of your I-20.',
  fields = '[{"k":"sevis_id","l":"SEVIS ID","t":"text"}]'::jsonb
where key = 'i20_received';

-- 5. DS-160 + visa fee
select pg_temp.merge_steps('ds160', '[{"key":"ds160","tick":"ds160"},{"key":"visa_fee","tick":"visa_fee"}]');
update step_templates set title = 'DS-160 done & visa fee paid',
  help = 'SAC helps you fill the DS-160. Ask SAC for the latest visa fee before paying.',
  fee_key = 'visa',
  fields = '[{"k":"ds160","l":"DS-160 completed","t":"check"},{"k":"visa_fee","l":"Visa fee paid","t":"check"}]'::jsonb
where key = 'ds160';

-- 6. CAAN NOC (documents checklist moves to the help text)
update student_steps ss set data = ss.data || jsonb_build_object('state',
    case when ss.status = 'done' then 'Received' when coalesce(ss.data->>'applied','') <> '' then 'Applied' else 'Preparing documents' end)
  where ss.step_key = 'caan_noc'
    and (ss.status = 'done' or coalesce(ss.data->>'applied','') <> ''
         or exists (select 1 from student_steps d where d.student_id = ss.student_id and d.step_key = 'caan_noc_docs' and d.status <> 'todo'));
insert into student_steps (student_id, step_key, status, data, updated_by, updated_at)
  select d.student_id, 'caan_noc', 'todo', '{"state":"Preparing documents"}'::jsonb, 'sac', now()
  from student_steps d where d.step_key = 'caan_noc_docs' and d.status <> 'todo'
  on conflict (student_id, step_key) do nothing;
update step_templates set title = 'CAAN NOC / recommendation letter',
  help = 'Documents (all copies notarised): +2 transcripts, citizenship, passport, CAAN NOC application, signed CAAN medical form, bank deposit voucher. CAAN takes about 10 days (tentative).',
  fee_key = 'caan_noc', depends_on = null, expect_min = null, expect_max = null,
  fields = '[{"k":"state","l":"Status","t":"select","o":["Preparing documents","Applied","Received"]}]'::jsonb
where key = 'caan_noc';

-- 7. MoEST NOC
update student_steps ss set data = ss.data || jsonb_build_object('state', case when ss.status = 'done' then 'Received' else 'Applied' end)
  where step_key = 'moest_noc' and (ss.status = 'done' or coalesce(ss.data->>'applied','') <> '');
update step_templates set
  fields = '[{"k":"state","l":"Status","t":"select","o":["Applied","Received"]}]'::jsonb
where key = 'moest_noc';

-- 8. Drop date / extra fields elsewhere (existing values stay in the data, just not asked)
update step_templates set fields = '[{"k":"result","l":"Result","t":"select","o":["Booked","Taken – awaiting result","Passed","Not passed"]}]'::jsonb where key = 'compass';
update step_templates set fields = '[{"k":"ref","l":"Payment reference","t":"text"}]'::jsonb where key in ('sac_fee_1','sac_fee_2');
update step_templates set fields = '[]'::jsonb
  where key in ('pre_acceptance','haa_fees','sevis_fee','tsa_fee','interview_prep','tuition_transfer','orientation','arrival');
update step_templates set fields = '[{"k":"start","l":"New start date","t":"date"}]'::jsonb where key = 'i20_reissue';

-- 9. Hide the merged-away steps
update step_templates set active = false
  where key in ('doc_passport','doc_financial','haa_portals','fin_docs_uploaded','sevis_id','visa_fee','caan_noc_docs');

commit;
