-- ============================================================
-- Cool-Tec Webseite – Datenbank KOMPLETT einrichten (Supabase / PostgreSQL)
-- Für eine NEUE, leere Datenbank: Supabase → SQL Editor → diese Datei einfügen → „Run“.
-- Legt an: Tabellen cooltec_content / cooltec_messages / cooltec_editors, alle Rechte (Row Level Security),
-- Funktionen für CMS-Anmeldung und Benutzerverwaltung, Bilder-Speicher „cooltec-media“.
-- Kann gefahrlos mehrfach ausgeführt werden (if not exists / or replace).
-- ============================================================
create extension if not exists pgcrypto with schema extensions;

create or replace function public.touch_updated_at() returns trigger
language plpgsql set search_path to '' as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- Wer darf im CMS bearbeiten? (E-Mail-Adressen von Supabase-Auth-Benutzern)
create table if not exists public.cooltec_editors (
  email      text primary key,
  created_at timestamptz not null default now()
);
alter table public.cooltec_editors enable row level security;
revoke all on public.cooltec_editors from anon, authenticated;

create or replace function public.cooltec_is_editor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.cooltec_editors e where lower(e.email) = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;
revoke all on function public.cooltec_is_editor() from public;
grant execute on function public.cooltec_is_editor() to anon, authenticated;

-- Alle Inhalte: eine Zeile = ein Eintrag (collection: settings, projects, partners, services, pages)
create table if not exists public.cooltec_content (
  collection  text        not null,
  id          text        not null,
  data        jsonb       not null default '{}'::jsonb,
  sort        integer     not null default 0,
  published   boolean     not null default true,
  updated_at  timestamptz not null default now(),
  primary key (collection, id)
);

drop trigger if exists cooltec_content_touch on public.cooltec_content;
create trigger cooltec_content_touch before update on public.cooltec_content
for each row execute function public.touch_updated_at();

alter table public.cooltec_content enable row level security;

drop policy if exists "cooltec: Web liest veröffentlichte Inhalte" on public.cooltec_content;
create policy "cooltec: Web liest veröffentlichte Inhalte" on public.cooltec_content
  for select to anon, authenticated using (published or public.cooltec_is_editor());

drop policy if exists "cooltec: Redakteure bearbeiten" on public.cooltec_content;
create policy "cooltec: Redakteure bearbeiten" on public.cooltec_content
  for all to authenticated using (public.cooltec_is_editor()) with check (public.cooltec_is_editor());

grant select on public.cooltec_content to anon, authenticated;
grant insert, update, delete on public.cooltec_content to authenticated;

-- Kontaktformular: jeder darf einfügen, nur Redakteure lesen
create table if not exists public.cooltec_messages (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  name        text not null check (char_length(name) between 1 and 200),
  email       text not null check (char_length(email) between 3 and 200),
  phone       text check (char_length(phone) <= 60),
  subject     text check (char_length(subject) <= 200),
  message     text not null check (char_length(message) between 1 and 5000),
  status      text not null default 'neu' check (status in ('neu', 'in Arbeit', 'erledigt'))
);
alter table public.cooltec_messages enable row level security;

drop policy if exists "cooltec: jeder sendet Nachrichten" on public.cooltec_messages;
create policy "cooltec: jeder sendet Nachrichten" on public.cooltec_messages
  for insert to anon, authenticated with check (status = 'neu');

drop policy if exists "cooltec: Redakteure lesen Nachrichten" on public.cooltec_messages;
create policy "cooltec: Redakteure lesen Nachrichten" on public.cooltec_messages
  for all to authenticated using (public.cooltec_is_editor()) with check (public.cooltec_is_editor());

grant insert on public.cooltec_messages to anon, authenticated;
grant select, update, delete on public.cooltec_messages to authenticated;

-- Bilder aus dem CMS: öffentlicher Bucket "cooltec-media"
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cooltec-media', 'cooltec-media', true, 10485760, array['image/png','image/jpeg','image/webp','image/gif','image/svg+xml','application/pdf'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "cooltec: Redakteure laden hoch" on storage.objects;
create policy "cooltec: Redakteure laden hoch" on storage.objects
  for insert to authenticated with check (bucket_id = 'cooltec-media' and public.cooltec_is_editor());

drop policy if exists "cooltec: Redakteure ändern Dateien" on storage.objects;
create policy "cooltec: Redakteure ändern Dateien" on storage.objects
  for update to authenticated using (bucket_id = 'cooltec-media' and public.cooltec_is_editor());

drop policy if exists "cooltec: Redakteure löschen Dateien" on storage.objects;
create policy "cooltec: Redakteure löschen Dateien" on storage.objects
  for delete to authenticated using (bucket_id = 'cooltec-media' and public.cooltec_is_editor());


-- ------------------------------------------------------------
-- Benutzerverwaltung (Rollen admin/editor)
-- ------------------------------------------------------------
alter table public.cooltec_editors add column if not exists name text;
alter table public.cooltec_editors add column if not exists role text not null default 'editor';
alter table public.cooltec_editors add column if not exists created_auth boolean not null default false;
alter table public.cooltec_editors drop constraint if exists cooltec_editors_role_check;
alter table public.cooltec_editors add constraint cooltec_editors_role_check check (role in ('admin', 'editor'));

