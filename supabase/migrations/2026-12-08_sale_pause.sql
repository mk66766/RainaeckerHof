-- Verkaufspause (08.12.2026): Jede Familie der Hühner kann den Verkauf an Nachbarn pausieren (Tab Hof, Karte „Nachbar-Seite“).
-- Tabelle sale_pauses: eine Zeile je Pause. ends_at null = bis jemand wieder öffnet. Schreiben nur über set_sale_pause().
-- Während einer Pause nimmt place_egg_order() nichts an, und die 7-Tage-Frist offener Bestellungen steht still (app.order_live()).
-- Es werden keine vorhandenen Daten geändert oder gelöscht.
begin;

create table if not exists public.sale_pauses (
  id          uuid primary key default gen_random_uuid(),
  project_id  uuid not null references public.projects(id) on delete cascade,
  starts_at   timestamptz not null default now(),
  ends_at     timestamptz,
  note        text not null default '' check (char_length(note) <= 120),
  family_id   uuid references public.families(id) on delete set null,
  check (ends_at is null or ends_at >= starts_at)
);
create index if not exists sale_pauses_project_idx on public.sale_pauses (project_id, starts_at desc);
create index if not exists sale_pauses_family_idx on public.sale_pauses (family_id);
alter table public.sale_pauses enable row level security;
revoke all on public.sale_pauses from anon, authenticated;
grant select on public.sale_pauses to authenticated;
drop policy if exists "Mitglieder lesen Verkaufspausen" on public.sale_pauses;
create policy "Mitglieder lesen Verkaufspausen" on public.sale_pauses for select to authenticated using (app.is_member(project_id));

-- Ist eine Bestellung noch gültig? Alter ohne Pausenzeiten unter 7 Tagen (gleich orderLive() in der App)
create or replace function app.order_live(p_project uuid, p_created timestamptz)
 returns boolean language sql stable security definer set search_path to ''
as $function$
  select now() - p_created - coalesce((
    select sum(least(coalesce(s.ends_at, now()), now()) - greatest(s.starts_at, p_created))
      from public.sale_pauses s
     where s.project_id = p_project and s.starts_at < now() and coalesce(s.ends_at, now()) > p_created), interval '0') < interval '7 days'
$function$;
revoke all on function app.order_live(uuid, timestamptz) from public, anon, authenticated;

-- Pause starten oder ändern (p_on = true) bzw. beenden (p_on = false). p_until = erster Tag, an dem wieder verkauft wird.
create or replace function public.set_sale_pause(p_project uuid, p_on boolean, p_until date default null, p_note text default '')
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare
  v_note text := regexp_replace(trim(coalesce(p_note, '')), '\s+', ' ', 'g');
  v_end timestamptz := p_until::timestamp at time zone 'Europe/Berlin';
  v_today date := (now() at time zone 'Europe/Berlin')::date;
  v_fam uuid;
  v_name text;
  o public.sale_pauses;
  n public.sale_pauses;
begin
  if not app.is_member(p_project) or not exists (select 1 from public.projects where id = p_project and kind = 'hens') then
    raise exception 'Nicht erlaubt.' using errcode = '42501';
  end if;
  if p_on is null then raise exception 'Angabe fehlt.'; end if;
  if p_on and (p_until <= v_today or p_until > v_today + 366) then
    raise exception 'Bitte ein Datum ab morgen und höchstens ein Jahr voraus wählen.';
  end if;
  if char_length(v_note) > 120 then raise exception 'Der Text darf höchstens 120 Zeichen haben.'; end if;

  perform pg_advisory_xact_lock(hashtext('egg_orders'));   -- gleiche Sperre wie place_egg_order
  select f.id, f.name into v_fam, v_name from public.families f where f.user_id = (select auth.uid());
  select * into o from public.sale_pauses s
   where s.project_id = p_project and (s.ends_at is null or s.ends_at > now()) order by s.starts_at desc limit 1;

  if p_on and o.id is null then
    insert into public.sale_pauses (project_id, ends_at, note, family_id) values (p_project, v_end, v_note, v_fam) returning * into n;
  elsif p_on then
    update public.sale_pauses s set ends_at = v_end, note = v_note where s.id = o.id returning * into n;
  elsif o.id is not null then
    update public.sale_pauses s set ends_at = now() where s.id = o.id returning * into n;
  else
    return jsonb_build_object('changed', false);
  end if;

  insert into public.audit_log (project_id, table_name, action, record_id, old_data, new_data, changed_by, family_name)
  values (p_project, 'sale_pauses', 'UPDATE', n.id::text,
          case when o.id is null then '{"on": false}'::jsonb else jsonb_build_object('on', true, 'ends_at', o.ends_at, 'note', o.note) end,
          case when p_on then jsonb_build_object('on', true, 'ends_at', n.ends_at, 'note', n.note) else '{"on": false}'::jsonb end,
          (select auth.uid()), v_name);
  return jsonb_build_object('changed', true);
