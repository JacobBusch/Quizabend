-- Quizabend: Datenbank, Zugriffsregeln und Bildspeicher.
-- Das Skript kann gefahrlos mehrfach ausgeführt werden.
--
-- Zugriff:
--   Spielleiter (Tabelle hosts)  darf alles lesen und schreiben.
--   Mitspieler (nicht angemeldet) dürfen nur diese Funktionen aufrufen, dazu die vier für Spiele am Ende der Datei:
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

-- ---------------------------------------------------------------------------
-- Spiele (Kniffel, Wizard, Phase 10, Skyjo Action, Elfer raus!, Doppelkopf, Stadt, Land, Fluss und 6 nimmt!). Unabhängig von den Quizzen.
--   games         eine Partie. data: kind ('kniffel' | 'wizard' | 'phase10' | 'skyjo' | 'elfer' | 'doko' | 'slf' | 'nimmt'),
--                 rule (Kniffel: 'bonus' | 'max', Wizard: 'pm1' | 'frei', Phase 10: 'orig' | 'ten'),
--                 phase ('lobby' | 'running' | 'ended'), createdAt, result (Endstand), next (ID der Folgepartie), w (alle außer Kniffel, siehe unten)
--   game_players  ein Block je Mitspieler. data: n (Name), at (Anmeldung), s (Einträge)
--                 d (Stadt, Land, Fluss: was gerade geschrieben wird, bleibt bis zum Stopp geheim)
--                 s.r enthält die Punkte früherer Runden, die schreibt nur die App des Spielleiters
-- Handys rufen nur get_game, join_game, enter_game, wizard_move, phase10_move, skyjo_move, elfer_move, doko_move, slf_move und nimmt_move auf und schreiben ausschließlich eigene Einträge.
-- ---------------------------------------------------------------------------
create table if not exists public.games (
  id text primary key check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);
create table if not exists public.game_players (
  game_id text not null references public.games (id) on delete cascade,
  id text not null check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null,
  version integer not null default 1,
  updated_at timestamptz not null default now(),
  primary key (game_id, id)
);

-- Die Kennung eines Mitspielers verrät nicht, zu welchem Gerät sie gehört.
create or replace function public.game_player_id(p_game text, p_device text) returns text
language sql immutable set search_path = '' as $$
  select 'p' || substr(md5(p_game || '~' || p_device), 1, 16);
$$;

create or replace function public.get_game(p_game text, p_device text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('kind', g.data ->> 'kind', 'rule', g.data ->> 'rule', 'phase', g.data ->> 'phase', 'next', g.data ->> 'next',
    'w', g.data -> 'w', 'v', g.version, 'me', public.game_player_id(p_game, p_device),
    'players', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'n', p.data ->> 'n', 's', coalesce(p.data -> 's', '{}'), 'v', p.version)
      order by (p.data ->> 'at')::numeric, p.id) from public.game_players p where p.game_id = g.id), '[]'))
  from public.games g where g.id = p_game;
$$;

