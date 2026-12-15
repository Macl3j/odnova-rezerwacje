-- odnova – SPA i studio ruchu: system rezerwacji online (etap 1: strefa SPA + zajęcia)
-- Wszystkie czasy liczone w strefie Europe/Warsaw. Brak płatności online.

create extension if not exists pgcrypto;

-- ============ USTAWIENIA (jeden wiersz) ============
create table public.settings (
  id               int primary key default 1 check (id = 1),
  spa_capacity     int  not null default 12  check (spa_capacity between 1 and 100),   -- limit osób w strefie
  online_pool      int  not null default 8   check (online_pool >= 0),                  -- ile miejsc można zarezerwować online
  lockers          int  not null default 40  check (lockers >= 0),                      -- szafki wspólne ze studiem ruchu
  open_time        time not null default '07:00',
  close_time       time not null default '22:00',
  last_entry       time not null default '20:00',
  slot_minutes     int  not null default 30  check (slot_minutes in (15,30,60)),        -- co ile minut można zacząć
  horizon_days     int  not null default 30  check (horizon_days between 1 and 180),    -- na ile dni naprzód
  min_lead_minutes int  not null default 60  check (min_lead_minutes >= 0),             -- najpóźniej ile min przed startem
  cancel_hours     int  not null default 24  check (cancel_hours >= 0),                 -- bezpłatne odwołanie do X h przed
  max_guests       int  not null default 4   check (max_guests between 1 and 12),       -- max osób w jednej rezerwacji
  hh_days          int[] not null default '{1,2,3,4,5}',                                -- Happy Hour: 1=pn … 7=nd
  hh_from          time not null default '07:00',
  hh_to            time not null default '11:00',
  booking_open     boolean not null default true,                                       -- wyłącznik rezerwacji online
  info_text        text not null default '',
  updated_at       timestamptz not null default now()
);
insert into public.settings default values;

-- ============ USŁUGI (strefa SPA) ============
create table public.services (
  code       text primary key,
  name       text not null,
  minutes    int,                 -- null = do zamknięcia (cały dzień)
  persons    int not null default 1,
  price_hh   numeric(8,2),
  price_std  numeric(8,2),
  sort       int not null default 0,
  active     boolean not null default true
);
insert into public.services(code,name,minutes,persons,price_hh,price_std,sort) values
 ('spa60','Strefa SPA · 1 godzina',60,1,29,45,1),
 ('spa120','Strefa SPA · 2 godziny',120,1,49,75,2),
 ('spa180','Strefa SPA · 3 godziny',180,1,65,95,3),
 ('spa120x2','Strefa SPA · 2 godziny dla dwojga',120,2,89,139,4),
 ('spaday','Strefa SPA · cały dzień',null,1,null,129,5);

-- ============ ZAJĘCIA ============
create table public.class_sessions (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  instructor  text not null default '',
  starts_at   timestamptz not null,
  minutes     int not null default 60 check (minutes between 15 and 240),
  capacity    int not null default 10 check (capacity between 1 and 50),
  price_hh    numeric(8,2),
  price_std   numeric(8,2),
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
create index on public.class_sessions(starts_at);

-- ============ ZMIANY PULI / BLOKADY ============
-- online_pool = 0 → brak rezerwacji online w tym czasie; closed = strefa zamknięta całkowicie
create table public.pool_overrides (
  id          uuid primary key default gen_random_uuid(),
  starts_at   timestamptz not null,
  ends_at     timestamptz not null check (ends_at > starts_at),
  online_pool int check (online_pool >= 0),
  closed      boolean not null default false,
  reason      text not null default '',
  created_at  timestamptz not null default now()
);
create index on public.pool_overrides(starts_at, ends_at);

-- ============ REZERWACJE ============
create table public.bookings (
  id            uuid primary key default gen_random_uuid(),
  code          text not null unique,
  kind          text not null check (kind in ('spa','class')),
  service_code  text references public.services(code),
  session_id    uuid references public.class_sessions(id),
  starts_at     timestamptz not null,
  ends_at       timestamptz not null check (ends_at > starts_at),
  guests        int not null default 1 check (guests between 1 and 12),
  name          text not null check (char_length(name) between 2 and 80),
  phone         text not null check (char_length(phone) between 7 and 20),
  email         text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  note          text not null default '' check (char_length(note) <= 300),
  source        text not null default 'online' check (source in ('online','recepcja','hotel','telefon')),
  status        text not null default 'confirmed' check (status in ('confirmed','arrived','no_show','cancelled')),
  cancel_token  text not null default encode(gen_random_bytes(18),'hex'),
  consent_at    timestamptz,
  created_at    timestamptz not null default now(),
  cancelled_at  timestamptz,
  constraint class_has_session check (kind <> 'class' or session_id is not null)
);
create index on public.bookings(starts_at, ends_at) where status in ('confirmed','arrived');
create index on public.bookings(session_id) where status in ('confirmed','arrived');
create index on public.bookings(lower(email));
create index on public.bookings(phone);

-- ============ PERSONEL (panel recepcji) ============
create table public.staff (
  user_id uuid primary key,
  email   text not null,
  created_at timestamptz not null default now()
);

-- ============ FUNKCJE POMOCNICZE ============
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from staff where user_id = auth.uid());
$$;

