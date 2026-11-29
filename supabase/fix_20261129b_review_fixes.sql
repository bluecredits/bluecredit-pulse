-- ================================================================ fix 20261129b · code review fixes
-- From the Nov 29 2026 Red Team / Blue Team review (Pulse Code Review doc). Safe to run more than once.
-- Security: receipts can't run as pages, agreement text can't carry scripts, HR files and pay are private,
-- e-sign order and uploads are checked, approvals are per project, identity links need a confirmed email,
-- bid sources only fetch public https pages, public uploads are limited, cross-workspace lookups are closed.
-- Reliability: a migrations ledger, browser error log, audit trail. Performance: 77 foreign-key indexes,
-- row-level security helpers evaluated once per query, cached Opportunities counts, GitHub sync every 5 minutes.

-- ---------------------------------------------------------------- migrations ledger: which fix files this database has run
create table if not exists public.pulse_migrations (name text primary key, applied_at timestamptz not null default now(), note text);
alter table public.pulse_migrations enable row level security;
revoke all on public.pulse_migrations from anon, authenticated;
-- everything up to fix 20261129a was confirmed live on Nov 29 2026 (every function body matched the repo)
insert into public.pulse_migrations (name, note)
select f, 'recorded on Nov 29 2026: confirmed live by the code review drift check' from unnest(array[
  'fix_20261106_agreements_hash', 'fix_20261106_bidmatch_3days', 'fix_20261106_profile_contacts', 'fix_20261106_review_leads',
  'fix_20261106_sam_pages', 'fix_20261106_sam_relay', 'fix_20261107_hiring', 'fix_20261107b_hiring_types', 'fix_20261108_billing',
  'fix_20261108c_careers', 'fix_20261108d_documents', 'fix_20261108e_org_devices', 'fix_20261108f_add_by_link', 'fix_20261108g_bid_sources',
  'fix_20261108h_source_rows', 'fix_20261108i_source_rows2', 'fix_20261108j_sources_ai', 'fix_20261108k_employees', 'fix_20261108l_github',
  'fix_20261108m_github2', 'fix_20261108n_desk_edit', 'fix_20261108o_active_deadlines', 'fix_20261110p_exhibits', 'fix_20261112q_time_expenses',
  'fix_20261113r_software', 'fix_20261113s_assign', 'fix_20261113t_close_business', 'fix_20261113u_qa_hardening', 'fix_20261113v_relevance',
  'fix_20261114x_paypal', 'fix_20261114y_people_tax', 'fix_20261114z1_finance', 'fix_20261114z2_finance_qa', 'fix_20261114z3_ticket_tasks',
  'fix_20261129a_sign_links']) f
on conflict (name) do nothing;

-- ---------------------------------------------------------------- R1, R7: receipts are photos or PDFs, and lock once submitted
create or replace function public.file_kind_ok(p_mime text, p_b64 text) returns boolean
language sql immutable set search_path = pg_catalog as $$
  select case lower(coalesce(p_mime, ''))
    when 'application/pdf' then left(p_b64, 6) = 'JVBERi'          -- %PDF-
    when 'image/png' then left(p_b64, 8) = 'iVBORw0K'               -- \x89PNG
    when 'image/jpeg' then left(p_b64, 4) = '/9j/'                  -- \xff\xd8\xff
    when 'image/gif' then left(p_b64, 6) = 'R0lGOD'                 -- GIF8
    when 'image/webp' then left(p_b64, 5) = 'UklGR'                 -- RIFF
    when 'image/heic' then true when 'image/heif' then true         -- phone photos; never opened in the browser
    else false end $$;

create or replace function public.exp_receipt_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op in ('INSERT', 'UPDATE') then
    if not file_kind_ok(new.mime, new.data_b64) then
      raise exception 'Receipts must be a photo (JPEG, PNG, HEIC) or a PDF.';
    end if;
    new.size := (length(new.data_b64) * 3 / 4)::int;
  end if;
  if tg_op in ('UPDATE', 'DELETE') and auth.uid() is not null and exists (
       select 1 from expense_items i join expense_reports r on r.id = i.report_id
        where i.receipt_id = old.id and r.status not in ('Draft', 'Rejected')) then
    raise exception 'This receipt is on a submitted report, so it can''t be changed. Pull the report back first.';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists exp_receipt_guard on public.expense_receipts;
create trigger exp_receipt_guard before insert or update or delete on public.expense_receipts
  for each row execute function public.exp_receipt_guard();

-- ---------------------------------------------------------------- R2: agreement text can't carry scripts (the pages also sanitize it)
create or replace function public.html_is_safe(p text) returns boolean
language sql immutable set search_path = pg_catalog as $$
  select coalesce(p, '') !~* '<\s*/?\s*(script|iframe|object|embed|form|meta|link|base|style|svg|math)\M'
     and coalesce(p, '') !~* '<[^>]*\son[a-z]+\s*='
     and coalesce(p, '') !~* '(javascript|vbscript)\s*:'
     and coalesce(p, '') !~* 'data:\s*text/html' $$;

create or replace function public.agr_html_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.body_html is distinct from (case when tg_op = 'UPDATE' then old.body_html end) and not html_is_safe(new.body_html) then
    raise exception 'The agreement text contains code (scripts, frames, forms or event handlers), which isn''t allowed. Remove it and save again.';
  end if;
  return new;
end $$;
drop trigger if exists agr_html_guard on public.agreements;
create trigger agr_html_guard before insert or update of body_html on public.agreements
  for each row execute function public.agr_html_guard();

-- ---------------------------------------------------------------- R5: employment and consulting agreements, tax forms and pay are private
-- private = an employment or consulting agreement, anything linked to an onboarding record, or an amendment of one
create or replace function public.agr_private(p_id bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from agreements a left join agreements p on p.id = a.parent_id
                  where a.id = p_id and (a.kind in ('employment', 'consulting') or a.onboarding_id is not null
                                         or p.kind in ('employment', 'consulting') or p.onboarding_id is not null)) $$;
-- who can read an agreement: admins, its signers, and other staff unless it's private (then only its owner or creator)
create or replace function public.agr_can_read(p_id bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from agreements a where a.id = p_id and a.workspace_id = ws()
                  and (is_admin() or agr_is_signer(a.id)
                       or (staff_ws() is not null and (not agr_private(a.id) or a.owner_id = auth.uid() or a.created_by = auth.uid())))) $$;
revoke execute on function public.agr_private(bigint), public.agr_can_read(bigint) from public, anon;
grant execute on function public.agr_private(bigint), public.agr_can_read(bigint) to authenticated;