CREATE OR REPLACE FUNCTION public.cooltec_is_admin()
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select exists (select 1 from public.cooltec_editors e where lower(e.email) = lower(coalesce(auth.jwt() ->> 'email', '')) and e.role = 'admin');
$function$;

CREATE OR REPLACE FUNCTION public.cooltec_list_editors()
 RETURNS TABLE(email text, name text, role text, created_at timestamp with time zone, last_sign_in_at timestamp with time zone)
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public', 'auth'
AS $function$
begin
  if not public.cooltec_is_editor() then raise exception 'Keine Berechtigung'; end if;
  return query
    select e.email, e.name, e.role, e.created_at, u.last_sign_in_at
    from public.cooltec_editors e left join auth.users u on lower(u.email) = lower(e.email)
    order by e.role, e.created_at;
end $function$;

CREATE OR REPLACE FUNCTION public.cooltec_create_editor(p_email text, p_password text, p_name text, p_role text DEFAULT 'editor'::text)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'auth', 'extensions'
AS $function$
declare
  em text := lower(trim(p_email));
  uid uuid;
begin
  if not public.cooltec_is_admin() then raise exception 'Nur Admins dürfen Benutzer anlegen'; end if;
  if em !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then raise exception 'Ungültiger Benutzername/E-Mail'; end if;
  if length(coalesce(p_password, '')) < 10 then raise exception 'Das Passwort muss mindestens 10 Zeichen haben'; end if;
  if p_role not in ('admin', 'editor') then raise exception 'Ungültige Rolle'; end if;
  if exists (select 1 from public.cooltec_editors where lower(email) = em) then raise exception 'Diesen Benutzer gibt es schon'; end if;
  select id into uid from auth.users where lower(email) = em;
  if uid is null then
    uid := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at, confirmation_token, email_change, email_change_token_new, recovery_token)
    values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', em, crypt(p_password, gen_salt('bf', 10)), now(),
            '{"provider":"email","providers":["email"]}', jsonb_build_object('name', p_name), now(), now(), '', '', '', '');
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), uid, uid::text, jsonb_build_object('sub', uid::text, 'email', em, 'email_verified', true), 'email', now(), now(), now());
    insert into public.cooltec_editors (email, name, role, created_auth) values (em, nullif(trim(p_name), ''), p_role, true);
    return 'angelegt';
  else
    insert into public.cooltec_editors (email, name, role, created_auth) values (em, nullif(trim(p_name), ''), p_role, false);
    return 'freigeschaltet';
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.cooltec_set_password(p_email text, p_password text)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'auth', 'extensions'
AS $function$
declare em text := lower(trim(p_email));
begin
  if not public.cooltec_is_admin() then raise exception 'Nur Admins dürfen Passwörter setzen'; end if;
  if length(coalesce(p_password, '')) < 10 then raise exception 'Das Passwort muss mindestens 10 Zeichen haben'; end if;
  if not exists (select 1 from public.cooltec_editors where lower(email) = em and created_auth) then
    raise exception 'Dieses Konto wurde nicht im CMS angelegt – Passwort bitte über „Passwort vergessen“ ändern';
  end if;
  update auth.users set encrypted_password = crypt(p_password, gen_salt('bf', 10)), updated_at = now() where lower(email) = em;
end $function$;

CREATE OR REPLACE FUNCTION public.cooltec_set_role(p_email text, p_role text)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare em text := lower(trim(p_email));
begin
  if not public.cooltec_is_admin() then raise exception 'Nur Admins dürfen Rollen ändern'; end if;
  if em = lower(coalesce(auth.jwt() ->> 'email', '')) then raise exception 'Die eigene Rolle kann man nicht ändern'; end if;
  if p_role not in ('admin', 'editor') then raise exception 'Ungültige Rolle'; end if;
  update public.cooltec_editors set role = p_role where lower(email) = em;
end $function$;

CREATE OR REPLACE FUNCTION public.cooltec_remove_editor(p_email text)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'auth'
AS $function$
declare em text := lower(trim(p_email)); own boolean;
begin
  if not public.cooltec_is_admin() then raise exception 'Nur Admins dürfen Benutzer entfernen'; end if;
  if em = lower(coalesce(auth.jwt() ->> 'email', '')) then raise exception 'Man kann sich nicht selbst entfernen'; end if;
  select created_auth into own from public.cooltec_editors where lower(email) = em;
  if own is null then raise exception 'Benutzer nicht gefunden'; end if;
  delete from public.cooltec_editors where lower(email) = em;
  if own then delete from auth.users where lower(email) = em; end if;
end $function$;

revoke all on function public.cooltec_is_admin() from public;
revoke all on function public.cooltec_list_editors() from public;
revoke all on function public.cooltec_create_editor(text, text, text, text) from public;
revoke all on function public.cooltec_set_password(text, text) from public;
revoke all on function public.cooltec_set_role(text, text) from public;
revoke all on function public.cooltec_remove_editor(text) from public;
grant execute on function public.cooltec_is_admin() to authenticated;
grant execute on function public.cooltec_list_editors() to authenticated;
grant execute on function public.cooltec_create_editor(text, text, text, text) to authenticated;
grant execute on function public.cooltec_set_password(text, text) to authenticated;
grant execute on function public.cooltec_set_role(text, text) to authenticated;
grant execute on function public.cooltec_remove_editor(text) to authenticated;