-- Meldet ein Handy an oder ändert seinen Namen. { id } oder { error: "taken" | "full" | "closed" }
create or replace function public.join_game(p_game text, p_device text, p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  nm text := btrim(regexp_replace(coalesce(p_name, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  pid text := public.game_player_id(p_game, p_device);
begin
  if p_device is null or p_device !~ '^[A-Za-z0-9_-]{1,40}$' or nm = '' or length(nm) > 24 then
    raise exception 'ungültiger Name' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('join_game~' || p_game));
  if not exists (select 1 from public.games where id = p_game and data ->> 'phase' in ('lobby', 'running')) then
    return jsonb_build_object('error', 'closed');
  end if;
  if exists (select 1 from public.game_players where game_id = p_game and id <> pid and lower(data ->> 'n') = lower(nm)) then
    return jsonb_build_object('error', 'taken');
  end if;
  if not exists (select 1 from public.game_players where game_id = p_game and id = pid)
     and (select count(*) from public.game_players where game_id = p_game) >= 20 then
    return jsonb_build_object('error', 'full');
  end if;
  insert into public.game_players as t (game_id, id, data)
  values (p_game, pid, jsonb_build_object('n', nm, 'at', floor(extract(epoch from clock_timestamp()) * 1000), 's', '{}'::jsonb))
  on conflict (game_id, id) do update set data = t.data || jsonb_build_object('n', nm);
  return jsonb_build_object('id', pid);
end $$;

-- Trägt Felder in einen Kniffelblock ein. p_changes: Feld -> Wert, null leert das Feld.
--   1-6: Anzahl der Würfel, p3 p4 ch: Augensumme, fh ks gs kn: 1 geschafft, 0 gestrichen,
--   x: weitere Kniffel zu je 100 Punkten (Regel 'bonus'), "k": Höchstpunktzahl durch einen weiteren Kniffel (Regel 'max')
-- Nur der Spielleiter darf mit p_player für andere eintragen.
-- Liefert { s, v } oder null, wenn die Partie nicht läuft oder der Mitspieler nicht dabei ist.
create or replace function public.enter_game(p_game text, p_device text, p_player text, p_changes jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  rule text;
  pid text;
  sheet jsonb;
  k text;
  v jsonb;
  n integer;
  ok boolean;
  ver integer;
begin
  if p_changes is null or jsonb_typeof(p_changes) <> 'object' or length(p_changes::text) > 1000 then
    raise exception 'ungültiger Eintrag' using errcode = '22023';
  end if;
  if p_player is null then pid := public.game_player_id(p_game, p_device);
  elsif public.is_host() then pid := p_player;
  else raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  -- hält ein gleichzeitiges Beenden der Partie auf, bis der Eintrag gespeichert ist
  select data ->> 'rule' into rule from public.games where id = p_game and data ->> 'phase' = 'running' for share;
  if not found then return null; end if;
  select coalesce(data -> 's', '{}') into sheet from public.game_players where game_id = p_game and id = pid for update;
  if not found then return null; end if;
  for k, v in select * from jsonb_each(p_changes) loop
    if k not in ('1', '2', '3', '4', '5', '6', 'p3', 'p4', 'fh', 'ks', 'gs', 'kn', 'ch', 'x') then
      raise exception 'unbekanntes Feld' using errcode = '22023';
    end if;
    if jsonb_typeof(v) = 'null' then sheet := sheet - k; continue; end if;
    if v = '"k"'::jsonb then ok := rule = 'max' and k not in ('kn', 'x');
    elsif jsonb_typeof(v) = 'number' and v::text ~ '^[0-9]{1,2}$' then
      n := v::text::integer;
      ok := case when k in ('p3', 'p4', 'ch') then n = 0 or n between 5 and 30
                 when k in ('fh', 'ks', 'gs', 'kn') then n <= 1
                 when k = 'x' then rule = 'bonus' and n <= 12
                 else n <= 5 end;
    else ok := false; end if;
    if ok is not true then raise exception 'ungültiger Wert' using errcode = '22023'; end if;
    sheet := sheet || jsonb_build_object(k, v);
  end loop;
  -- weitere Kniffel zählen nur nach einem eingetragenen ersten
  if (sheet -> 'kn') is distinct from '1'::jsonb
     and (coalesce((sheet ->> 'x')::integer, 0) > 0 or exists (select 1 from jsonb_each(sheet) e where e.value = '"k"'::jsonb)) then
    raise exception 'erst den ersten Kniffel eintragen' using errcode = '22023';
  end if;
  update public.game_players set data = data || jsonb_build_object('s', sheet) where game_id = p_game and id = pid returning version into ver;
  return jsonb_build_object('s', sheet, 'v', ver);
end $$;

-- Wizard. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler im Uhrzeigersinn, first: Platz des ersten Gebers (ab 0), len: Zahl der Runden, names: Namen beim Start
--   rounds  je Runde b (Ansagen), c (Änderung der Ansage durch die Wolke), a (gemachte Stiche), alle je Mitspieler, und x (Bomben)
-- In Runde r (ab 0) gibt es r + 1 Karten. Angesagt wird reihum ab dem Platz nach dem Geber, der Geber zuletzt.
-- Bei Regel 'pm1' darf die Summe der Ansagen nicht der Zahl der Stiche entsprechen. Jede Bombe nimmt einen Stich weg.
-- p_move: { t, r, n }. t ist bid, unbid, cloud, bomb, tricks, next, nur für den Spielleiter auch start, end, reopen, edit.
-- Liefert den Stand wie get_game, bei einem abgelehnten Zug zusätzlich error, oder null, wenn es die Partie nicht gibt.
create or replace function public.wizard_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; rd jsonb; b jsonb; c jsonb; a jsonb;
  pid text; ps text[]; err text;
  cnt integer; r integer; n integer; x integer; cards integer; dealer integer; bids integer; pre integer;
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'n', '0') !~ '^-?[0-9]{1,2}$' or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,2}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen', 'edit')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'wizard' for update;
  if not found then return null; end if;
  w := g -> 'w';
  n := (p_move ->> 'n')::integer;

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    if cnt not between 3 and 6 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or (p_move ->> 'first')::integer not between 0 and cnt - 1 or (p_move ->> 'len')::integer not between 1 and 60 / cnt
       or coalesce(p_move ->> 'rule', '') not in ('pm1', 'frei') then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'rule', p_move ->> 'rule', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'first', (p_move ->> 'first')::integer, 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    if t <> 'end' and (r is null or r >= jsonb_array_length(w -> 'rounds') or (t <> 'edit' and r < jsonb_array_length(w -> 'rounds') - 1)) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not host and pid <> all (ps) or p_player is not null and p_player <> all (ps) then
      raise exception 'spielt nicht mit' using errcode = '22023';
    end if;
    rd := w -> 'rounds' -> r;
    cards := r + 1;
    b := coalesce(rd -> 'b', '{}'); c := coalesce(rd -> 'c', '{}'); a := coalesce(rd -> 'a', '{}'); x := coalesce((rd ->> 'x')::integer, 0);
    dealer := ((w ->> 'first')::integer + r) % cnt;
    select count(*), coalesce(sum(value::integer), 0) into bids, pre from jsonb_each_text(b);

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'bid' then
      if n is null or n not between 0 and cards then raise exception 'ungültige Ansage' using errcode = '22023'; end if;
      if bids >= cnt or pid <> ps[1 + (dealer + 1 + bids) % cnt] then err := 'turn';
      elsif g ->> 'rule' = 'pm1' and bids = cnt - 1 and pre + n = cards then err := 'sum';
      else b := b || jsonb_build_object(pid, n); end if;
    elsif t = 'unbid' then
      -- nur die letzte Ansage, damit Reihenfolge und Prüfung gültig bleiben
      if bids = 0 or a <> '{}' or c <> '{}' or x > 0 or (not host and pid <> ps[1 + (dealer + bids) % cnt]) then err := 'late';
      else b := b - ps[1 + (dealer + bids) % cnt]; end if;
    elsif t in ('cloud', 'bomb', 'tricks') and bids < cnt then
      err := 'stale';
    elsif t = 'cloud' then
      if n is null or n not between -2 and 2 or pid <> all (ps) or (b ->> pid)::integer + n not between 0 and cards then
        raise exception 'ungültige Änderung' using errcode = '22023';
      end if;
      c := case when n = 0 then c - pid else c || jsonb_build_object(pid, n) end;
    elsif t = 'bomb' then
      if n is null or n not between 0 and least(2, cards) then raise exception 'ungültige Bombe' using errcode = '22023'; end if;
      x := n;
    elsif t = 'tricks' then
      if n not between 0 and cards or pid <> all (ps) then raise exception 'ungültige Stichzahl' using errcode = '22023'; end if;
      a := case when n is null then a - pid else a || jsonb_build_object(pid, n) end;
    elsif t = 'next' then
      if (select count(*) from jsonb_object_keys(a)) < cnt or (select sum(value::integer) from jsonb_each_text(a)) <> cards - x then err := 'open';
      elsif cards >= (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
      elsif not host and pid <> ps[1 + (dealer + 1) % cnt] then err := 'turn';
      else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || '[{}]'); end if;
    elsif t = 'edit' then
      -- eine Runde im Nachhinein berichtigen, vollständig und mit passender Stichsumme
      b := p_move -> 'b'; c := coalesce(p_move -> 'c', '{}'); a := p_move -> 'a'; x := coalesce(n, 0);
      if x not between 0 and least(2, cards) or exists (select 1 from unnest(ps) p where
            coalesce(b ->> p, '') !~ '^[0-9]{1,2}$' or coalesce(a ->> p, '') !~ '^[0-9]{1,2}$' or coalesce(c ->> p, '0') !~ '^-?[0-2]$') then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      if exists (select 1 from unnest(ps) p where (b ->> p)::integer > cards or (b ->> p)::integer + coalesce((c ->> p)::integer, 0) not between 0 and cards)
         or (select sum((a ->> p)::integer) from unnest(ps) p) <> cards - x then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      select jsonb_object_agg(p, (b ->> p)::integer), jsonb_object_agg(p, (a ->> p)::integer),
             coalesce(jsonb_object_agg(p, (c ->> p)::integer) filter (where coalesce(c ->> p, '0')::integer <> 0), '{}')
        into b, a, c from unnest(ps) p;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    if t not in ('end', 'next') then
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('b', b, 'c', c, 'a', a, 'x', x));
    end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

-- Phase 10. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler im Uhrzeigersinn, first: Platz des ersten Gebers (ab 0), names: Namen beim Start,
--           len: letzte Phase (Regel 'orig') oder Zahl der Runden (Regel 'ten', alle rücken jede Runde eine Phase weiter)
--   rounds  je Runde e: Mitspieler -> { ok: Phase geschafft, c: [Zahlen 1-9, Zahlen 10-12, Aussetzen, Joker] auf der Hand }.
--           Wer keine Karten mehr hat, hat die Runde beendet, das gibt es je Runde genau einmal.
--           k: nur beim Stechen, die Mitspieler, die gleichauf liegen. Es gewinnt, wer zuerst keine Karten mehr hat.
-- p_move: { t, r, e }. t ist enter (e null leert den Eintrag), next, nur für den Spielleiter auch start, end, reopen, edit.
-- Antwort wie bei wizard_move.
create or replace function public.phase10_entry_ok(p_entry jsonb) returns boolean
language plpgsql immutable set search_path = '' as $$
declare c integer[];
begin
  if p_entry is null or jsonb_typeof(p_entry) <> 'object' or coalesce(jsonb_typeof(p_entry -> 'ok'), '') <> 'boolean'
     or coalesce(p_entry ->> 'c', '') !~ '^\[[0-9]{1,2}, [0-9]{1,2}, [0-9]{1,2}, [0-9]{1,2}\]$' then return false; end if;
  c := array(select x::integer from jsonb_array_elements_text(p_entry -> 'c') x);
  return c[1] + c[2] + c[3] + c[4] <= 10 and c[3] <= 4 and c[4] <= 8 and (c[1] + c[2] + c[3] + c[4] > 0 or (p_entry ->> 'ok')::boolean);
end $$;

-- Wer die letzte Phase geschafft und davon am wenigsten Punkte hat. Leer, solange niemand so weit ist.
create or replace function public.phase10_leaders(p_w jsonb) returns text[]
language sql immutable set search_path = '' as $$
  with s as (
    select p.id, p.i, count(*) filter (where (r -> 'e' -> p.id ->> 'ok')::boolean) as done,
      coalesce(sum((r #>> array['e', p.id, 'c', '0'])::integer * 5 + (r #>> array['e', p.id, 'c', '1'])::integer * 10
        + (r #>> array['e', p.id, 'c', '2'])::integer * 15 + (r #>> array['e', p.id, 'c', '3'])::integer * 25), 0) as pts
    from jsonb_array_elements_text(p_w -> 'order') with ordinality p(id, i) cross join jsonb_array_elements(p_w -> 'rounds') r
    where not r ? 'k' group by p.id, p.i
  ), f as (select * from s where done >= (p_w ->> 'len')::integer)
  select coalesce(array_agg(id order by i), '{}') from f where pts = (select min(pts) from f);
$$;

create or replace function public.phase10_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; rd jsonb; e jsonb; x jsonb;
  pid text; ps text[]; who text[]; lead text[] := '{}'; dealer text; err text;
  cnt integer; r integer; last integer; outs integer;
  none constant jsonb := '[0, 0, 0, 0]';
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,3}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen', 'edit')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'phase10' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    if cnt not between 2 and 6 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or coalesce(p_move ->> 'first', '') !~ '^[0-9]$' or (p_move ->> 'first')::integer >= cnt
       or coalesce(p_move ->> 'len', '') !~ '^([1-9]|10)$' or coalesce(p_move ->> 'rule', '') not in ('orig', 'ten') then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'rule', p_move ->> 'rule', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'first', (p_move ->> 'first')::integer, 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if t <> 'end' and (r is null or r > last or (t <> 'edit' and r < last)) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not host and pid <> all (ps) or p_player is not null and p_player <> all (ps) then
      raise exception 'spielt nicht mit' using errcode = '22023';
    end if;
    rd := w -> 'rounds' -> r;
    e := coalesce(rd -> 'e', '{}');
    who := case when rd ? 'k' then array(select jsonb_array_elements_text(rd -> 'k')) else ps end;
    x := nullif(p_move -> 'e', 'null');

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'enter' then
      if pid <> all (who) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      if x is null then e := e - pid;
      elsif not public.phase10_entry_ok(x) or (rd ? 'k' and x -> 'c' <> none) then
        raise exception 'ungültiger Eintrag' using errcode = '22023';
      elsif x -> 'c' = none and exists (select 1 from jsonb_each(e) o where o.key <> pid and o.value -> 'c' = none) then err := 'out';
      else e := e || jsonb_build_object(pid, jsonb_build_object('ok', x -> 'ok', 'c', x -> 'c')); end if;
      w := jsonb_set(w, array['rounds', r::text], rd || jsonb_build_object('e', e));
    elsif t = 'next' then
      select count(*) into outs from jsonb_each(e) o where o.value -> 'c' = none;
      if outs <> 1 or (not rd ? 'k' and (select count(*) from jsonb_object_keys(e)) < cnt) then err := 'missing';
      else
        if g ->> 'rule' = 'orig' and not rd ? 'k' then lead := public.phase10_leaders(w); end if;
        if rd ? 'k' or cardinality(lead) = 1 or (g ->> 'rule' = 'ten' and last + 1 >= (w ->> 'len')::integer) then
          g := g || '{"phase":"ended"}';
        else
          -- beim Stechen gibt der nächste, der noch mitspielt
          select s.p into dealer from (select ps[1 + ((w ->> 'first')::integer + last + 1 + i) % cnt] as p, i from generate_series(0, cnt - 1) i) s
            where cardinality(lead) = 0 or s.p = any (lead) order by s.i limit 1;
          if not host and pid <> dealer then err := 'turn';
          else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || jsonb_build_array(case when cardinality(lead) > 1 then jsonb_build_object('k', to_jsonb(lead)) else '{}'::jsonb end)); end if;
        end if;
      end if;
    elsif t = 'edit' then
      -- eine Runde im Nachhinein berichtigen, vollständig und mit genau einem Mitspieler ohne Karten
      if rd ? 'k' or x is null or jsonb_typeof(x) <> 'object' or exists (select 1 from unnest(ps) p where not public.phase10_entry_ok(x -> p))
         or (select count(*) from unnest(ps) p where x -> p -> 'c' = none) <> 1 then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      select jsonb_object_agg(p, jsonb_build_object('ok', x -> p -> 'ok', 'c', x -> p -> 'c')) into e from unnest(ps) p;
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('e', e));
      -- ein Stechen gilt nach der Berichtigung nicht mehr, ebenso eine leere Runde, wenn schon vorher jemand fertig war
      while w -> 'rounds' -> last ? 'k' loop
        w := jsonb_set(w, '{rounds}', (w -> 'rounds') - last); last := last - 1;
      end loop;
      if g ->> 'rule' = 'orig' and r < last and coalesce(w -> 'rounds' -> last -> 'e', '{}') = '{}' and cardinality(public.phase10_leaders(w)) > 0 then
        w := jsonb_set(w, '{rounds}', (w -> 'rounds') - last);
      end if;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

-- Skyjo Action. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler, names: Namen beim Start, len: bei so vielen Punkten endet die Partie (sonst 100)
--   rounds  je Runde x: wer sie beendet hat (alle Karten offen), e: Mitspieler -> eingetippte Punkte, noch ohne Verdopplung.
--           Verdoppelt wird für x, wenn die eigenen Punkte über 0 liegen und jemand anderes höchstens gleich viele hat.
-- p_move: { t, r }. t ist close (p: wer beendet hat, null nimmt es zurück, was: der bisher Eingetragene), enter (n, null leert den Eintrag), next,
-- nur für den Spielleiter auch start (order, len), end, reopen, edit (x, e). Antwort wie bei wizard_move.
create or replace function public.skyjo_top(p_w jsonb) returns integer
language sql immutable set search_path = '' as $$
  -- höchster Gesamtstand aus allen vollständigen Runden
  with r as (
    select x.r ->> 'x' as x, x.r -> 'e' as e from jsonb_array_elements(p_w -> 'rounds') x(r)
    where x.r ->> 'x' is not null and not exists (select 1 from jsonb_array_elements_text(p_w -> 'order') o(id) where (x.r -> 'e' -> o.id) is null)
  ), s as (
    select o.id, (r.e ->> o.id)::integer * case when o.id = r.x and (r.e ->> o.id)::integer > 0
      and exists (select 1 from jsonb_each_text(r.e) a where a.key <> o.id and a.value::integer <= (r.e ->> o.id)::integer) then 2 else 1 end as pts
    from r cross join jsonb_array_elements_text(p_w -> 'order') o(id)
  )
  select coalesce(max(t.sum), 0)::integer from (select sum(pts) as sum from s group by id) t;
$$;

create or replace function public.skyjo_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; rd jsonb; e jsonb; x jsonb;
  pid text; who text; ps text[]; err text;
  cnt integer; r integer; last integer;
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,3}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen', 'edit')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'skyjo' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    if cnt not between 2 and 10 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or coalesce(p_move ->> 'len', '') !~ '^[1-9][0-9]{1,2}$' then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if t <> 'end' and (r is null or r > last or (t <> 'edit' and r < last)) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not host and pid <> all (ps) or p_player is not null and p_player <> all (ps) then
      raise exception 'spielt nicht mit' using errcode = '22023';
    end if;
    rd := w -> 'rounds' -> r;
    e := coalesce(rd -> 'e', '{}');

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'close' then
      who := p_move ->> 'p';
      if who is not null and who <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      -- zwei tippen gleichzeitig: Der zweite Tipp gilt nur, wenn er den aktuellen Stand kannte
      if (rd ->> 'x') is distinct from (p_move ->> 'was') then err := 'closed';
      elsif who is null and e <> '{}' then err := 'entered';
      else w := jsonb_set(w, array['rounds', r::text], case when who is null then '{}'::jsonb else rd || jsonb_build_object('x', who) end); end if;
    elsif t = 'enter' then
      if pid <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      if rd ->> 'x' is null then err := 'stale';
      elsif p_move ->> 'n' is null then e := e - pid;
      elsif p_move ->> 'n' !~ '^-?[0-9]{1,3}$' or (p_move ->> 'n')::integer not between -50 and 300 then
        raise exception 'ungültige Punkte' using errcode = '22023';
      else e := e || jsonb_build_object(pid, (p_move ->> 'n')::integer); end if;
      w := jsonb_set(w, array['rounds', r::text], rd || jsonb_build_object('e', e));
    elsif t = 'next' then
      if rd ->> 'x' is null or (select count(*) from jsonb_object_keys(e)) < cnt then err := 'missing';
      elsif public.skyjo_top(w) >= (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
      -- wer beendet hat, fängt die nächste Runde an
      elsif not host and pid <> rd ->> 'x' then err := 'turn';
      else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || '[{}]'::jsonb); end if;
    elsif t = 'edit' then
      -- eine Runde im Nachhinein berichtigen, immer vollständig
      x := p_move -> 'e'; who := p_move ->> 'x';
      if who is null or who <> all (ps) or coalesce(jsonb_typeof(x), '') <> 'object' or exists (select 1 from unnest(ps) p
         where coalesce(x ->> p, '') !~ '^-?[0-9]{1,3}$' or (x ->> p)::integer not between -50 and 300) then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      select jsonb_object_agg(p, (x ->> p)::integer) into e from unnest(ps) p;
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('x', who, 'e', e));
      -- eine noch leere Runde fällt weg, wenn die Partie damit schon vorher zu Ende war
      if r < last and w -> 'rounds' -> last = '{}' and public.skyjo_top(w) >= (w ->> 'len')::integer then
        w := jsonb_set(w, '{rounds}', (w -> 'rounds') - last);
      end if;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

