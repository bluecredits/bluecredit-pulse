-- ================================================================ fix 20261129a · signing links
-- Production's sign_lookup and sign_submit still called pgcrypto's digest(), which lives in the
-- "extensions" schema and isn't on these functions' search_path, so every signing link failed with
-- "function digest(text, unknown) does not exist". Use pulse_sha256() (built-in sha256), the same
-- hash agr_send and agr_new_link use to make the token and the document hash. Safe to run again.

create or replace function public.sign_lookup(p_token text)
returns agreement_signers language plpgsql stable security definer set search_path = public as $$
declare s agreement_signers;
begin
  select * into s from agreement_signers where token_hash = pulse_sha256(coalesce(p_token, ''));
  if not found then raise exception 'This signing link isn''t valid. Ask the sender for a new one.'; end if;
  if s.token_expires_at < now() and s.status not in ('Signed', 'Declined') then raise exception 'This signing link has expired. Ask the sender for a new one.'; end if;
  return s;
end $$;
revoke execute on function public.sign_lookup(text) from public, anon, authenticated;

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
  if pulse_sha256(a.body_html) <> a.doc_hash then raise exception 'The document changed after it was sent. Ask the sender to send it again.'; end if;
  update agreement_signers set status = 'Signed', name = trim(p_name), title = coalesce(nullif(trim(p_title), ''), title), signed_at = now(), consent_at = now(),
    signature_kind = p_kind, signature_data = case when p_kind = 'typed' then left(trim(p_data), 120) else p_data end,
    ip = coalesce(agr_request_ip(), ip), user_agent = left(p_user_agent, 300)
  where id = s.id;
  perform agr_log(a.id, 'signed', trim(p_name) || ' signed (' || p_kind || ' signature) and agreed to sign electronically', trim(p_name));
  perform agr_maybe_execute(a.id);
  return sign_view(p_token);
end $$;
revoke execute on function public.sign_submit(text, text, text, text, text, boolean, text) from public;
grant execute on function public.sign_submit(text, text, text, text, text, boolean, text) to anon, authenticated;

select 'Signing links fixed' as status,
  (select count(*) from agreements where status = 'Out for signature' and pulse_sha256(body_html) = doc_hash) as open_agreements_ok;