drop policy if exists agr_read on public.agreements;
create policy agr_read on public.agreements for select using (workspace_id = ws() and agr_can_read(id));
drop policy if exists agr_read on public.agreement_files;
create policy agr_read on public.agreement_files for select using (workspace_id = ws() and agr_can_read(agreement_id));
drop policy if exists agr_read on public.agreement_signers;
create policy agr_read on public.agreement_signers for select using (workspace_id = ws() and agr_can_read(agreement_id));
drop policy if exists agr_read on public.agreement_events;
create policy agr_read on public.agreement_events for select using (workspace_id = staff_ws() and agr_can_read(agreement_id));

-- onboarding records (rate, tax class, address) and their files (W-9, W-4, I-9): admins, the record's owner, the person
drop policy if exists onb_read on public.onboardings;
create policy onb_read on public.onboardings for select
  using (workspace_id = ws() and (is_admin() or owner_id = auth.uid() or user_id = auth.uid()));
create or replace function public.onb_owner(p_id bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from onboardings where id = p_id and workspace_id = ws() and owner_id = auth.uid()) $$;
revoke execute on function public.onb_owner(bigint) from public, anon;
grant execute on function public.onb_owner(bigint) to authenticated;
drop policy if exists onbf_read on public.onboarding_files;
create policy onbf_read on public.onboarding_files for select
  using (workspace_id = ws() and (is_admin() or uploaded_by = auth.uid() or onb_mine(onboarding_id) or onb_owner(onboarding_id)));
drop policy if exists onbf_insert on public.onboarding_files;
create policy onbf_insert on public.onboarding_files for insert
  with check (workspace_id = ws() and uploaded_by = auth.uid() and length(data_b64) <= 14000000
              and (is_admin() or onb_mine(onboarding_id) or onb_owner(onboarding_id)));
create or replace function public.agr_get(p_id bigint) returns agreements
language plpgsql stable security definer set search_path = public as $$
declare a agreements;
begin
  select * into a from agreements where id = p_id and workspace_id = staff_ws();
  if not found then raise exception 'Agreement not found.'; end if;
  if not (is_admin() or not agr_private(a.id) or a.owner_id = auth.uid() or a.created_by = auth.uid()) then
    raise exception 'This is a private agreement (employment or consulting). Only admins and its owner can open it.';
  end if;
  return a;