revoke execute on function public.skyjo_move(text, text, text, jsonb), public.skyjo_top(jsonb) from public, anon, authenticated;
grant execute on function public.skyjo_move(text, text, text, jsonb) to anon, authenticated;

-- Elfer raus!. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler, names: Namen beim Start, len: Zahl der Runden, null: offen, dann beendet der Spielleiter die Partie
--   rounds  je Runde x: wer zuerst alle Karten los war, e: Mitspieler -> Summe der Handkarten (Minuspunkte). Für x steht dort immer 0, für alle anderen mindestens 1.
-- p_move: { t, r }. t ist close (p: wer alle Karten los ist, null nimmt es zurück, was: der bisher Eingetragene), enter (n, null leert den Eintrag), next,
-- nur für den Spielleiter auch start (order, len), end, reopen, edit (x, e). Antwort wie bei wizard_move.
create or replace function public.elfer_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; rd jsonb; e jsonb; x jsonb;
  pid text; who text; ps text[]; err text;
  cnt integer; r integer; last integer;
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,3}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen', 'edit')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'elfer' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    if cnt not between 2 and 6 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or coalesce(p_move ->> 'len', '1') !~ '^[1-9][0-9]?$' then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if t <> 'end' and (r is null or r > last or (t <> 'edit' and r < last)) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not host and pid <> all (ps) or p_player is not null and p_player <> all (ps) then
      raise exception 'spielt nicht mit' using errcode = '22023';
    end if;
    rd := w -> 'rounds' -> r;
    e := coalesce(rd -> 'e', '{}');

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'close' then
      who := p_move ->> 'p';
      if who is not null and who <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      -- zwei tippen gleichzeitig: Der zweite Tipp gilt nur, wenn er den aktuellen Stand kannte
      if (rd ->> 'x') is distinct from (p_move ->> 'was') then err := 'closed';
      elsif who is null and e - coalesce(rd ->> 'x', '') <> '{}' then err := 'entered';
      elsif who is null then w := jsonb_set(w, array['rounds', r::text], '{}');
      else
        -- wer vorher als fertig galt, muss seine Karten noch eintragen
        e := (e - coalesce(rd ->> 'x', '')) || jsonb_build_object(who, 0);
        w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('x', who, 'e', e));
      end if;
    elsif t = 'enter' then
      if pid <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      if rd ->> 'x' is null or rd ->> 'x' = pid then err := 'stale';
      elsif p_move ->> 'n' is null then e := e - pid;
      elsif p_move ->> 'n' !~ '^[0-9]{1,3}$' or (p_move ->> 'n')::integer not between 1 and 840 then
        raise exception 'ungültige Punkte' using errcode = '22023';
      else e := e || jsonb_build_object(pid, (p_move ->> 'n')::integer); end if;
      w := jsonb_set(w, array['rounds', r::text], rd || jsonb_build_object('e', e));
    elsif t = 'next' then
      if rd ->> 'x' is null or (select count(*) from jsonb_object_keys(e)) < cnt then err := 'missing';
      elsif last + 1 >= (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
      -- die nächste Runde startet, wer diese gewonnen hat
      elsif not host and pid <> rd ->> 'x' then err := 'turn';
      elsif last >= 199 then err := 'stale';
      else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || '[{}]'::jsonb); end if;
    elsif t = 'edit' then
      -- eine Runde im Nachhinein berichtigen, immer vollständig
      x := p_move -> 'e'; who := p_move ->> 'x';
      if who is null or who <> all (ps) or coalesce(jsonb_typeof(x), '') <> 'object' or exists (select 1 from unnest(ps) p
         where p <> who and (coalesce(x ->> p, '') !~ '^[0-9]{1,3}$' or (x ->> p)::integer not between 1 and 840)) then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      select jsonb_object_agg(p, case when p = who then 0 else (x ->> p)::integer end) into e from unnest(ps) p;
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('x', who, 'e', e));
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