end $function$;
revoke all on function public.set_sale_pause(uuid, boolean, date, text) from public, anon;
grant execute on function public.set_sale_pause(uuid, boolean, date, text) to authenticated;

-- Ab hier bestehende Funktionen: gleicher Ablauf wie bisher, nur mit order_live() und Pause
create or replace function app.order_queue(hens uuid)
 returns table(id uuid, qty integer, ready boolean, pos integer)
 language plpgsql stable security definer set search_path to ''
as $function$
declare
  rest int := app.hens_surplus(hens);
  w int := 0;
  o record;
begin
  for o in select e.id, e.qty from public.egg_orders e
           where e.project_id = hens and e.status = 'offen' and app.order_live(hens, e.created_at)
           order by e.created_at, e.id loop
    id := o.id; qty := o.qty;
    if o.qty <= rest then
      rest := rest - o.qty; ready := true; pos := null;
    else
      w := w + 1; ready := false; pos := w;
    end if;
    return next;
  end loop;
end $function$;

create or replace function public.neighbor_info()
 returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare
  hens uuid;
  price numeric;
  note text;
  wk date := date_trunc('week', (now() at time zone 'Europe/Berlin'))::date;
  surplus int;
  ready_qty int;
  open_qty int;
  waiting int;
  duty text;
  pause jsonb;
begin
  select id, (settings->>'price_extern')::numeric, nullif(trim(settings->>'neighbor_note'), '')
    into hens, price, note
    from public.projects where kind = 'hens' order by created_at limit 1;

  if hens is null then
    return jsonb_build_object('available', 0, 'ordered', 0, 'waiting', 0, 'price', null, 'duty', null, 'note', null, 'pause', null, 'updated', now());
  end if;

  surplus := app.hens_surplus(hens);
  select coalesce(sum(q.qty) filter (where q.ready), 0), coalesce(sum(q.qty), 0), count(*) filter (where not q.ready)
    into ready_qty, open_qty, waiting from app.order_queue(hens) q;

  select f.name into duty
    from public.duty_swaps d join public.families f on f.id = d.family_id
    where d.project_id = hens and d.week_start = wk;

  -- until = Tag, ab dem wieder verkauft wird (null = offen)
  select jsonb_build_object('until', (s.ends_at at time zone 'Europe/Berlin')::date, 'text', s.note) into pause
    from public.sale_pauses s
   where s.project_id = hens and s.starts_at <= now() and (s.ends_at is null or s.ends_at > now()) order by s.starts_at desc limit 1;

  return jsonb_build_object('available', greatest(0, surplus - ready_qty), 'ordered', open_qty, 'waiting', waiting,
                            'price', price, 'duty', duty, 'note', note, 'pause', pause, 'updated', now());
end $function$;

create or replace function public.order_status(p_ids uuid[])
 returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare
  hens uuid;
begin
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 10 then return '[]'::jsonb; end if;
  select id into hens from public.projects where kind = 'hens' order by created_at limit 1;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', e.id, 'qty', e.qty, 'created', e.created_at,
             'status', case when e.status = 'offen' and not app.order_live(hens, e.created_at) then 'verfallen'
                            when e.status = 'offen' and q.ready then 'bereit'
                            when e.status = 'offen' then 'wartet' else e.status end,
             'pos', q.pos) order by e.created_at)
      from public.egg_orders e left join app.order_queue(hens) q on q.id = e.id
     where e.id = any(p_ids)), '[]'::jsonb);
end $function$;

create or replace function public.take_ready_orders()
 returns table(id uuid, project_id uuid, buyer text, qty integer, duty_user uuid)
 language plpgsql security definer set search_path to ''
as $function$
declare
  hens uuid;
  wk date := date_trunc('week', (now() at time zone 'Europe/Berlin'))::date;
begin
  update public.egg_orders e set status = 'verfallen'
   where e.status = 'offen' and not app.order_live(e.project_id, e.created_at);
  select p.id into hens from public.projects p where p.kind = 'hens' order by p.created_at limit 1;
  if hens is null then return; end if;
  return query
  with r as (
    update public.egg_orders e set ready_notified_at = now()
      from app.order_queue(hens) q
     where q.id = e.id and q.ready and e.waited and e.ready_notified_at is null
    returning e.id, e.project_id, e.buyer, e.qty)
  select r.id, r.project_id, r.buyer, r.qty,
         (select f.user_id from public.duty_swaps d join public.families f on f.id = d.family_id
           where d.project_id = r.project_id and d.week_start = wk)
    from r;
end $function$;

-- Erinnerungen alle 2 Stunden: in einer Pause wie bisher nur die ersten 7 Tage, nicht wochenlang
create or replace function public.open_orders_push()
 returns setof jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare
  hens uuid;
  wk date := date_trunc('week', (now() at time zone 'Europe/Berlin'))::date;
  duty uuid;
  paused boolean;