end $$;
-- ---------------------------------------------------------------- R6, R14: e-sign checks
create or replace function public.agr_send(p_id bigint, p_signers jsonb, p_days int default 30) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare a agreements; s jsonb; tok text; out jsonb := '[]'; v_uid uuid;
begin
  perform plan_require('agreements');
  a := agr_get(p_id);
  if a.status <> 'Draft' then raise exception 'Only drafts can be sent.'; end if;
  if coalesce(a.body_html, '') = '' then raise exception 'The agreement has no text yet.'; end if;
  if a.body_html ~ 'agr-blank' then raise exception 'Fill in every blank before sending (look for the [highlighted] gaps).'; end if;
  if jsonb_typeof(p_signers) <> 'array' or jsonb_array_length(p_signers) = 0 then raise exception 'Add at least one signer.'; end if;
  delete from agreement_signers where agreement_id = p_id;
  for s in select value from jsonb_array_elements(p_signers) loop
    if coalesce(trim(s ->> 'name'), '') = '' then raise exception 'Every signer needs a name.'; end if;
    if coalesce(s ->> 'email', '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Every signer needs a valid email (%).', s ->> 'name'; end if;
    v_uid := nullif(s ->> 'user_id', '')::uuid;
    -- a member login can sign in the app only if it is that signer's own, confirmed email in this workspace
    if v_uid is not null and not exists (select 1 from profiles p join auth.users u on u.id = p.id
         where p.id = v_uid and p.workspace_id = a.workspace_id and p.active and u.email_confirmed_at is not null and lower(u.email) = lower(trim(s ->> 'email'))) then
      raise exception 'The login picked for % doesn''t match their email. Pick the right person or leave it to the email link.', s ->> 'name';
    end if;
    if v_uid is null then select p.id into v_uid from profiles p join auth.users u on u.id = p.id
       where p.workspace_id = a.workspace_id and p.active and u.email_confirmed_at is not null and lower(u.email) = lower(trim(s ->> 'email')) limit 1; end if;
    tok := pulse_token();
    insert into agreement_signers (workspace_id, agreement_id, role, label, sign_order, name, email, title, user_id, token_hash, token_expires_at)
    values (a.workspace_id, p_id, coalesce(s ->> 'role', 'party'), s ->> 'label', coalesce((s ->> 'sign_order')::int, 1), trim(s ->> 'name'),
            lower(trim(s ->> 'email')), nullif(trim(s ->> 'title'), ''), v_uid, pulse_sha256(tok), now() + make_interval(days => greatest(1, least(p_days, 90))));
    out := out || jsonb_build_object('role', coalesce(s ->> 'role', 'party'), 'name', trim(s ->> 'name'), 'email', lower(trim(s ->> 'email')), 'token', tok);
  end loop;
  update agreements set status = 'Out for signature', sent_at = now(), doc_hash = pulse_sha256(body_html), updated_at = now() where id = p_id;
  perform agr_log(p_id, 'sent', 'Sent for signature to ' || (select string_agg(name, ', ' order by sign_order) from agreement_signers where agreement_id = p_id)
    || '. Document fingerprint ' || left((select doc_hash from agreements where id = p_id), 16) || '…');
  return out;
end $$;
create or replace function public.agr_sign_member(p_id bigint, p_name text, p_title text, p_kind text, p_data text, p_consent boolean, p_user_agent text default null) returns void
language plpgsql volatile security definer set search_path = public as $$
declare s agreement_signers; tok text := pulse_token();
begin
  perform plan_require('agreements');
  select * into s from agreement_signers where agreement_id = p_id and workspace_id = ws() and user_id = auth.uid() and status not in ('Signed', 'Declined') order by sign_order limit 1;
  if not found then raise exception 'You aren''t waiting to sign this agreement.'; end if;
  update agreement_signers set token_hash = pulse_sha256(tok), token_expires_at = now() + interval '1 hour' where id = s.id;
  perform sign_submit(tok, p_name, p_title, p_kind, p_data, p_consent, p_user_agent);
end $$;
create or replace function public.agr_upload_signed(p_id bigint, p_name text, p_mime text, p_b64 text, p_executed date default null) returns void
language plpgsql volatile security definer set search_path = public as $$
declare a agreements;
begin
  perform plan_require('agreements');
  a := agr_get(p_id);
  if a.status in ('Voided', 'Closed out') then raise exception 'This agreement is %.', lower(a.status); end if;
  if length(coalesce(p_b64, '')) > 14000000 then raise exception 'Files up to 10 MB, please.'; end if;
  if p_executed is not null and not is_admin() then raise exception 'Only an admin can mark an agreement signed with an uploaded copy.'; end if;
  insert into agreement_files (workspace_id, agreement_id, name, mime, size, sha256, data_b64, uploaded_by)
  values (a.workspace_id, p_id, left(coalesce(p_name, 'signed.pdf'), 200), p_mime, (length(p_b64) * 3 / 4), pulse_sha256(p_b64), p_b64, member_name());
  if p_executed is not null and a.status in ('Draft', 'Out for signature', 'Declined') then
    update agreements set status = 'Active', executed_at = coalesce(p_executed::timestamptz, now()), executed_via = 'Signed copy uploaded by ' || member_name(),
      doc_hash = coalesce(doc_hash, pulse_sha256(coalesce(body_html, ''))), updated_at = now() where id = p_id;
    update agreement_signers set token_hash = null where agreement_id = p_id and status <> 'Signed';
    perform agr_log(p_id, 'executed', 'Signed copy uploaded: ' || coalesce(p_name, 'file'));
    if a.onboarding_id is not null then perform agr_tick_onboarding(p_id); end if;
  else
    perform agr_log(p_id, 'file', 'Added file: ' || coalesce(p_name, 'file'));
  end if;
end $$;
create or replace function public.sign_submit(p_token text, p_name text, p_title text, p_kind text, p_data text, p_consent boolean, p_user_agent text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s agreement_signers; a agreements;
begin
  s := sign_lookup(p_token);
  select * into a from agreements where id = s.agreement_id for update;
  if a.status <> 'Out for signature' then raise exception 'This agreement is no longer open for signature (%).', a.status; end if;
  if s.status in ('Signed', 'Declined') then raise exception 'You have already responded to this agreement.'; end if;
  if not coalesce(p_consent, false) then raise exception 'Please agree to sign electronically first.'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Type your full name.'; end if;
  if p_kind not in ('typed', 'drawn') then raise exception 'Choose to type or draw your signature.'; end if;
  if p_kind = 'drawn' and (coalesce(p_data, '') !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' or length(p_data) > 400000) then raise exception 'Draw your signature again.'; end if;
  if p_kind = 'typed' and coalesce(trim(p_data), '') = '' then raise exception 'Type your signature.'; end if;
  if length(trim(p_name)) > 200 or length(coalesce(p_title, '')) > 200 then raise exception 'Keep the name and title under 200 characters.'; end if;
  if exists (select 1 from agreement_signers where agreement_id = a.id and sign_order < s.sign_order and status <> 'Signed') then
    raise exception 'It isn''t your turn yet. You can sign once the earlier signers have.';
  end if;
  if pulse_sha256(a.body_html) <> a.doc_hash then raise exception 'The document changed after it was sent. Ask the sender to send it again.'; end if;
  update agreement_signers set status = 'Signed', name = trim(p_name), title = coalesce(nullif(trim(p_title), ''), title), signed_at = now(), consent_at = now(),
    signature_kind = p_kind, signature_data = case when p_kind = 'typed' then left(trim(p_data), 120) else p_data end,
    ip = coalesce(agr_request_ip(), ip), user_agent = left(p_user_agent, 300)
  where id = s.id;
  perform agr_log(a.id, 'signed', trim(p_name) || ' signed (' || p_kind || ' signature) and agreed to sign electronically', trim(p_name));
  perform agr_maybe_execute(a.id);
  return sign_view(p_token);
end $$;
create or replace function public.sign_decline(p_token text, p_reason text) returns void
language plpgsql volatile security definer set search_path = public as $$
declare s agreement_signers;
begin
  s := sign_lookup(p_token);
  if s.status in ('Signed', 'Declined') then raise exception 'You have already responded to this agreement.'; end if;
  if not exists (select 1 from agreements where id = s.agreement_id and status = 'Out for signature') then
    raise exception 'This agreement is no longer open for signature.';
  end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Tell the sender why, so they can fix it.'; end if;
  update agreement_signers set status = 'Declined', decline_reason = left(trim(p_reason), 1000) where id = s.id;
  update agreements set status = 'Declined', updated_at = now() where id = s.agreement_id and status = 'Out for signature';
  perform agr_log(s.agreement_id, 'declined', s.name || ' declined: ' || left(trim(p_reason), 300), s.name);
end $$;
create or replace function public.sign_lookup(p_token text)
returns agreement_signers language plpgsql stable security definer set search_path = public as $$
declare s agreement_signers;
begin
  select * into s from agreement_signers where token_hash = pulse_sha256(coalesce(p_token, ''));
  if not found then raise exception 'This signing link isn''t valid. Ask the sender for a new one.'; end if;
  if s.token_expires_at < now() and s.status not in ('Signed', 'Declined') then raise exception 'This signing link has expired. Ask the sender for a new one.'; end if;
  -- after signing, the link shows the signed copy for 90 days; then ask the sender for a copy
  if s.status in ('Signed', 'Declined') and coalesce(s.signed_at, s.token_expires_at) < now() - interval '90 days' then
    raise exception 'This signing link has expired. Ask the sender for a copy of the signed agreement.';
  end if;
  return s;
end $$;
-- ---------------------------------------------------------------- R4: onboarding records, agreement slots and operator status link only to confirmed emails
create or replace function public.join_company(p_code text, p_name text) returns text
language plpgsql volatile security definer set search_path = public as $$
declare v_ws uuid; v_email text; p profiles; v_role text; v_confirmed boolean;
begin
  perform check_join_rate();
  select id, code_role(id, p_code) into v_ws, v_role
    from workspaces where upper(trim(coalesce(p_code, ''))) in (upper(join_code), upper(contractor_code), upper(employee_code));
  if v_ws is null then raise exception 'That company code isn''t valid. Check it with your admin.'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Enter your name.'; end if;
  select * into p from profiles where id = auth.uid();
  if found then
    if p.workspace_id <> v_ws then perform check_new_member(p_name); end if;
    if not p.active then raise exception 'This account is turned off. Ask an admin to turn it back on.'; end if;
    update profiles set display_name = trim(p_name) where id = auth.uid();
    return p.role;
  end if;
  select email, email_confirmed_at is not null into v_email, v_confirmed from auth.users where id = auth.uid();
  insert into profiles (id, workspace_id, display_name, email, role) values (auth.uid(), v_ws, trim(p_name), v_email, v_role);
  insert into activity (workspace_id, user_name, entity, action, summary)
    values (v_ws, split_part(trim(p_name), ' ', 1), 'team', 'create', trim(p_name) || case v_role when 'contractor' then ' joined as a contractor' when 'employee' then ' joined the employee portal' else ' joined the team' end);
  -- link them to their onboarding record, if an admin set one up with this email
  update onboardings set user_id = auth.uid(), status = case when status = 'Planned' then 'In progress' else status end
   where workspace_id = v_ws and user_id is null and lower(email) = lower(v_email) and v_confirmed;
  -- devices issued to them while they were being onboarded are now theirs
  update assets set assigned_to = auth.uid()
   where workspace_id = v_ws and assigned_to is null and onboarding_id in (select id from onboardings where workspace_id = v_ws and user_id = auth.uid());
  return v_role;
end $$;
create or replace function public.is_operator() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from pulse_operators o join auth.users u on lower(u.email) = lower(o.email) join profiles p on p.id = u.id
                  where u.id = auth.uid() and u.email_confirmed_at is not null and p.active) $$;
-- ---------------------------------------------------------------- R8: approvals are per project; only admins pick approvers
create or replace function public.can_approve_week(p_user uuid, p_week date) returns boolean
language sql stable security definer set search_path = public as $$
  -- an approver can approve a week only when every hour in it is on a project they approve
  select is_admin() or (exists (select 1 from time_entries e join projects p on p.id = e.project_id
      where e.user_id = p_user and week_of(e.work_date) = p_week and p.approver_id = auth.uid() and p.workspace_id = ws())
    and not exists (select 1 from time_entries e left join projects p on p.id = e.project_id
      where e.user_id = p_user and week_of(e.work_date) = p_week and e.workspace_id = ws() and (p.id is null or p.approver_id is distinct from auth.uid())))
$$;
create or replace function public.can_manage_project(p_project bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from projects where id = p_project and workspace_id = staff_ws() and (is_admin() or manager_id = auth.uid())) $$;
create or replace function public.pm_assign(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  v_kind text := p ->> 'kind'; v_user uuid := nullif(p ->> 'assignee', '')::uuid; v_proj projects; who profiles;
  v_id bigint; v_ms bigint := nullif(p ->> 'milestone_id', '')::bigint; v_task bigint := nullif(p ->> 'task_id', '')::bigint;
  v_ticket bigint := nullif(p ->> 'ticket_id', '')::bigint; v_role text := coalesce(p ->> 'role', 'member'); v_title text;
begin
  if staff_ws() is null then raise exception 'Only admins and members can assign work.'; end if;
  select * into who from profiles where id = v_user and workspace_id = ws() and active;
  if not found then raise exception 'Pick someone on the team.'; end if;
  select * into v_proj from projects where id = nullif(p ->> 'project_id', '')::bigint and workspace_id = ws();
  if not found then raise exception 'Pick a project.'; end if;

  -- people outside the core team only see projects they're on
  if who.role not in ('admin', 'member') and not exists (select 1 from project_people where project_id = v_proj.id and user_id = v_user) then
    if not can_manage_project(v_proj.id) then
      raise exception '% isn''t on %. Ask the project manager to add them, or to assign this.', who.display_name, v_proj.name;
    end if;
    insert into project_people (workspace_id, project_id, user_id) values (v_proj.workspace_id, v_proj.id, v_user) on conflict do nothing;
  end if;

  if v_kind = 'project' then
    if not can_manage_project(v_proj.id) then raise exception 'Only an admin or the project manager can change who runs %.', v_proj.name; end if;
    if v_role in ('manager', 'approver') and who.role not in ('admin', 'member') then
      raise exception 'Project managers and approvers need an admin or member login.';
    end if;
    if v_role = 'approver' and not is_admin() then raise exception 'Only an admin can choose who approves time and expenses on a project.'; end if;
    if v_role = 'manager' then update projects set manager_id = v_user where id = v_proj.id;
    elsif v_role = 'approver' then update projects set approver_id = v_user where id = v_proj.id;
    else insert into project_people (workspace_id, project_id, user_id) values (v_proj.workspace_id, v_proj.id, v_user) on conflict do nothing;
    end if;
    return jsonb_build_object('kind', 'project', 'id', v_proj.id, 'project_id', v_proj.id, 'role', v_role, 'who', who.display_name);

  elsif v_kind = 'milestone' then
    if not can_manage_project(v_proj.id) then raise exception 'Only an admin or the project manager can assign milestones on %.', v_proj.name; end if;
    if v_ms is not null then
      update project_milestones set owner_id = v_user where id = v_ms and project_id = v_proj.id returning id into v_id;
      if v_id is null then raise exception 'That milestone isn''t on %.', v_proj.name; end if;
    else
      if nullif(trim(p ->> 'name'), '') is null then raise exception 'Name the milestone.'; end if;
      insert into project_milestones (workspace_id, project_id, name, start_date, due_date, deliverable, notes, owner_id, sort)
      values (v_proj.workspace_id, v_proj.id, trim(p ->> 'name'), nullif(p ->> 'start_date', '')::date, nullif(p ->> 'due_date', '')::date,
              coalesce((p ->> 'deliverable')::boolean, false), nullif(trim(p ->> 'notes'), ''), v_user,
              coalesce((select max(sort) + 1 from project_milestones where project_id = v_proj.id), 0))
      returning id into v_id;
    end if;
    return jsonb_build_object('kind', 'milestone', 'id', v_id, 'project_id', v_proj.id, 'who', who.display_name);

  elsif v_kind = 'task' then
    if not can_see_project(v_proj.id) then raise exception 'You can''t see %.', v_proj.name; end if;
    if v_ms is not null and not exists (select 1 from project_milestones where id = v_ms and project_id = v_proj.id) then
      raise exception 'That milestone isn''t on %.', v_proj.name;
    end if;
    if v_ticket is not null and not exists (select 1 from tickets where id = v_ticket and workspace_id = ws()) then v_ticket := null; end if;
    if v_task is not null then
      update project_tasks set assignee_id = v_user, updated_at = now(), milestone_id = coalesce(v_ms, milestone_id)
       where id = v_task and project_id = v_proj.id returning id, title into v_id, v_title;
      if v_id is null then raise exception 'That task isn''t on %.', v_proj.name; end if;
    else
      v_title := nullif(trim(p ->> 'title'), '');
      if v_title is null then raise exception 'Give the task a title.'; end if;
      insert into project_tasks (workspace_id, project_id, milestone_id, title, description, priority, assignee_id, due_date, estimate_hours, ticket_id, sort)
      values (v_proj.workspace_id, v_proj.id, v_ms, v_title, nullif(trim(p ->> 'description'), ''), coalesce(nullif(p ->> 'priority', ''), 'Normal'), v_user,
              nullif(p ->> 'due_date', '')::date, nullif(p ->> 'estimate_hours', '')::numeric, v_ticket,
              coalesce((select max(sort) + 1 from project_tasks where project_id = v_proj.id), 0))
      returning id into v_id;
    end if;
    if v_ticket is not null then
      perform desk_log(v_ticket, 'note', format('%s made this a task in %s, assigned to %s.', member_name(), v_proj.name, who.display_name));
    end if;
    return jsonb_build_object('kind', 'task', 'id', v_id, 'project_id', v_proj.id, 'who', who.display_name);
  end if;
  raise exception 'Pick a task, a milestone or a project role.';
end $$;
create or replace function public.proj_approver_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_admin() and current_setting('pulse.pm_rpc', true) is distinct from 'on'
     and new.approver_id is distinct from (case when tg_op = 'UPDATE' then old.approver_id end) then
    raise exception 'Only an admin can choose who approves time and expenses on a project.';
  end if;
  return new;
end $$;
drop trigger if exists proj_approver_guard on public.projects;
create trigger proj_approver_guard before insert or update of approver_id on public.projects
  for each row execute function public.proj_approver_guard();

-- ---------------------------------------------------------------- R3: a GitHub installation already linked to another workspace can't be taken over
create or replace function public.gh_app_connect(p_state text, p_installation bigint, p_account text) returns uuid
language plpgsql volatile security definer set search_path = public as $$
declare w uuid; who text; c gh_conns;
begin
  select workspace_id, created_by into w, who from gh_install_states where nonce = p_state and created_at > now() - interval '2 hours';
  if w is null then raise exception 'This GitHub connection link has expired. Click Connect GitHub again.'; end if;
  delete from gh_install_states where nonce = p_state;
  if exists (select 1 from gh_conns where installation_id = p_installation and workspace_id <> w) then
    raise exception 'That GitHub installation is connected to another Pulse workspace. Disconnect it there first.';
  end if;
  insert into gh_conns (workspace_id, method, installation_id, account, connected_by) values (w, 'app', p_installation, p_account, who)
  on conflict (installation_id) do update set workspace_id = excluded.workspace_id, account = excluded.account, last_error = null,
     connected_by = excluded.connected_by, connected_at = now()
  returning * into c;
  -- the app replaces a token for the same account
  delete from gh_conns where workspace_id = w and method = 'token' and lower(account) = lower(p_account);
  insert into gh_config (workspace_id) values (w) on conflict do nothing;
  insert into activity (workspace_id, user_name, entity, action, summary) values (w, 'GitHub', 'team', 'update', 'Connected GitHub (' || coalesce(p_account, 'app') || ')');
  update gh_links set next_sync_at = null where workspace_id = w;
  perform gh_queue(w, null, 'repos', 1, gh_repos_path(c), c.id);
  return w;
end $$;
-- ---------------------------------------------------------------- R9: bid sources fetch only public https pages
create or replace function public.url_is_public(p text) returns boolean
language plpgsql immutable set search_path = pg_catalog as $$
declare h text;
begin
  if coalesce(p, '') !~* '^https://[^/\s]+' then return false; end if;
  h := lower(substring(p from '^https://(?:[^@/]*@)?([^/:?#]+)'));
  if h is null or h ~ '^[0-9.]+$' or h ~ ':' or h ~ '^\[' then return false; end if;      -- IP literals
  if h in ('localhost') or h ~ '(\.local|\.internal|\.localhost|\.lan|\.home|\.corp|\.svc|\.cluster)$' or h !~ '\.' then return false; end if;
  if h ~ '(^|\.)supabase\.(co|in|com)$' or h ~ '(^|\.)metadata\.' then return false; end if;
  return true;
end $$;
create or replace function public.src_url_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if not url_is_public(new.url) then raise exception 'Bid sources must be a public https:// web page.'; end if;
  return new;
end $$;
drop trigger if exists src_url_guard on public.fed_sources;
create trigger src_url_guard before insert or update of url on public.fed_sources
  for each row execute function public.src_url_guard();

-- ---------------------------------------------------------------- R10: limits on the public apply form

create table if not exists public.hire_apply_log (id bigint generated always as identity primary key, ip text not null, opening_id bigint, at timestamptz not null default now());
create index if not exists ix_hire_apply_log_ip on public.hire_apply_log (ip, at);
alter table public.hire_apply_log enable row level security;
revoke all on public.hire_apply_log from anon, authenticated;
create or replace function public.hire_apply(p_token text, p_name text, p_email text, p_phone text, p_location text, p_links jsonb,
    p_cover text, p_file_name text, p_file_mime text, p_file_b64 text) returns text
language plpgsql volatile security definer set search_path = public as $$
declare o hire_openings; cid bigint;
begin
  select * into o from hire_openings where apply_token = p_token and length(coalesce(p_token, '')) >= 32;
  if not found or o.status <> 'Open' or not ws_has_app_for(o.workspace_id, 'hiring') then raise exception 'This position is not taking applications right now.'; end if;
  if coalesce(trim(p_name), '') = '' or coalesce(p_email, '') !~* '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'Please enter your name and a valid email address.'; end if;
  if coalesce(p_file_b64, '') = '' then raise exception 'Please attach your resume.'; end if;
  if length(p_file_b64) > 7000000 then raise exception 'Your resume is too big (5 MB at most).'; end if;
  if coalesce(lower(p_file_name), '') !~ '\.(pdf|docx?|rtf|txt|odt)$' then raise exception 'Please attach your resume as a PDF or Word file.'; end if;
  if lower(coalesce(p_file_mime, '')) not in ('application/pdf', 'application/msword', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'application/rtf', 'text/rtf', 'text/plain', 'application/vnd.oasis.opendocument.text', '') then raise exception 'Please attach your resume as a PDF or Word file.'; end if;
  if exists (select 1 from hire_apply_log where ip = coalesce(agr_request_ip(), 'unknown') and at > now() - interval '1 hour' having count(*) >= 5) then
    raise exception 'Too many applications from this connection. Please try again in an hour.'; end if;
  insert into hire_apply_log (ip, opening_id) values (coalesce(agr_request_ip(), 'unknown'), o.id);
  if (select count(*) from hire_candidates where opening_id = o.id and created_at > now() - interval '1 day') >= 50 then
    raise exception 'We are receiving a lot of applications right now. Please try again tomorrow.'; end if;
  if exists (select 1 from hire_candidates where opening_id = o.id and lower(email) = lower(trim(p_email))) then
    raise exception 'You have already applied for this position with this email address. Thank you!'; end if;
  insert into hire_candidates (workspace_id, opening_id, name, email, phone, location, links, source, cover_letter, owner_id, updated_by)
  values (o.workspace_id, o.id, left(trim(p_name), 120), lower(trim(p_email)), left(p_phone, 40), left(p_location, 120),
    coalesce((select jsonb_object_agg(k, left(v, 300)) from jsonb_each_text(coalesce(p_links, '{}')) x(k, v)
               where k in ('linkedin', 'github', 'portfolio') and v ~* '^https?://'), '{}'),
    'Apply link', left(p_cover, 6000), o.hiring_manager, 'Apply link')
  returning id into cid;
  insert into hire_files (workspace_id, candidate_id, name, mime, size, data_b64, uploaded_by)
  values (o.workspace_id, cid, left(p_file_name, 200), left(p_file_mime, 100), (length(p_file_b64) * 3 / 4)::int, p_file_b64, 'Applicant');
  return 'Thank you, ' || split_part(trim(p_name), ' ', 1) || '. Your application for ' || o.title || ' has been received.';
end $$;
-- ---------------------------------------------------------------- R13: lookups that take a workspace id are for the server only
revoke execute on function public.ws_plan_for(uuid), public.ws_has_app_for(uuid, text) from public, anon, authenticated;
grant execute on function public.ws_plan_for(uuid), public.ws_has_app_for(uuid, text) to service_role;
revoke execute on function public.fed_me(uuid), public.fed_filter_default(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------- R15: invoices can only point at this workspace's contacts and projects
create or replace function public.fin_same_ws() returns trigger
language plpgsql security definer set search_path = public as $$
declare acc bigint; ws_of uuid;
begin
  acc := (to_jsonb(new) ->> case when tg_table_name = 'inv_invoices' then 'fin_account_id' else 'account_id' end)::bigint;
  if acc is not null then
    select workspace_id into ws_of from fin_accounts where id = acc;
    if ws_of is distinct from new.workspace_id then raise exception 'That account belongs to another workspace.'; end if;
  end if;
  if tg_table_name = 'fin_entries' and (to_jsonb(new) ->> 'project_id') is not null
     and not exists (select 1 from projects p where p.id = (to_jsonb(new) ->> 'project_id')::bigint and p.workspace_id = new.workspace_id) then
    raise exception 'That project belongs to another workspace.';
  end if;
  if tg_table_name = 'inv_invoices' then
    if (to_jsonb(new) ->> 'project_id') is not null and not exists (select 1 from projects p where p.id = (to_jsonb(new) ->> 'project_id')::bigint and p.workspace_id = new.workspace_id) then
      raise exception 'That project belongs to another workspace.'; end if;
    if (to_jsonb(new) ->> 'contact_id') is not null and not exists (select 1 from contacts c where c.id = (to_jsonb(new) ->> 'contact_id')::bigint and c.workspace_id = new.workspace_id) then
      raise exception 'That contact belongs to another workspace.'; end if;
  end if;
  return new;
end $$;
-- ---------------------------------------------------------------- R16: expense report numbers can't collide; assignees can only move their task's status
create or replace function public.exp_report_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if auth.uid() is not null and old.status not in ('Draft', 'Rejected') then raise exception 'This report is %. It can''t be deleted.', lower(old.status); end if;
    return old;
  end if;
  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtext('exp:' || new.workspace_id::text));
    new.number := coalesce((select max(number) from expense_reports where workspace_id = new.workspace_id), 0) + 1;
    new.status := 'Draft';
  elsif auth.uid() is not null and current_setting('pulse.exp_rpc', true) is distinct from 'on' then
    if old.user_id <> auth.uid() then raise exception 'Only the person who made a report can change it.'; end if;
    if old.status not in ('Draft', 'Rejected') then raise exception 'This report is %. Pull it back first.', lower(old.status); end if;
    new.status := old.status; new.user_id := old.user_id; new.number := old.number;
    new.submitted_at := old.submitted_at; new.decided_by := old.decided_by; new.decided_at := old.decided_at;
    new.paid_at := old.paid_at; new.paid_ref := old.paid_ref; new.paid_by := old.paid_by;
  end if;
  new.updated_at := now();
  return new;
end $$;
create or replace function public.task_assignee_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- staff edit tasks freely; an assignee who isn't staff may only change status and order
  if auth.uid() is null or staff_ws() is not null or current_setting('pulse.gh_sync', true) = 'on' then return new; end if;
  if (new.project_id, new.milestone_id, new.title, new.description, new.priority, new.assignee_id, new.due_date, new.estimate_hours, new.ticket_id,
      new.gh_link_id, new.gh_repo, new.gh_number, new.gh_url)
     is distinct from (old.project_id, old.milestone_id, old.title, old.description, old.priority, old.assignee_id, old.due_date, old.estimate_hours, old.ticket_id,
      old.gh_link_id, old.gh_repo, old.gh_number, old.gh_url) then
    raise exception 'You can update the status of your task. Ask the project manager to change anything else.';
  end if;
  return new;
end $$;
drop trigger if exists task_assignee_guard on public.project_tasks;
create trigger task_assignee_guard before update on public.project_tasks for each row execute function public.task_assignee_guard();

-- ---------------------------------------------------------------- B22: browser errors from any page (signed in or not), rate limited
create table if not exists public.client_errors (
  id bigint generated always as identity primary key, at timestamptz not null default now(), workspace_id uuid, user_id uuid,
  page text, message text, location text, agent text, ip text);
create index if not exists ix_client_errors_at on public.client_errors (at);
alter table public.client_errors enable row level security;
revoke all on public.client_errors from anon, authenticated;
create or replace function public.client_error_log(p_message text, p_where text default null, p_page text default null, p_agent text default null) returns void
language plpgsql volatile security definer set search_path = public as $$
declare v_ip text := coalesce(agr_request_ip(), 'unknown');
begin
  if (select count(*) from client_errors where ip = v_ip and at > now() - interval '10 minutes') >= 20 then return; end if;
  insert into client_errors (workspace_id, user_id, page, message, location, agent, ip)
  values (case when auth.uid() is not null then ws() end, auth.uid(), left(p_page, 200), left(p_message, 1000), left(p_where, 300), left(p_agent, 300), v_ip);
  delete from client_errors where at < now() - interval '90 days';
end $$;
revoke execute on function public.client_error_log(text, text, text, text) from public;
grant execute on function public.client_error_log(text, text, text, text) to anon, authenticated;
-- operators read them in the SQL editor:  select * from client_errors order by at desc limit 50;

-- ---------------------------------------------------------------- B24: audit trail for money, time, roles and plans
create table if not exists public.audit_log (
  id bigint generated always as identity primary key, at timestamptz not null default now(), workspace_id uuid,
  actor uuid, actor_name text, tbl text not null, row_id text, op text not null, old_row jsonb, new_row jsonb);
create index if not exists ix_audit_log_ws on public.audit_log (workspace_id, at desc);
alter table public.audit_log enable row level security;
revoke all on public.audit_log from anon, authenticated;
grant select on public.audit_log to authenticated;
drop policy if exists audit_read on public.audit_log;
create policy audit_read on public.audit_log for select using (workspace_id = ws() and is_admin());
create or replace function public.audit_row() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end; n jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
begin
  -- file contents and tokens stay out of the log
  o := o - 'data_b64' - 'token_hash' - 'signature_data'; n := n - 'data_b64' - 'token_hash' - 'signature_data';
  if tg_op = 'UPDATE' and o = n then return new; end if;
  insert into audit_log (workspace_id, actor, actor_name, tbl, row_id, op, old_row, new_row)
  values (coalesce((n ->> 'workspace_id'), (o ->> 'workspace_id'), (n ->> 'id'), (o ->> 'id'))::uuid
            , auth.uid(), case when auth.uid() is not null then member_name() end, tg_table_name,
          coalesce(n ->> 'id', o ->> 'id'), tg_op, o, n);
  return case when tg_op = 'DELETE' then old else new end;
exception when invalid_text_representation then
  return case when tg_op = 'DELETE' then old else new end;   -- never block a change because of the log
end $$;
do $$ declare t text; begin
  foreach t in array array['fin_entries', 'fin_accounts', 'fin_budget', 'inv_invoices', 'time_entries', 'timesheets', 'expense_reports', 'expense_items',
                           'profiles', 'workspaces', 'agreements', 'onboardings', 'project_costs'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists audit_row on public.%I', t);
      execute format('create trigger audit_row after insert or update or delete on public.%I for each row execute function public.audit_row()', t);
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------- B27: indexes for the 77 foreign keys that had none
create index if not exists ix_agreement_events_workspace_id on public.agreement_events (workspace_id);
create index if not exists ix_agreement_files_agreement_id on public.agreement_files (agreement_id);
create index if not exists ix_agreement_files_workspace_id on public.agreement_files (workspace_id);
create index if not exists ix_agreement_signers_user_id on public.agreement_signers (user_id);
create index if not exists ix_agreement_signers_workspace_id on public.agreement_signers (workspace_id);
create index if not exists ix_agreement_templates_workspace_id on public.agreement_templates (workspace_id);
create index if not exists ix_agreements_contact_id on public.agreements (contact_id);
create index if not exists ix_agreements_opportunity_id on public.agreements (opportunity_id);
create index if not exists ix_agreements_owner_id on public.agreements (owner_id);
create index if not exists ix_agreements_parent_id on public.agreements (parent_id);
create index if not exists ix_agreements_project_id on public.agreements (project_id);
create index if not exists ix_calendar_accounts_workspace_id on public.calendar_accounts (workspace_id);
create index if not exists ix_chief_briefs_workspace_id on public.chief_briefs (workspace_id);
create index if not exists ix_doc_compliance_owner_id on public.doc_compliance (owner_id);
create index if not exists ix_doc_policy_acks_workspace_id on public.doc_policy_acks (workspace_id);
create index if not exists ix_expense_items_receipt_id on public.expense_items (receipt_id);
create index if not exists ix_expense_items_workspace_id on public.expense_items (workspace_id);
create index if not exists ix_expense_receipts_user_id on public.expense_receipts (user_id);
create index if not exists ix_expense_receipts_workspace_id on public.expense_receipts (workspace_id);
create index if not exists ix_expense_reports_decided_by on public.expense_reports (decided_by);
create index if not exists ix_expense_reports_paid_by on public.expense_reports (paid_by);
create index if not exists ix_expense_reports_user_id on public.expense_reports (user_id);
create index if not exists ix_fed_notices_funding_id on public.fed_notices (funding_id);
create index if not exists ix_fed_notices_opportunity_id on public.fed_notices (opportunity_id);
create index if not exists ix_fed_notices_src_id on public.fed_notices (src_id);
create index if not exists ix_fed_searches_owner_id on public.fed_searches (owner_id);
create index if not exists ix_fin_entries_account_id on public.fin_entries (account_id);
create index if not exists ix_fin_entries_created_by on public.fin_entries (created_by);
create index if not exists ix_fin_entries_project_id on public.fin_entries (project_id);
create index if not exists ix_fin_map_account_id on public.fin_map (account_id);
create index if not exists ix_gh_calls_conn_id on public.gh_calls (conn_id);
create index if not exists ix_gh_calls_link_id on public.gh_calls (link_id);
create index if not exists ix_gh_install_states_workspace_id on public.gh_install_states (workspace_id);
create index if not exists ix_gh_people_user_id on public.gh_people (user_id);
create index if not exists ix_hire_candidates_onboarding_id on public.hire_candidates (onboarding_id);
create index if not exists ix_hire_candidates_owner_id on public.hire_candidates (owner_id);
create index if not exists ix_hire_candidates_workspace_id on public.hire_candidates (workspace_id);
create index if not exists ix_hire_events_workspace_id on public.hire_events (workspace_id);
create index if not exists ix_hire_files_workspace_id on public.hire_files (workspace_id);
create index if not exists ix_hire_openings_hiring_manager on public.hire_openings (hiring_manager);
create index if not exists ix_hire_scores_candidate_id on public.hire_scores (candidate_id);
create index if not exists ix_hire_scores_interviewer_id on public.hire_scores (interviewer_id);
create index if not exists ix_hire_scores_workspace_id on public.hire_scores (workspace_id);
create index if not exists ix_inv_invoices_contact_id on public.inv_invoices (contact_id);
create index if not exists ix_inv_invoices_fin_account_id on public.inv_invoices (fin_account_id);
create index if not exists ix_inv_invoices_project_id on public.inv_invoices (project_id);
create index if not exists ix_meetings_organizer_id on public.meetings (organizer_id);
create index if not exists ix_onboarding_files_uploaded_by on public.onboarding_files (uploaded_by);
create index if not exists ix_onboarding_files_workspace_id on public.onboarding_files (workspace_id);
create index if not exists ix_onboardings_owner_id on public.onboardings (owner_id);
create index if not exists ix_onboardings_user_id on public.onboardings (user_id);
create index if not exists ix_org_departments_workspace_id on public.org_departments (workspace_id);
create index if not exists ix_org_positions_department_id on public.org_positions (department_id);
create index if not exists ix_org_positions_onboarding_id on public.org_positions (onboarding_id);
create index if not exists ix_org_positions_opening_id on public.org_positions (opening_id);
create index if not exists ix_org_positions_reports_to on public.org_positions (reports_to);
create index if not exists ix_org_positions_user_id on public.org_positions (user_id);
create index if not exists ix_project_costs_agreement_id on public.project_costs (agreement_id);
create index if not exists ix_project_costs_expense_item_id on public.project_costs (expense_item_id);
create index if not exists ix_project_costs_workspace_id on public.project_costs (workspace_id);
create index if not exists ix_project_milestones_gh_link_id on public.project_milestones (gh_link_id);
create index if not exists ix_project_milestones_owner_id on public.project_milestones (owner_id);
create index if not exists ix_project_milestones_workspace_id on public.project_milestones (workspace_id);
create index if not exists ix_project_people_user_id on public.project_people (user_id);
create index if not exists ix_project_people_workspace_id on public.project_people (workspace_id);
create index if not exists ix_project_risks_owner_id on public.project_risks (owner_id);
create index if not exists ix_project_risks_workspace_id on public.project_risks (workspace_id);
create index if not exists ix_project_tasks_gh_link_id on public.project_tasks (gh_link_id);
create index if not exists ix_project_tasks_milestone_id on public.project_tasks (milestone_id);
create index if not exists ix_project_tasks_ticket_id on public.project_tasks (ticket_id);
create index if not exists ix_project_updates_workspace_id on public.project_updates (workspace_id);
create index if not exists ix_projects_approver_id on public.projects (approver_id);
create index if not exists ix_projects_manager_id on public.projects (manager_id);
create index if not exists ix_reminders_workspace_id on public.reminders (workspace_id);
create index if not exists ix_tickets_asset_id on public.tickets (asset_id);
create index if not exists ix_tickets_software_id on public.tickets (software_id);
create index if not exists ix_time_entries_workspace_id on public.time_entries (workspace_id);

-- ---------------------------------------------------------------- B21: a stray zero-argument copy made new_company_code() ambiguous
drop function if exists public.new_company_code();

-- ---------------------------------------------------------------- B26: row-level security helpers evaluated once per query, not once per row
-- Rewrites ws(), staff_ws(), team_ws(), is_admin(), is_member(), auth.uid() and ws_has_app('x') in every policy as (select ...),
-- which Postgres runs once. Re-run after schema.sql (it recreates the policies), or call it yourself: select pulse_optimize_policies();
create or replace function public.pulse_optimize_policies() returns int
language plpgsql volatile set search_path = public as $$
declare r record; q text; c text; n int := 0;
  pat text := '(?<!select )\m((ws|staff_ws|team_ws|is_admin|is_member)\(\)|auth\.uid\(\)|ws_has_app\(''[a-z_]+''::text\))';
begin
  for r in select * from pg_policies where schemaname = 'public' loop
    q := case when r.qual is not null then regexp_replace(r.qual, pat, '(select \1)', 'gi') end;
    c := case when r.with_check is not null then regexp_replace(r.with_check, pat, '(select \1)', 'gi') end;
    if q is distinct from r.qual or c is distinct from r.with_check then
      execute format('alter policy %I on public.%I', r.policyname, r.tablename)
        || case when q is not null then format(' using (%s)', q) else '' end
        || case when c is not null then format(' with check (%s)', c) else '' end;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke execute on function public.pulse_optimize_policies() from public, anon, authenticated;
select public.pulse_optimize_policies();

-- ---------------------------------------------------------------- B28: Opportunities counts are cached until the notices or the filter change
create table if not exists public.fed_counts_cache (workspace_id uuid primary key, k text not null, result jsonb not null, at timestamptz not null default now());
alter table public.fed_counts_cache enable row level security;
revoke all on public.fed_counts_cache from anon, authenticated;
create or replace function public.fed_counts_compute() returns jsonb
language plpgsql stable security definer set search_path = public, pg_catalog as $$
declare f jsonb := fed_filter_get(); on_ boolean; mn jsonb; r jsonb;
begin
  if staff_ws() is null or not ws_has_app('opportunities') then return jsonb_build_object('new', 0, 'by_source', '{}'::jsonb, 'by_search', '{}'::jsonb, 'hidden', '{}'::jsonb); end if;
  on_ := coalesce((f ->> 'enabled')::boolean, true);
  mn := fed_me(staff_ws());
  with n as (
    select n.source, n.source || '|' || lower(regexp_replace(coalesce(n.title, ''), '\s+', ' ', 'g')) || '|' || coalesce(n.response_deadline::date::text, '') k,
           n.notice_id, case when on_ then fed_rel(n, f, mn) ->> 'hide' end hide_
      from fed_notices n
     where n.workspace_id = staff_ws() and n.status = 'New'
       and (n.source in ('BidMatch', 'Web') or exists (select 1 from fed_matches m where m.workspace_id = n.workspace_id and m.notice_id = n.notice_id)))
  select jsonb_build_object(
    'new', (select count(distinct k) from n where hide_ is null and source in ('SAM.gov', 'Grants.gov')),
    'by_source', coalesce((select jsonb_object_agg(source, c) from (select source, count(distinct k) c from n where hide_ is null group by source) z), '{}'),
    'hidden', coalesce((select jsonb_object_agg(source, c) from (select source, count(distinct k) c from n where hide_ is not null group by source) z), '{}'),
    'by_search', coalesce((select jsonb_object_agg(search_id, c) from (select m.search_id, count(*) c from fed_matches m join n on n.notice_id = m.notice_id
                                     where m.workspace_id = staff_ws() and n.hide_ is null group by m.search_id) z), '{}'))
  into r from (select 1) one;
  return r;
end $$;
create or replace function public.fed_counts() returns jsonb
language plpgsql volatile security definer set search_path = public, pg_catalog as $$
declare w uuid := staff_ws(); k text; r jsonb;
begin
  if w is null or not ws_has_app('opportunities') then return fed_counts_compute(); end if;
  k := md5(fed_filter_get()::text || fed_me(w)::text
       || coalesce((select count(*)::text || '|' || coalesce(max(updated_at)::text, '') from fed_notices where workspace_id = w and status = 'New'), '')
       || coalesce((select count(*)::text || '|' || coalesce(max(created_at)::text, '') from fed_matches where workspace_id = w), ''));
  select result into r from fed_counts_cache where workspace_id = w and fed_counts_cache.k = fed_counts.k and at > now() - interval '30 minutes';
  if r is not null then return r; end if;
  r := fed_counts_compute();
  insert into fed_counts_cache (workspace_id, k, result, at) values (w, k, r, now())
  on conflict (workspace_id) do update set k = excluded.k, result = excluded.result, at = now();
  return r;
end $$;
revoke execute on function public.fed_counts_compute() from public, anon, authenticated;
revoke execute on function public.fed_counts() from public, anon;
grant execute on function public.fed_counts() to authenticated;

-- ---------------------------------------------------------------- B29: GitHub sync every 5 minutes (webhooks bring changes in sooner)
do $$ begin
  perform cron.schedule('pulse-github', '*/5 * * * *', 'select public.gh_tick()');
exception when others then raise notice 'pg_cron schedule not changed (%).', sqlerrm; end $$;

insert into public.pulse_migrations (name) values ('fix_20261129b_review_fixes') on conflict (name) do update set applied_at = now();
select 'Code review fixes applied' as status,
  (select count(*) from pg_policies where schemaname = 'public' and (qual ~* 'select ws\(\)' or with_check ~* 'select ws\(\)')) as optimized_policies,
  (select count(*) from pulse_migrations) as migrations_recorded;