create or replace function public._local(d date, t time) returns timestamptz
language sql immutable as $$ select (d + t) at time zone 'Europe/Warsaw' $$;

-- zajętość strefy SPA w chwili t: [łącznie, z puli online]
create or replace function public._spa_load(t timestamptz, out total int, out online int)
language sql stable security definer set search_path = public as $$
  select coalesce(sum(guests),0)::int,
         coalesce(sum(guests) filter (where source = 'online'),0)::int
  from bookings
  where kind = 'spa' and status in ('confirmed','arrived') and starts_at <= t and ends_at > t;
$$;

-- osoby na zajęciach w chwili t (szafki są wspólne)
create or replace function public._class_load(t timestamptz) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(b.guests),0)::int
  from bookings b
  where b.kind = 'class' and b.status in ('confirmed','arrived') and b.starts_at <= t and b.ends_at > t;
$$;

-- pula online i zamknięcie w chwili t
create or replace function public._pool_at(t timestamptz, out pool int, out closed boolean)
language sql stable security definer set search_path = public as $$
  select coalesce((select o.online_pool from pool_overrides o where o.starts_at <= t and o.ends_at > t and o.online_pool is not null order by o.created_at desc limit 1),
                  (select s.online_pool from settings s)),
         exists(select 1 from pool_overrides o where o.starts_at <= t and o.ends_at > t and o.closed);
$$;

-- wolne miejsca online w przedziale [a,b) – minimum po odcinkach 15 min
create or replace function public._spa_free(a timestamptz, b timestamptz) returns int
language plpgsql stable security definer set search_path = public as $$
declare s settings; t timestamptz; l record; p record; f int; res int := 1000; cl int;
begin
  select * into s from settings;
  t := a;
  while t < b loop
    select * into l from _spa_load(t);
    select * into p from _pool_at(t);
    if p.closed then return 0; end if;
    cl := _class_load(t);
    f := least(p.pool - l.online, s.spa_capacity - l.total, s.lockers - l.total - cl);
    res := least(res, f);
    t := t + interval '15 minutes';
  end loop;
  return greatest(res, 0);
end $$;

-- ============ API PUBLICZNE ============
-- konfiguracja dla strony rezerwacji (bez danych osobowych)
create or replace function public.public_config() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'booking_open', s.booking_open, 'info', s.info_text,
    'open', to_char(s.open_time,'HH24:MI'), 'close', to_char(s.close_time,'HH24:MI'), 'last_entry', to_char(s.last_entry,'HH24:MI'),
    'horizon_days', s.horizon_days, 'cancel_hours', s.cancel_hours, 'max_guests', s.max_guests,
    'hh_days', s.hh_days, 'hh_from', to_char(s.hh_from,'HH24:MI'), 'hh_to', to_char(s.hh_to,'HH24:MI'),
    'capacity', s.spa_capacity,
    'services', (select coalesce(jsonb_agg(jsonb_build_object('code',code,'name',name,'minutes',minutes,'persons',persons,'price_hh',price_hh,'price_std',price_std) order by sort),'[]') from services where active)
  ) from settings s;
$$;