begin
  select p.id into hens from public.projects p where p.kind = 'hens' order by p.created_at limit 1;
  if hens is null then return; end if;
  select f.user_id into duty from public.duty_swaps d join public.families f on f.id = d.family_id
   where d.project_id = hens and d.week_start = wk and f.left_on is null;
  paused := exists (select 1 from public.sale_pauses s where s.project_id = hens and s.starts_at <= now() and (s.ends_at is null or s.ends_at > now()));
  return query
  select to_jsonb(e) || jsonb_build_object('ready', q.ready, 'pos', q.pos, 'duty_user', duty)
    from public.egg_orders e join app.order_queue(hens) q on q.id = e.id
   where not paused or e.created_at > now() - interval '7 days'
   order by e.created_at;
end $function$;

create or replace function public.place_egg_order(p_buyer text, p_qty integer, p_hp text default ''::text, p_need_by timestamptz default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare
  hens uuid;
  v_buyer text := regexp_replace(trim(coalesce(p_buyer, '')), '\s+', ' ', 'g');
  v_open_cnt int;
  v_same_cnt int;
  v_recent int;
  v_free int;
  v_wait boolean;
  v_pos int;
  v_id uuid;
begin
  if coalesce(p_hp, '') <> '' then
    return jsonb_build_object('ok', true, 'message', 'Danke!', 'available', 0);
  end if;
  if char_length(v_buyer) < 2 or char_length(v_buyer) > 80 then
    return jsonb_build_object('ok', false, 'message', 'Bitte gib deine Familie an (mindestens 2 Zeichen).');
  end if;
  if p_qty is null or p_qty < 1 or p_qty > 30 then
    return jsonb_build_object('ok', false, 'message', 'Bitte gib eine Stückzahl zwischen 1 und 30 an.');
  end if;
  -- Frist: nicht in der Vergangenheit (5 Minuten Spielraum für Uhren), höchstens 60 Tage voraus
  if p_need_by is not null and p_need_by < now() - interval '5 minutes' then
    return jsonb_build_object('ok', false, 'message', 'Datum und Uhrzeit liegen in der Vergangenheit.');
  end if;
  if p_need_by is not null and p_need_by > now() + interval '61 days' then
    return jsonb_build_object('ok', false, 'message', 'Bitte wähle ein Datum in den nächsten 60 Tagen.');
  end if;

  select id into hens from public.projects where kind = 'hens' order by created_at limit 1;
  if hens is null then
    return jsonb_build_object('ok', false, 'message', 'Bestellungen sind gerade nicht möglich.');
  end if;

  perform pg_advisory_xact_lock(hashtext('egg_orders'));

  if exists (select 1 from public.sale_pauses s where s.project_id = hens and s.starts_at <= now() and (s.ends_at is null or s.ends_at > now())) then
    return jsonb_build_object('ok', false, 'paused', true, 'message', 'Wir machen gerade Pause. Im Moment sind keine Bestellungen möglich.');
  end if;

  select count(*) filter (where status = 'offen' and app.order_live(hens, created_at)),
         count(*) filter (where status = 'offen' and app.order_live(hens, created_at) and lower(buyer) = lower(v_buyer)),
         count(*) filter (where created_at > now() - interval '10 minutes')
    into v_open_cnt, v_same_cnt, v_recent
    from public.egg_orders where project_id = hens;

  if v_recent >= 10 then
    return jsonb_build_object('ok', false, 'message', 'Gerade gehen sehr viele Bestellungen ein. Bitte versuche es in ein paar Minuten noch einmal.');
  end if;
  if v_open_cnt >= 25 then
    return jsonb_build_object('ok', false, 'message', 'Zurzeit sind keine weiteren Bestellungen möglich.');
  end if;
  if v_same_cnt >= 2 then
    return jsonb_build_object('ok', false, 'message', 'Von dir sind schon Bestellungen offen. Bitte melde dich direkt bei der Familie.');
  end if;

  select greatest(0, app.hens_surplus(hens) - coalesce(sum(q.qty) filter (where q.ready), 0)),
         coalesce(count(*) filter (where not q.ready), 0)
    into v_free, v_pos from app.order_queue(hens) q;
  v_wait := p_qty > v_free;

  insert into public.egg_orders (project_id, buyer, qty, waited, need_by) values (hens, v_buyer, p_qty, v_wait, p_need_by) returning id into v_id;

  if v_wait then
    return jsonb_build_object('ok', true, 'id', v_id, 'waiting', true, 'pos', v_pos + 1,
      'message', 'Danke! Gerade sind nicht genug Eier frei. Du stehst auf der Warteliste. Den Stand siehst du auf dieser Seite.',
      'available', v_free);
  end if;
  return jsonb_build_object('ok', true, 'id', v_id, 'waiting', false, 'message', 'Danke! Deine Bestellung ist eingegangen.', 'available', v_free - p_qty);
end $function$;

commit;