revoke execute on function public.elfer_move(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.elfer_move(text, text, text, jsonb) to anon, authenticated;

-- Doppelkopf. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler im Uhrzeigersinn, first: Platz des ersten Gebers (ab 0), names: Namen beim Start,
--           len: Zahl der Spiele oder 0 für offenes Ende
--   opt     Hausregeln: neun (mit Neunen), dbl (Re und Kontra verdoppeln), fang (Karlchen fangen zählt), bock (Bockrunden), cent (Cent je Punkt, 0 ohne Geld)
--   rounds  je Spiel e, sobald es eingetragen ist: { re: [ein oder zwei Mitspieler], solo (nur wenn einer allein spielt), a: Augen der Re-Partei,
--           n: 're' | 'ko' ohne Stich, s: [Ansage Re, Ansage Kontra] mit 0 nichts, 1 Re/Kontra, 2 keine 90, 3 keine 60, 4 keine 30, 5 schwarz,
--           f, d, k, c: [Re, Kontra] gefangene Füchse, Doppelköpfe, Karlchen im letzten Stich, gefangene Karlchen, b: löst eine Bockrunde aus, by: wer eingetragen hat }
--           Die Punkte rechnet die App daraus aus.
-- Zu fünft setzt der Geber aus, zu sechst auch, wer ihm gegenübersitzt.
-- p_move: { t, r, e, ch }. t ist enter (e null leert den Eintrag, ch: einen vorhandenen ändern), next, nur für den Spielleiter auch start, end, reopen.
-- Antwort wie bei wizard_move.
create or replace function public.doko_table(p_w jsonb, p_r integer) returns text[]
language sql immutable set search_path = '' as $$
  select array_agg(o.id order by o.i) from (
    select id, (i - 1 - (p_w ->> 'first')::integer - p_r % n + 2 * n) % n as i, n
    from jsonb_array_elements_text(p_w -> 'order') with ordinality x(id, i), lateral (select jsonb_array_length(p_w -> 'order') as n) l
  ) o where o.n = 4 or (o.i <> 0 and (o.n = 5 or o.i <> 3));
$$;

create or replace function public.doko_entry_ok(p_w jsonb, p_r integer, p_e jsonb) returns boolean
language plpgsql immutable set search_path = '' as $$
declare k text; m integer; re text[]; solo boolean; a integer; o jsonb := p_w -> 'opt';
begin
  if p_e is null or jsonb_typeof(p_e) <> 'object' or jsonb_typeof(p_e -> 're') is distinct from 'array' or coalesce(p_e ->> 'a', '') !~ '^[0-9]{1,3}$'
     or coalesce(p_e ->> 's', '') !~ '^\[[0-5], [0-5]\]$' or jsonb_typeof(p_e -> 'b') is distinct from 'boolean' then return false; end if;
  re := array(select distinct x from jsonb_array_elements_text(p_e -> 're') x);
  if cardinality(re) <> jsonb_array_length(p_e -> 're') or cardinality(re) not between 1 and 2 or not re <@ public.doko_table(p_w, p_r) then return false; end if;
  solo := cardinality(re) = 1;
  if solo and coalesce(p_e ->> 'solo', '') not in ('damen', 'buben', 'ass', 'farbe', 'still') or not solo and p_e ->> 'solo' is not null then return false; end if;
  a := (p_e ->> 'a')::integer;
  if a > 240 or coalesce(p_e ->> 'n', 're') not in ('re', 'ko') or (p_e ->> 'n' = 're' and a <> 0) or (p_e ->> 'n' = 'ko' and a <> 240) then return false; end if;
  -- höchstens zwei Füchse und zwei Karlchen, vier Doppelköpfe, ein letzter Stich. Im Solo gibt es keine Sonderpunkte
  foreach k in array array['f', 'd', 'k', 'c'] loop
    if coalesce(p_e ->> k, '') !~ '^\[[0-4], [0-4]\]$' then return false; end if;
    m := case when solo then 0 when k = 'd' then 4 when k = 'k' then 1 when k = 'c' and not (o ->> 'fang')::boolean then 0 else 2 end;
    if (p_e #>> array[k, '0'])::integer + (p_e #>> array[k, '1'])::integer > m then return false; end if;
  end loop;
  return (o ->> 'bock')::boolean or not (p_e ->> 'b')::boolean;
end $$;

create or replace function public.doko_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; o jsonb; x jsonb;
  pid text; ps text[]; err text;
  cnt integer; r integer; last integer;
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 2000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,3}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'doko' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    o := p_move -> 'opt';
    if cnt not between 4 and 6 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or coalesce(p_move ->> 'first', '') !~ '^[0-9]$' or (p_move ->> 'first')::integer >= cnt
       or coalesce(p_move ->> 'len', '') !~ '^[0-9]{1,2}$' or coalesce(o ->> 'cent', '') !~ '^[0-9]{1,3}$'
       or exists (select 1 from unnest(array['neun', 'dbl', 'fang', 'bock']) k where jsonb_typeof(o -> k) is distinct from 'boolean') then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'first', (p_move ->> 'first')::integer, 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'opt', jsonb_build_object('neun', o -> 'neun', 'dbl', o -> 'dbl', 'fang', o -> 'fang', 'bock', o -> 'bock', 'cent', (o ->> 'cent')::integer),
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if t <> 'end' and (r is null or r > last or (r < last and not (host and t = 'enter'))) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not host and pid <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
    x := nullif(p_move -> 'e', 'null');

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'enter' then
      -- einer trägt für alle ein: Wer gleichzeitig dasselbe Spiel einträgt, überschreibt nichts
      if w -> 'rounds' -> r ? 'e' and not coalesce((p_move ->> 'ch')::boolean, false) then err := 'taken';
      elsif x is null and r = last then w := jsonb_set(w, array['rounds', r::text], '{}');
      elsif not public.doko_entry_ok(w, r, x) then raise exception 'ungültiger Eintrag' using errcode = '22023';
      else
        w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('e', jsonb_build_object('re', x -> 're', 'solo', x -> 'solo', 'a', (x ->> 'a')::integer, 'n', x -> 'n',
          's', (x ->> 's')::jsonb, 'f', (x ->> 'f')::jsonb, 'd', (x ->> 'd')::jsonb, 'k', (x ->> 'k')::jsonb, 'c', (x ->> 'c')::jsonb, 'b', x -> 'b', 'by', case when pid = any (ps) then pid end)));
      end if;
    elsif t = 'next' then
      if not w -> 'rounds' -> r ? 'e' then err := 'missing';
      elsif last + 1 = (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
      elsif not host and pid <> ps[1 + ((w ->> 'first')::integer + last + 1) % cnt] then err := 'turn';
      elsif last >= 298 then g := g || '{"phase":"ended"}';
      else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || '[{}]'::jsonb); end if;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

