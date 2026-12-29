-- Quizabend: Datenbank, Zugriffsregeln und Bildspeicher.
-- Das Skript kann gefahrlos mehrfach ausgeführt werden.
--
-- Zugriff:
--   Spielleiter (Tabelle hosts)  darf alles lesen und schreiben.
--   Mitspieler (nicht angemeldet) dürfen nur drei Funktionen aufrufen:
--     get_live(quiz)        liefert die schon gezeigten Fragen, Lösungen erst nach der Auflösung
--     join_quiz(...)        meldet ein Handy mit eigenem Namen an, solange die Anmeldung offen ist
--     submit_answers(...)   gibt die Antworten eines Teams ab

create table if not exists public.hosts (
  user_id uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);
-- Höchstens ein Spielleiter
create unique index if not exists hosts_only_one on public.hosts ((true));

create table if not exists public.quizzes (
  id text primary key check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);
create table if not exists public.categories (
  quiz_id text not null references public.quizzes (id) on delete cascade,
  id text not null check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now(),
  primary key (quiz_id, id)
);
-- Vom Spielleiter übernommene Antworten je Team
create table if not exists public.answers (
  quiz_id text not null references public.quizzes (id) on delete cascade,
  id text not null,
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now(),
  primary key (quiz_id, id)
);
-- Was die Handys gerade sehen dürfen
create table if not exists public.live (
  id text primary key references public.quizzes (id) on delete cascade,
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);
-- Von den Handys abgegebene Antworten, ein Eintrag je Gerät
create table if not exists public.inbox (
  quiz_id text not null references public.quizzes (id) on delete cascade,
  id text not null,
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now(),
  primary key (quiz_id, id)
);

-- Ideen für Kategorien, unabhängig von einem Quiz. data: title, note, done, createdAt (Millisekunden)
create table if not exists public.ideas (
  id text primary key check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);

create or replace function public.bump_version() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.version := old.version + 1;
  new.updated_at := now();
  return new;
end $$;

create or replace function public.is_host() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.hosts h where h.user_id = (select auth.uid()));
$$;

-- Das erste angemeldete Konto wird Spielleiter, danach niemand mehr.
create or replace function public.claim_host() returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then return false; end if;
  insert into public.hosts (user_id) values (auth.uid()) on conflict do nothing;
  return public.is_host();
end $$;

create or replace function public.get_live(p_quiz text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select l.data from public.live l where l.id = p_quiz;
$$;

-- Legt eine Anmeldung in die inbox. Das Team selbst trägt die App des Spielleiters ein.
-- Ein Gerät hat höchstens eine Anmeldung, ein neuer Name ersetzt den alten.
create or replace function public.join_quiz(p_quiz text, p_device text, p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  l jsonb;
  nm text := btrim(regexp_replace(coalesce(p_name, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  tid text;
  key text := 'name~' || p_device;
begin
  if p_device is null or p_device !~ '^[A-Za-z0-9_-]{1,40}$' or nm = '' or length(nm) > 24 then
    raise exception 'ungültiger Name' using errcode = '22023';
  end if;
  tid := 'j' || substr(md5(p_quiz || '~' || p_device), 1, 16);
  -- nacheinander, damit zwei Handys nicht gleichzeitig denselben Namen bekommen
  perform pg_advisory_xact_lock(hashtext('join_quiz~' || p_quiz));
  select data into l from public.live where id = p_quiz;
  if l is null or (l ->> 'join') is distinct from 'true' then return jsonb_build_object('error', 'closed'); end if;
  if exists (select 1 from jsonb_array_elements(l -> 'teams') t where t ->> 'id' <> tid and lower(btrim(t ->> 'name')) = lower(nm))
     or exists (select 1 from public.inbox i where i.quiz_id = p_quiz and i.id like 'name~%' and i.id <> key and lower(i.data ->> 'n') = lower(nm)
       and not exists (select 1 from jsonb_array_elements(l -> 'teams') t where t ->> 'id' = i.data ->> 'id')) then
    return jsonb_build_object('error', 'taken');
  end if;
  if not exists (select 1 from public.inbox where quiz_id = p_quiz and id = key)
     and (jsonb_array_length(l -> 'teams') >= 40 or (select count(*) from public.inbox where quiz_id = p_quiz and id like 'name~%') >= 40) then
    return jsonb_build_object('error', 'full');
  end if;
  insert into public.inbox (quiz_id, id, data)
  values (p_quiz, key, jsonb_build_object('id', tid, 'n', nm, 'at', floor(extract(epoch from clock_timestamp()) * 1000)))
  on conflict (quiz_id, id) do update set data = excluded.data;
  return jsonb_build_object('id', tid);
end $$;

-- Liefert true, wenn die Antworten gespeichert sind, false, wenn Runde oder Team nicht mehr passen.
create or replace function public.submit_answers(p_quiz text, p_device text, p_team text, p_round text, p_answers jsonb)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  l jsonb;
  key text := p_team || '~' || p_device;
begin
  if p_device is null or p_device !~ '^[A-Za-z0-9_-]{1,40}$'
     or p_answers is null or jsonb_typeof(p_answers) <> 'object' or length(p_answers::text) > 100000 then
    raise exception 'ungültige Antworten' using errcode = '22023';
  end if;
  select data into l from public.live where id = p_quiz;
  if l is null or l ->> 'round' is distinct from p_round
     or not exists (select 1 from jsonb_array_elements(l -> 'teams') t where t ->> 'id' = p_team) then
    return false;
  end if;
  if not exists (select 1 from public.inbox where quiz_id = p_quiz and id = key)
     and (select count(*) from public.inbox where quiz_id = p_quiz) >= 200 then
    raise exception 'zu viele Geräte' using errcode = '54000';
  end if;
  insert into public.inbox (quiz_id, id, data)
  values (p_quiz, key, jsonb_build_object('t', p_team, 'round', p_round, 'a', p_answers))
  on conflict (quiz_id, id) do update set data = excluded.data;
  return true;
end $$;

do $$
declare t text;
begin
  foreach t in array array['quizzes', 'categories', 'answers', 'live', 'inbox', 'ideas'] loop
    execute format('drop trigger if exists bump_version on public.%I', t);
    execute format('create trigger bump_version before update on public.%I for each row execute function public.bump_version()', t);
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
    execute format('drop policy if exists "Spielleiter" on public.%I', t);
    execute format('create policy "Spielleiter" on public.%I for all to authenticated using ((select public.is_host())) with check ((select public.is_host()))', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- hosts ist nur über die Funktionen erreichbar
alter table public.hosts enable row level security;
revoke all on public.hosts from anon, authenticated;

revoke execute on function public.bump_version(), public.is_host(), public.claim_host(), public.get_live(text),
  public.join_quiz(text, text, text), public.submit_answers(text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.is_host(), public.claim_host() to authenticated;
grant execute on function public.get_live(text), public.join_quiz(text, text, text), public.submit_answers(text, text, text, text, jsonb) to anon, authenticated;

-- Bilder: lesbar für alle, die die zufällige Adresse kennen; ändern darf nur der Spielleiter.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('bilder', 'bilder', true, 10485760, array['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Spielleiter verwaltet Bilder" on storage.objects;
create policy "Spielleiter verwaltet Bilder" on storage.objects for all to authenticated
  using (bucket_id = 'bilder' and (select public.is_host()))
  with check (bucket_id = 'bilder' and (select public.is_host()));