-- dostępność strefy SPA dla dnia i usługi
create or replace function public.spa_availability(p_day date, p_service text)
returns table(start_at timestamptz, label text, free int, happy_hour boolean)
language plpgsql stable security definer set search_path = public as $$
declare s settings; sv services; t timestamptz; e timestamptz; close_ts timestamptz; last_ts timestamptz; now_min timestamptz; dow int;
begin
  select * into s from settings;
  select * into sv from services where code = p_service and active;
  if sv.code is null then raise exception 'Nieznana usługa'; end if;
  if p_day < (now() at time zone 'Europe/Warsaw')::date or p_day > (now() at time zone 'Europe/Warsaw')::date + s.horizon_days then return; end if;
  close_ts := _local(p_day, s.close_time);
  last_ts  := _local(p_day, s.last_entry);
  now_min  := now() + make_interval(mins => s.min_lead_minutes);
  dow := extract(isodow from p_day)::int;
  t := _local(p_day, s.open_time);
  while t <= last_ts loop
    e := case when sv.minutes is null then close_ts else least(t + make_interval(mins => sv.minutes), close_ts) end;
    if t >= now_min and (sv.minutes is null or t + make_interval(mins => sv.minutes) <= close_ts) then
      start_at := t;
      label := to_char(t at time zone 'Europe/Warsaw','HH24:MI');
      free := case when s.booking_open then _spa_free(t, e) else 0 end;
      happy_hour := dow = any(s.hh_days) and (t at time zone 'Europe/Warsaw')::time >= s.hh_from and (t at time zone 'Europe/Warsaw')::time < s.hh_to;
      return next;
    end if;
    t := t + make_interval(mins => s.slot_minutes);
  end loop;
end $$;

-- zajęcia z wolnymi miejscami
create or replace function public.class_availability(p_from date, p_to date)
returns table(id uuid, title text, instructor text, starts_at timestamptz, minutes int, capacity int, free int, price_hh numeric, price_std numeric, happy_hour boolean)
language sql stable security definer set search_path = public as $$
  select c.id, c.title, c.instructor, c.starts_at, c.minutes, c.capacity,
         case when s.booking_open and c.starts_at >= now() + make_interval(mins => s.min_lead_minutes)
              then greatest(c.capacity - coalesce((select sum(b.guests) from bookings b where b.session_id = c.id and b.status in ('confirmed','arrived')),0), 0)::int
              else 0 end,
         c.price_hh, c.price_std,
         extract(isodow from (c.starts_at at time zone 'Europe/Warsaw'))::int = any(s.hh_days)
           and (c.starts_at at time zone 'Europe/Warsaw')::time >= s.hh_from and (c.starts_at at time zone 'Europe/Warsaw')::time < s.hh_to
  from class_sessions c cross join settings s
  where c.active and c.starts_at >= _local(greatest(p_from,(now() at time zone 'Europe/Warsaw')::date), '00:00')
    and c.starts_at < _local(least(p_to, (now() at time zone 'Europe/Warsaw')::date + s.horizon_days) + 1, '00:00')
  order by c.starts_at;
$$;

-- stan strefy teraz i w najbliższych godzinach (widżet na stronie głównej)
create or replace function public.zone_now() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s settings; t timestamptz; l record; res jsonb := '[]'; i int; day date; open_ts timestamptz; close_ts timestamptz;
begin
  select * into s from settings;
  day := (now() at time zone 'Europe/Warsaw')::date;
  open_ts := _local(day, s.open_time); close_ts := _local(day, s.close_time);
  t := date_trunc('hour', now()) + interval '1 hour';
  for i in 0..5 loop
    if t >= open_ts and t < _local(day, s.last_entry) + interval '1 minute' then
      res := res || jsonb_build_object('godzina', to_char(t at time zone 'Europe/Warsaw','HH24:MI'), 'wolne', case when s.booking_open then _spa_free(t, t + interval '1 hour') else 0 end);
    end if;
    t := t + interval '1 hour';
  end loop;
  select * into l from _spa_load(now());
  return jsonb_build_object('otwarte', now() >= open_ts and now() < close_ts, 'w_strefie', l.total, 'limit', s.spa_capacity,
                            'rezerwacje_online', s.booking_open, 'kolejne', res);
end $$;

-- normalizacja i weryfikacja telefonu: zwraca numer w formacie +48XXXXXXXXX / +CCxxxx albo NULL
create or replace function public._norm_phone(raw text) returns text
language plpgsql immutable as $$
declare d text; n text;
begin
  d := regexp_replace(coalesce(raw,''), '[\s().\-/]', '', 'g');
  if d ~ '^00' then d := '+' || substr(d,3); end if;
  if d ~ '^[0-9]{9}$' then d := '+48' || d; end if;
  if d ~ '^48[0-9]{9}$' then d := '+' || d; end if;
  if d !~ '^\+[1-9][0-9]{7,14}$' then return null; end if;
  n := case when d ~ '^\+48' then substr(d,4) else substr(d,2) end;
  if d ~ '^\+48' and (n !~ '^[1-9][0-9]{8}$') then return null; end if;          -- polski numer: 9 cyfr, bez 0 na początku
  if n ~ '^(\d)\1+$' then return null; end if;                                    -- same te same cyfry
  if n in ('123456789','987654321','012345678','111222333','123123123') then return null; end if;
  return d;