revoke execute on function public.doko_table(jsonb, integer), public.doko_entry_ok(jsonb, integer, jsonb), public.doko_move(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.doko_move(text, text, text, jsonb) to anon, authenticated;

-- Stadt, Land, Fluss. Der Spielstand steht in games.data.w und wird nur hier geändert:
--   order    Mitspieler, names: Namen beim Start, cats: Kategorien, letters: Buchstaben im Topf, len: Zahl der Runden oder 0 für offenes Ende
--   rounds   je Runde { l: Buchstabe }, nach dem Stopp dazu x: Zeitpunkt (Sekunden), by: wer gestoppt hat (null: Spielleiter),
--            a: Mitspieler -> Wörter je Kategorie ('' ist leer), f: wessen Wörter vollständig angekommen sind,
--            p: Mitspieler -> { Kategorie ab 0: 0 | 5 | 10 | 20 }, nur von Hand geänderte Punkte. Alles andere rechnet die App aus.
-- Solange geschrieben wird, liegen die Wörter in game_players.data.d ({ r, a }). get_game gibt sie nicht heraus, niemand kann also spicken.
-- 20 Punkte gehen nur, wenn sonst niemand in der Kategorie Punkte hat.
-- p_move: { t, r, a, c, n }. t ist draft (Zwischenstand), final (endgültige Wörter kurz nach dem Stopp), stop, pts (n null: wieder automatisch), next,
--   nur für den Spielleiter auch start, words (Wörter für jemanden eintragen), end, reopen. Antwort wie bei wizard_move.
create or replace function public.slf_words(p_a jsonb, p_n integer) returns jsonb
language sql immutable set search_path = '' as $$
  -- der vorgegebene Buchstabe allein ist noch kein Wort
  select jsonb_agg(case when length(s.t) < 2 then '' else s.t end order by s.i) from (
    select i, left(btrim(regexp_replace(coalesce(case when jsonb_typeof(p_a) = 'array' then p_a ->> i end, ''), '[[:space:][:cntrl:]]+', ' ', 'g')), 40) as t
    from generate_series(0, p_n - 1) i
  ) s;
$$;

-- Hat jemand anderes in dieser Kategorie Punkte?
create or replace function public.slf_others(p_rd jsonb, p_player text, p_c integer) returns boolean
language sql immutable set search_path = '' as $$
  select exists (select 1 from jsonb_each(coalesce(p_rd -> 'a', '{}')) e
    where e.key <> p_player and coalesce(e.value ->> p_c, '') <> '' and coalesce((p_rd #>> array['p', e.key, p_c::text])::integer, 10) > 0);
$$;

create or replace function public.slf_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; rd jsonb; o jsonb;
  pid text; ps text[]; cs text[]; ls text; l text; err text;
  cnt integer; r integer; last integer; c integer; n integer;
  now_s integer := floor(extract(epoch from clock_timestamp()));
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,2}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'words', 'end', 'reopen')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  r := (p_move ->> 'r')::integer;

  -- Zwischenstände ändern die Partie nicht. Sie warten auf einen gleichzeitigen Stopp und kommen dann zu spät
  if t = 'draft' then
    select data into g from public.games where id = p_game and data ->> 'kind' = 'slf' for share;
    if not found then return null; end if;
    w := g -> 'w';
    if g ->> 'phase' <> 'running' or r is distinct from jsonb_array_length(w -> 'rounds') - 1 or w -> 'rounds' -> r ? 'x' then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not w -> 'order' ? pid then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
    update public.game_players set data = data || jsonb_build_object('d', jsonb_build_object('r', r, 'a', public.slf_words(p_move -> 'a', jsonb_array_length(w -> 'cats'))))
      where game_id = p_game and id = pid;
    return public.get_game(p_game, p_device);
  end if;

  -- alle anderen Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'slf' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    if jsonb_typeof(p_move -> 'order') is distinct from 'array' or jsonb_typeof(p_move -> 'cats') is distinct from 'array' then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cs := array(select btrim(x) from jsonb_array_elements_text(p_move -> 'cats') with ordinality e(x, i) order by i);
    ls := coalesce(p_move ->> 'letters', '');
    cnt := cardinality(ps);
    if cnt not between 2 and 20 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or cardinality(cs) not between 1 and 12 or exists (select 1 from unnest(cs) x where x is null or length(x) not between 1 and 40)
       or cardinality(cs) <> (select count(distinct lower(x)) from unnest(cs) x)
       or ls !~ '^[A-Z]{1,26}$' or length(ls) <> (select count(distinct x) from regexp_split_to_table(ls, '') x)
       or coalesce(p_move ->> 'len', '') !~ '^[0-9]{1,2}$' then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    select x into l from regexp_split_to_table(ls, '') x order by random() limit 1;
    g := g || jsonb_build_object('phase', 'running', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'cats', to_jsonb(cs), 'letters', ls, 'len', (p_move ->> 'len')::integer, 'rounds', jsonb_build_array(jsonb_build_object('l', l)),
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    -- wer mit dem Stopp zugleich beendet, soll trotzdem noch die letzten Wörter bekommen
    if g ->> 'phase' <> 'running' and not (t = 'final' and g ->> 'phase' = 'ended') then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if t <> 'end' and (r is null or r > last or (r < last and t <> 'final' and not (host and t in ('words', 'pts')))) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    if not w -> 'order' ? pid and (not host or t in ('final', 'words', 'pts')) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
    cnt := jsonb_array_length(w -> 'cats');
    rd := w -> 'rounds' -> r;

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'stop' then
      if rd ? 'x' then err := 'stale';
      else
        select coalesce(jsonb_object_agg(p.id, case when (p.data #>> '{d,r}')::integer = r then public.slf_words(p.data #> '{d,a}', cnt) else public.slf_words(null, cnt) end), '{}')
          into o from public.game_players p where p.game_id = p_game and w -> 'order' ? p.id;
        rd := rd || jsonb_build_object('x', now_s, 'by', case when w -> 'order' ? pid then pid end, 'a', o, 'f', '[]'::jsonb, 'p', '{}'::jsonb);
        if p_move ? 'a' and w -> 'order' ? pid then
          rd := jsonb_set(jsonb_set(rd, array['a', pid], public.slf_words(p_move -> 'a', cnt)), '{f}', jsonb_build_array(pid));
        end if;
      end if;
    elsif not rd ? 'x' then err := 'stale';
    elsif t = 'final' then
      -- einmal je Gerät und nur kurz nach dem Stopp
      if rd -> 'f' ? pid or now_s - (rd ->> 'x')::integer > 20 then err := 'stale';
      else rd := jsonb_set(jsonb_set(rd, array['a', pid], public.slf_words(p_move -> 'a', cnt)), '{f}', (rd -> 'f') || to_jsonb(pid)) #- array['p', pid]; end if;
    elsif t = 'words' then
      rd := jsonb_set(rd, array['a', pid], public.slf_words(p_move -> 'a', cnt)) #- array['p', pid];
      if not rd -> 'f' ? pid then rd := jsonb_set(rd, '{f}', (rd -> 'f') || to_jsonb(pid)); end if;
    elsif t = 'pts' then
      if coalesce(p_move ->> 'c', '') !~ '^[0-9]{1,2}$' or (p_move ->> 'c')::integer >= cnt
         or (p_move ->> 'n' is not null and p_move ->> 'n' not in ('0', '5', '10', '20')) then raise exception 'ungültige Punkte' using errcode = '22023'; end if;
      c := (p_move ->> 'c')::integer;
      n := (p_move ->> 'n')::integer;
      if coalesce(rd #>> array['a', pid, c::text], '') = '' then err := 'empty';
      elsif n = 20 and public.slf_others(rd, pid, c) then err := 'solo';
      elsif n is null then rd := rd #- array['p', pid, c::text];
      else rd := jsonb_set(rd, array['p', pid], coalesce(rd #> array['p', pid], '{}') || jsonb_build_object(c::text, n)); end if;
    elsif t = 'next' then
      -- weiter geht es durch den Spielleiter oder wer gestoppt hat
      if not host and pid is distinct from rd ->> 'by' then err := 'turn';
      else
        select x into l from regexp_split_to_table(w ->> 'letters', '') x
          where not exists (select 1 from jsonb_array_elements(w -> 'rounds') q where q ->> 'l' = x) order by random() limit 1;
        if l is null or last + 1 = (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
        else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || jsonb_build_array(jsonb_build_object('l', l))); end if;
      end if;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    if t not in ('end', 'next') then w := jsonb_set(w, array['rounds', r::text], rd); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

revoke execute on function public.slf_words(jsonb, integer), public.slf_others(jsonb, text, integer), public.slf_move(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.slf_move(text, text, text, jsonb) to anon, authenticated;

-- 6 nimmt!. Der ganze Spielstand steht in games.data.w und wird nur hier geändert:
--   order   Mitspieler, names: Namen beim Start, len: hat jemand mehr Hornochsen als das, endet die Partie (sonst 66)
--   rounds  je Runde e: Mitspieler -> Hornochsen. Im ganzen Spiel gibt es 171, mehr kann eine Runde nicht ergeben.
-- p_move: { t, r }. t ist enter (n, null leert den Eintrag), next,
-- nur für den Spielleiter auch start (order, len), end, reopen, edit (e). Antwort wie bei wizard_move.
create or replace function public.nimmt_top(p_w jsonb) returns integer
language sql immutable set search_path = '' as $$
  -- höchster Gesamtstand aus allen vollständigen Runden
  select coalesce(max(t.sum), 0)::integer from (
    select sum((x.r -> 'e' ->> o.id)::integer) as sum
    from jsonb_array_elements(p_w -> 'rounds') x(r) cross join jsonb_array_elements_text(p_w -> 'order') o(id)
    where not exists (select 1 from jsonb_array_elements_text(p_w -> 'order') q(id) where (x.r -> 'e' -> q.id) is null)
    group by o.id) t;
$$;

create or replace function public.nimmt_move(p_game text, p_device text, p_player text, p_move jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  host boolean := public.is_host();
  t text := p_move ->> 't';
  g jsonb; w jsonb; e jsonb; x jsonb;
  pid text; ps text[]; err text;
  cnt integer; r integer; last integer;
begin
  if p_move is null or jsonb_typeof(p_move) <> 'object' or length(p_move::text) > 4000 or t is null
     or coalesce(p_move ->> 'r', '0') !~ '^[0-9]{1,3}$' then
    raise exception 'ungültiger Zug' using errcode = '22023';
  end if;
  if not host and (p_player is not null or t in ('start', 'end', 'reopen', 'edit')) then
    raise exception 'nur für den Spielleiter' using errcode = '42501';
  end if;
  pid := coalesce(p_player, public.game_player_id(p_game, p_device));
  -- alle Züge einer Partie nacheinander
  select data into g from public.games where id = p_game and data ->> 'kind' = 'nimmt' for update;
  if not found then return null; end if;
  w := g -> 'w';

  if t = 'start' then
    if g ->> 'phase' <> 'lobby' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    ps := array(select jsonb_array_elements_text(p_move -> 'order'));
    cnt := cardinality(ps);
    if cnt not between 2 and 10 or cnt <> (select count(*) from public.game_players p where p.game_id = p_game and p.id = any (ps))
       or coalesce(p_move ->> 'len', '') !~ '^[1-9][0-9]{1,2}$' then
      raise exception 'ungültiger Start' using errcode = '22023';
    end if;
    g := g || jsonb_build_object('phase', 'running', 'w', jsonb_build_object(
      'order', to_jsonb(ps), 'len', (p_move ->> 'len')::integer, 'rounds', '[{}]'::jsonb,
      'names', (select jsonb_object_agg(p.id, p.data ->> 'n') from public.game_players p where p.game_id = p_game and p.id = any (ps))));
  elsif t = 'reopen' then
    if g ->> 'phase' <> 'ended' then return public.get_game(p_game, p_device) || '{"error":"stale"}'; end if;
    g := g || '{"phase":"running"}';
  else
    if g ->> 'phase' <> 'running' then
      -- zwei tippen gleichzeitig auf „Endstand anzeigen“: Der zweite Tipp hat nichts mehr zu tun
      return public.get_game(p_game, p_device) || case when t = 'next' then '{}'::jsonb else '{"error":"stale"}' end;
    end if;
    ps := array(select jsonb_array_elements_text(w -> 'order'));
    cnt := cardinality(ps);
    r := (p_move ->> 'r')::integer;
    last := jsonb_array_length(w -> 'rounds') - 1;
    if not host and pid <> all (ps) or p_player is not null and p_player <> all (ps) then
      raise exception 'spielt nicht mit' using errcode = '22023';
    end if;
    -- ebenso bei „Runde starten“
    if t = 'next' and r = last - 1 then return public.get_game(p_game, p_device); end if;
    if t <> 'end' and (r is null or r > last or (t <> 'edit' and r < last)) then
      return public.get_game(p_game, p_device) || '{"error":"stale"}';
    end if;
    e := coalesce(w -> 'rounds' -> r -> 'e', '{}');

    if t = 'end' then
      g := g || '{"phase":"ended"}';
    elsif t = 'enter' then
      if pid <> all (ps) then raise exception 'spielt nicht mit' using errcode = '22023'; end if;
      if p_move ->> 'n' is null then e := e - pid;
      elsif p_move ->> 'n' !~ '^[0-9]{1,3}$' or (p_move ->> 'n')::integer > 171 then
        raise exception 'ungültige Punkte' using errcode = '22023';
      else
        e := e || jsonb_build_object(pid, (p_move ->> 'n')::integer);
        if (select sum(a.value::integer) from jsonb_each_text(e) a) > 171 then err := 'many'; end if;
      end if;
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('e', e));
    elsif t = 'next' then
      if (select count(*) from jsonb_object_keys(e)) < cnt then err := 'missing';
      elsif public.nimmt_top(w) > (w ->> 'len')::integer then g := g || '{"phase":"ended"}';
      else w := jsonb_set(w, '{rounds}', (w -> 'rounds') || '[{}]'::jsonb); end if;
    elsif t = 'edit' then
      -- eine Runde im Nachhinein berichtigen, immer vollständig
      x := p_move -> 'e';
      if coalesce(jsonb_typeof(x), '') <> 'object' or exists (select 1 from unnest(ps) p where coalesce(x ->> p, '') !~ '^[0-9]{1,3}$') then
        raise exception 'ungültige Runde' using errcode = '22023';
      end if;
      select jsonb_object_agg(p, (x ->> p)::integer) into e from unnest(ps) p;
      if (select sum(a.value::integer) from jsonb_each_text(e) a) > 171 then err := 'many'; end if;
      w := jsonb_set(w, array['rounds', r::text], jsonb_build_object('e', e));
      -- eine noch leere Runde fällt weg, wenn die Partie damit schon vorher zu Ende war
      if r < last and coalesce(w -> 'rounds' -> last -> 'e', '{}') = '{}' and public.nimmt_top(w) > (w ->> 'len')::integer then
        w := jsonb_set(w, '{rounds}', (w -> 'rounds') - last);
      end if;
    else
      raise exception 'unbekannter Zug' using errcode = '22023';
    end if;
    if err is not null then return public.get_game(p_game, p_device) || jsonb_build_object('error', err); end if;
    g := g || jsonb_build_object('w', w);
  end if;
  update public.games set data = g where id = p_game;
  return public.get_game(p_game, p_device);
end $$;

revoke execute on function public.nimmt_move(text, text, text, jsonb), public.nimmt_top(jsonb) from public, anon, authenticated;
grant execute on function public.nimmt_move(text, text, text, jsonb) to anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['games', 'game_players'] loop
    execute format('drop trigger if exists bump_version on public.%I', t);
    execute format('create trigger bump_version before update on public.%I for each row execute function public.bump_version()', t);
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
    execute format('drop policy if exists "Spielleiter" on public.%I', t);
    execute format('create policy "Spielleiter" on public.%I for all to authenticated using ((select public.is_host())) with check ((select public.is_host()))', t);
  end loop;
  -- game_players nicht: neue Einträge melden sich die Geräte selbst, gelesen werden sie über get_game
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'games') then
    alter publication supabase_realtime add table public.games;
  end if;
end $$;

revoke execute on function public.game_player_id(text, text), public.get_game(text, text), public.join_game(text, text, text),
  public.enter_game(text, text, text, jsonb), public.wizard_move(text, text, text, jsonb), public.phase10_move(text, text, text, jsonb),
  public.phase10_entry_ok(jsonb), public.phase10_leaders(jsonb) from public, anon, authenticated;
grant execute on function public.get_game(text, text), public.join_game(text, text, text), public.enter_game(text, text, text, jsonb),
  public.wizard_move(text, text, text, jsonb), public.phase10_move(text, text, text, jsonb) to anon, authenticated;