end $$;

create or replace function public._valid_email(e text) returns boolean
language sql immutable as $$
  select coalesce(e,'') ~* '^[a-z0-9._%+\-]+@[a-z0-9](?:[a-z0-9\-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9\-]*[a-z0-9])?)*\.[a-z]{2,}$'
     and char_length(e) <= 120 and e !~ '\.\.' and e !~* '@(example|test)\.(com|pl)$';
$$;

-- utworzenie rezerwacji (z blokadą przed podwójną rezerwacją ostatniego miejsca)
create or replace function public.create_booking(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare s settings; sv services; cs class_sessions; st timestamptz; en timestamptz; g int; f int; c text; b bookings;
        v_name text := regexp_replace(btrim(coalesce(p->>'name','')),'\s+',' ','g'); v_phone text := _norm_phone(p->>'phone');
        v_email text := lower(btrim(coalesce(p->>'email',''))); active_cnt int;
begin
  select * into s from settings;
  if not s.booking_open then raise exception 'Rezerwacje online są chwilowo wyłączone. Zadzwoń lub napisz do recepcji.'; end if;
  if coalesce((p->>'consent')::boolean,false) is not true then raise exception 'Zaznacz zgodę na przetwarzanie danych w celu rezerwacji.'; end if;
  if coalesce(p->>'website','') <> '' then raise exception 'Błąd formularza.'; end if; -- pułapka na boty
  if char_length(v_name) < 3 or v_name !~ '[[:alpha:]].*[[:alpha:]]' then raise exception 'Podaj imię i nazwisko – potrzebujemy ich, aby rozpoznać rezerwację w recepcji.'; end if;
  if v_phone is null then raise exception 'Podaj prawdziwy numer telefonu (np. 600 100 200 lub +49 …). Zadzwonimy w razie zmian w rezerwacji.'; end if;
  if not _valid_email(v_email) then raise exception 'Podaj poprawny adres e-mail – wyślemy na niego potwierdzenie i link do odwołania.'; end if;
  g := coalesce((p->>'guests')::int, 1);
  if g < 1 or g > s.max_guests then raise exception 'Jedna rezerwacja może obejmować od 1 do % osób.', s.max_guests; end if;

  select count(*) into active_cnt from bookings
   where status = 'confirmed' and starts_at > now() and (lower(email) = v_email or phone = v_phone);
  if active_cnt >= 3 then raise exception 'Masz już 3 aktywne rezerwacje. W razie potrzeby skontaktuj się z recepcją.'; end if;

  perform pg_advisory_xact_lock(hashtext('odnova-booking'));  -- jedna rezerwacja naraz = brak nadkompletu

  if p->>'kind' = 'class' then
    select * into cs from class_sessions where id = (p->>'session_id')::uuid and active;
    if cs.id is null then raise exception 'Te zajęcia nie są dostępne.'; end if;
    st := cs.starts_at; en := cs.starts_at + make_interval(mins => cs.minutes);
    if st < now() + make_interval(mins => s.min_lead_minutes) then raise exception 'Na te zajęcia nie można się już zapisać online.'; end if;
    select greatest(cs.capacity - coalesce(sum(guests),0),0) into f from bookings where session_id = cs.id and status in ('confirmed','arrived');
    if f < g then raise exception 'Za mało wolnych miejsc na tych zajęciach (wolne: %).', f; end if;
  else
    select * into sv from services where code = p->>'service' and active;
    if sv.code is null then raise exception 'Wybierz rodzaj wejścia.'; end if;
    st := (p->>'starts_at')::timestamptz;
    if st < now() + make_interval(mins => s.min_lead_minutes) then raise exception 'Ten termin jest już niedostępny online.'; end if;
    if (st at time zone 'Europe/Warsaw')::date > (now() at time zone 'Europe/Warsaw')::date + s.horizon_days then raise exception 'Rezerwujemy najwyżej % dni naprzód.', s.horizon_days; end if;
    if (st at time zone 'Europe/Warsaw')::time < s.open_time or (st at time zone 'Europe/Warsaw')::time > s.last_entry then raise exception 'Wybierz godzinę w czasie otwarcia strefy.'; end if;
    en := case when sv.minutes is null then _local((st at time zone 'Europe/Warsaw')::date, s.close_time) else st + make_interval(mins => sv.minutes) end;
    if en > _local((st at time zone 'Europe/Warsaw')::date, s.close_time) then raise exception 'Pobyt musi zakończyć się przed zamknięciem strefy.'; end if;
    g := g * sv.persons;
    f := _spa_free(st, en);
    if f < g then raise exception 'Za mało wolnych miejsc w tym czasie (wolne: %). Wybierz inną godzinę lub mniej osób.', f; end if;
  end if;

  loop
    c := upper(substr(translate(encode(gen_random_bytes(8),'base64'),'+/=0O1IL','XYZABCDE'),1,6));
    exit when not exists(select 1 from bookings where code = c);
  end loop;

  insert into bookings(code,kind,service_code,session_id,starts_at,ends_at,guests,name,phone,email,note,source,consent_at)
  values (c, case when p->>'kind' = 'class' then 'class' else 'spa' end, sv.code, cs.id, st, en, g,
          v_name, v_phone, v_email, left(coalesce(p->>'note',''),300), 'online', now())
  returning * into b;

  return jsonb_build_object('code', b.code, 'token', b.cancel_token, 'starts_at', b.starts_at, 'ends_at', b.ends_at, 'guests', b.guests);
end $$;

-- podgląd rezerwacji po kodzie i tokenie (strona odwołania, e-mail)
create or replace function public.get_booking(p_code text, p_token text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('code',b.code,'kind',b.kind,'status',b.status,'starts_at',b.starts_at,'ends_at',b.ends_at,'guests',b.guests,
     'name',b.name,'email',b.email,
     'what', coalesce(sv.name, cs.title || coalesce(' · ' || nullif(cs.instructor,''),'')),
     'can_cancel', b.status = 'confirmed' and b.starts_at - now() >= make_interval(hours => s.cancel_hours),
     'cancel_hours', s.cancel_hours)
  from bookings b cross join settings s left join services sv on sv.code = b.service_code left join class_sessions cs on cs.id = b.session_id
  where b.code = upper(btrim(p_code)) and b.cancel_token = p_token;
$$;

create or replace function public.cancel_booking(p_code text, p_token text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare b bookings; s settings;
begin
  select * into s from settings;
  select * into b from bookings where code = upper(btrim(p_code)) and cancel_token = p_token for update;
  if b.id is null then raise exception 'Nie znaleziono rezerwacji.'; end if;
  if b.status = 'cancelled' then return jsonb_build_object('ok', true, 'already', true); end if;
  if b.status <> 'confirmed' then raise exception 'Tej rezerwacji nie można już odwołać.'; end if;
  if b.starts_at - now() < make_interval(hours => s.cancel_hours) then
    raise exception 'Rezerwację można odwołać online najpóźniej % h przed wizytą. Skontaktuj się z recepcją.', s.cancel_hours; end if;
  update bookings set status = 'cancelled', cancelled_at = now() where id = b.id;
  return jsonb_build_object('ok', true);
end $$;

-- rezerwacja przez recepcję (bez limitu puli online, ale w granicach pojemności)
create or replace function public.staff_create_booking(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare s settings; sv services; cs class_sessions; st timestamptz; en timestamptz; g int; f int; c text; b bookings; l record; t timestamptz;
begin
  if not is_staff() then raise exception 'Brak uprawnień.'; end if;
  select * into s from settings;
  g := greatest(coalesce((p->>'guests')::int,1),1);
  if char_length(btrim(coalesce(p->>'name',''))) < 2 then raise exception 'Podaj imię i nazwisko gościa.'; end if;
  if coalesce(p->>'source','recepcja') <> 'hotel' and _norm_phone(p->>'phone') is null then
    raise exception 'Podaj poprawny numer telefonu gościa (dla gości hotelu telefon nie jest wymagany).'; end if;
  if coalesce(btrim(p->>'email'),'') <> '' and not _valid_email(lower(btrim(p->>'email'))) then raise exception 'Adres e-mail jest niepoprawny – popraw go lub zostaw puste.'; end if;
  perform pg_advisory_xact_lock(hashtext('odnova-booking'));
  if p->>'kind' = 'class' then
    select * into cs from class_sessions where id = (p->>'session_id')::uuid;
    st := cs.starts_at; en := cs.starts_at + make_interval(mins => cs.minutes);
    select greatest(cs.capacity - coalesce(sum(guests),0),0) into f from bookings where session_id = cs.id and status in ('confirmed','arrived');
    if f < g and not coalesce((p->>'force')::boolean,false) then raise exception 'Za mało miejsc (wolne: %). Zaznacz „ponad limit”, jeśli na pewno.', f; end if;
  else
    select * into sv from services where code = p->>'service';
    st := (p->>'starts_at')::timestamptz;
    en := case when sv.minutes is null then _local((st at time zone 'Europe/Warsaw')::date, s.close_time) else st + make_interval(mins => sv.minutes) end;
    g := g * coalesce(sv.persons,1);
    t := st; f := 1000;
    while t < en loop select * into l from _spa_load(t); f := least(f, s.spa_capacity - l.total); t := t + interval '15 minutes'; end loop;
    if f < g and not coalesce((p->>'force')::boolean,false) then raise exception 'Za mało miejsc w strefie (wolne: %). Zaznacz „ponad limit”, jeśli na pewno.', greatest(f,0); end if;
  end if;
  loop
    c := upper(substr(translate(encode(gen_random_bytes(8),'base64'),'+/=0O1IL','XYZABCDE'),1,6));
    exit when not exists(select 1 from bookings where code = c);
  end loop;
  insert into bookings(code,kind,service_code,session_id,starts_at,ends_at,guests,name,phone,email,note,source,status)
  values (c, case when p->>'kind'='class' then 'class' else 'spa' end, sv.code, cs.id, st, en, g,
          btrim(p->>'name'), coalesce(_norm_phone(p->>'phone'),'brak (hotel)'),
          coalesce(nullif(lower(btrim(p->>'email')),''),'brak@spaodnova.pl'), left(coalesce(p->>'note',''),300),
          coalesce(nullif(p->>'source',''),'recepcja'), coalesce(nullif(p->>'status',''),'confirmed'))
  returning * into b;
  return to_jsonb(b) - 'cancel_token';
end $$;

-- obłożenie dnia dla recepcji (co 15 min)
create or replace function public.staff_day_load(p_day date) returns table(t text, total int, online int, pool int, classes int)
language plpgsql stable security definer set search_path = public as $$
declare s settings; x timestamptz; l record; p record;
begin
  if not is_staff() then raise exception 'Brak uprawnień.'; end if;
  select * into s from settings;
  x := _local(p_day, s.open_time);
  while x < _local(p_day, s.close_time) loop
    select * into l from _spa_load(x); select * into p from _pool_at(x);
    t := to_char(x at time zone 'Europe/Warsaw','HH24:MI'); total := l.total; online := l.online; pool := case when p.closed then 0 else p.pool end; classes := _class_load(x);
    return next; x := x + interval '15 minutes';
  end loop;
end $$;

-- RODO: anonimizacja danych starszych niż 12 miesięcy (uruchamiana z panelu lub harmonogramu)
create or replace function public.anonymize_old(p_months int default 12) returns int
language plpgsql volatile security definer set search_path = public as $$
declare n int;
begin
  if not is_staff() and current_user not in ('postgres','service_role') then raise exception 'Brak uprawnień.'; end if;
  update bookings set name = 'Zanonimizowano', phone = '0000000', email = 'anonim@spaodnova.pl', note = ''
   where ends_at < now() - make_interval(months => p_months) and email <> 'anonim@spaodnova.pl';
  get diagnostics n = row_count; return n;
end $$;

-- ============ BEZPIECZEŃSTWO (RLS) ============
alter table public.settings        enable row level security;
alter table public.services        enable row level security;
alter table public.class_sessions  enable row level security;
alter table public.pool_overrides  enable row level security;
alter table public.bookings        enable row level security;
alter table public.staff           enable row level security;

-- tylko personel czyta/zmienia tabele; klienci korzystają wyłącznie z funkcji powyżej
create policy staff_all on public.settings       for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy staff_all on public.services       for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy staff_all on public.class_sessions for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy staff_all on public.pool_overrides for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy staff_all on public.bookings       for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy staff_self on public.staff         for select to authenticated using (user_id = auth.uid());

revoke all on all functions in schema public from public, anon, authenticated;
grant execute on function public.public_config(), public.spa_availability(date,text), public.class_availability(date,date),
  public.zone_now(), public.create_booking(jsonb), public.get_booking(text,text), public.cancel_booking(text,text) to anon, authenticated;
grant execute on function public.is_staff(), public.staff_create_booking(jsonb), public.staff_day_load(date), public.anonymize_old(int) to authenticated;
