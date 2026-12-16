-- odnova: baza klientów (automatyczna) + role personelu (admin / recepcja / instruktor)

-- ============ ROLE PERSONELU ============
alter table public.staff add column if not exists role text not null default 'recepcja';
alter table public.staff add column if not exists display_name text not null default '';
alter table public.staff drop constraint if exists staff_role_check;
alter table public.staff add constraint staff_role_check check (role in ('admin','recepcja','instruktor'));
update public.staff set role = 'admin' where lower(email) = 'recepcja@spaodnova.pl';

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from staff where user_id = auth.uid();
$$;
-- recepcja i administrator = pełny panel; instruktor NIE jest „staff”
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from staff where user_id = auth.uid() and role in ('admin','recepcja'));
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from staff where user_id = auth.uid() and role = 'admin');
$$;
create or replace function public.is_instructor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from staff where user_id = auth.uid() and role = 'instruktor');
$$;

-- prowadząca przypisana do zajęć
alter table public.class_sessions add column if not exists instructor_id uuid references public.staff(user_id) on delete set null;
create index if not exists class_sessions_instructor_idx on public.class_sessions(instructor_id);

-- ============ BAZA KLIENTÓW ============
create table if not exists public.customers (
  id              uuid primary key default gen_random_uuid(),
  phone           text not null unique,
  email           text not null default '',
  name            text not null default '',
  klub            boolean not null default false,
  klub_joined_at  timestamptz,
  notes           text not null default '' check (char_length(notes) <= 1000),
  created_at      timestamptz not null default now(),
  last_booking_at timestamptz not null default now()
);
create index if not exists customers_email_idx on public.customers(lower(email));
create index if not exists customers_name_idx on public.customers(lower(name));

alter table public.bookings add column if not exists customer_id uuid references public.customers(id) on delete set null;
alter table public.bookings add column if not exists amount numeric(8,2);
alter table public.bookings add column if not exists klub_optin boolean not null default false;
create index if not exists bookings_customer_idx on public.bookings(customer_id);
alter table public.bookings drop constraint if exists bookings_source_check;
alter table public.bookings add constraint bookings_source_check check (source in ('online','recepcja','hotel','telefon','instruktor'));

-- progi i mnożniki Klubu (zgodnie z regulaminem Klubu odnova)
alter table public.settings add column if not exists klub_zloty_od numeric(10,2) not null default 1500;
alter table public.settings add column if not exists klub_platyna_od numeric(10,2) not null default 4000;

-- karta klienta zakładana/aktualizowana przy każdej rezerwacji (po numerze telefonu)
create or replace function public._booking_customer() returns trigger
language plpgsql security definer set search_path = public as $$
declare cid uuid;
begin
  if new.phone ~ '^\+[1-9][0-9]{7,14}$' and new.name <> 'Zanonimizowano' then
    insert into customers(phone, email, name, klub, klub_joined_at, last_booking_at)
    values (new.phone,
            case when new.email in ('brak@spaodnova.pl','anonim@spaodnova.pl') then '' else new.email end,
            new.name, new.klub_optin, case when new.klub_optin then now() end, now())
    on conflict (phone) do update set
      name  = excluded.name,
      email = coalesce(nullif(excluded.email,''), customers.email),
      klub  = customers.klub or excluded.klub,
      klub_joined_at = coalesce(customers.klub_joined_at, excluded.klub_joined_at),
      last_booking_at = now()
    returning id into cid;
    new.customer_id := cid;
  end if;
  return new;
end $$;
drop trigger if exists bookings_customer on public.bookings;
create trigger bookings_customer before insert on public.bookings for each row execute function public._booking_customer();

-- kwota wizyty wpisywana automatycznie przy „przyszedł” (cena z cennika: HH lub standard); hotel = bez kwoty
create or replace function public._booking_amount() returns trigger
language plpgsql security definer set search_path = public as $$
declare s settings; sv services; cs class_sessions; hh boolean; unit numeric; t timestamp;
begin
  if new.status = 'arrived' and (old.status is distinct from 'arrived') and new.amount is null and new.source <> 'hotel' then
    select * into s from settings;
    t := new.starts_at at time zone 'Europe/Warsaw';
    hh := extract(isodow from t)::int = any(s.hh_days) and t::time >= s.hh_from and t::time < s.hh_to;
    if new.kind = 'spa' then
      select * into sv from services where code = new.service_code;
      unit := case when hh and sv.price_hh is not null then sv.price_hh else sv.price_std end;
      new.amount := unit * new.guests / greatest(coalesce(sv.persons,1),1);
    else
      select * into cs from class_sessions where id = new.session_id;
      unit := case when hh and cs.price_hh is not null then cs.price_hh else cs.price_std end;
      new.amount := unit * new.guests;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists bookings_amount on public.bookings;
create trigger bookings_amount before update on public.bookings for each row execute function public._booking_amount();
drop trigger if exists bookings_amount_ins on public.bookings;
create or replace function public._booking_amount_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare s settings; sv services; cs class_sessions; hh boolean; unit numeric; t timestamp;
begin
  if new.amount is null and new.source <> 'hotel' then
    select * into s from settings;
    t := new.starts_at at time zone 'Europe/Warsaw';
    hh := extract(isodow from t)::int = any(s.hh_days) and t::time >= s.hh_from and t::time < s.hh_to;
    if new.kind = 'spa' then
      select * into sv from services where code = new.service_code;
      new.amount := (case when hh and sv.price_hh is not null then sv.price_hh else sv.price_std end) * new.guests / greatest(coalesce(sv.persons,1),1);
    else
      select * into cs from class_sessions where id = new.session_id;
      new.amount := (case when hh and cs.price_hh is not null then cs.price_hh else cs.price_std end) * new.guests;
    end if;
  end if;
  return new;
end $$;
create trigger bookings_amount_ins before insert on public.bookings for each row when (new.status = 'arrived') execute function public._booking_amount_ins();

-- uzupełnienie kart dla rezerwacji, które już są w bazie
insert into public.customers(phone, email, name, created_at, last_booking_at)
select distinct on (phone) phone, email, name, created_at, created_at
from public.bookings
where phone ~ '^\+[1-9][0-9]{7,14}$' and name <> 'Zanonimizowano' and name not like 'TEST %'
order by phone, created_at desc
on conflict (phone) do nothing;
update public.bookings b set customer_id = c.id from public.customers c where b.customer_id is null and c.phone = b.phone;

-- statystyki klienta (widok z prawami odczytującego: widzi tylko personel)
create or replace view public.customer_stats with (security_invoker = on) as
select c.*,
  count(b.id) filter (where b.status = 'arrived')                                              as visits,
  count(b.id) filter (where b.status = 'no_show')                                              as no_shows,
  count(b.id) filter (where b.status = 'confirmed' and b.starts_at > now())                     as upcoming,
  max(b.starts_at) filter (where b.status = 'arrived')                                         as last_visit,
  coalesce(sum(b.amount) filter (where b.status = 'arrived'), 0)                               as spent_total,
  coalesce(sum(b.amount) filter (where b.status = 'arrived' and b.starts_at > now() - interval '12 months'), 0) as spent_12m
from public.customers c left join public.bookings b on b.customer_id = c.id
group by c.id;

-- ============ REZERWACJA ONLINE: zgoda na Klub ============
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

  insert into bookings(code,kind,service_code,session_id,starts_at,ends_at,guests,name,phone,email,note,source,consent_at,klub_optin)
  values (c, case when p->>'kind' = 'class' then 'class' else 'spa' end, sv.code, cs.id, st, en, g,
          v_name, v_phone, v_email, left(coalesce(p->>'note',''),300), 'online', now(), coalesce((p->>'klub')::boolean,false))
  returning * into b;

  return jsonb_build_object('code', b.code, 'token', b.cancel_token, 'starts_at', b.starts_at, 'ends_at', b.ends_at, 'guests', b.guests);
end $$;

-- ============ RECEPCJA: rezerwacja z przypisaniem źródła ============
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

-- ============ INSTRUKTOR: tylko własne zajęcia ============
create or replace function public.instructor_add_booking(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare cs class_sessions; f int; g int; c text; b bookings; v_phone text; v_email text;
begin
  select * into cs from class_sessions where id = (p->>'session_id')::uuid;
  if cs.id is null or (cs.instructor_id is distinct from auth.uid() and not is_staff()) then raise exception 'To nie są Twoje zajęcia.'; end if;
  if btrim(coalesce(p->>'name','')) !~ '[[:alpha:]].*[[:alpha:]]' then raise exception 'Podaj imię i nazwisko uczestnika.'; end if;
  v_phone := _norm_phone(p->>'phone');
  if v_phone is null then raise exception 'Podaj poprawny numer telefonu uczestnika.'; end if;
  v_email := lower(btrim(coalesce(p->>'email','')));
  if v_email <> '' and not _valid_email(v_email) then raise exception 'Adres e-mail jest niepoprawny – popraw go lub zostaw puste.'; end if;
  g := greatest(coalesce((p->>'guests')::int,1),1);
  perform pg_advisory_xact_lock(hashtext('odnova-booking'));
  select greatest(cs.capacity - coalesce(sum(guests),0),0) into f from bookings where session_id = cs.id and status in ('confirmed','arrived');
  if f < g then raise exception 'Brak wolnych miejsc (wolne: %).', f; end if;
  loop
    c := upper(substr(translate(encode(gen_random_bytes(8),'base64'),'+/=0O1IL','XYZABCDE'),1,6));
    exit when not exists(select 1 from bookings where code = c);
  end loop;
  insert into bookings(code,kind,session_id,starts_at,ends_at,guests,name,phone,email,note,source,status)
  values (c,'class',cs.id,cs.starts_at,cs.starts_at + make_interval(mins => cs.minutes),g,
          regexp_replace(btrim(p->>'name'),'\s+',' ','g'), v_phone, coalesce(nullif(v_email,''),'brak@spaodnova.pl'),
          left(coalesce(p->>'note',''),300), 'instruktor', 'confirmed')
  returning * into b;
  return jsonb_build_object('code', b.code);
end $$;

create or replace function public.instructor_set_status(p_booking uuid, p_status text) returns void
language plpgsql volatile security definer set search_path = public as $$
declare b bookings;
begin
  if p_status not in ('confirmed','arrived','no_show','cancelled') then raise exception 'Nieznany status.'; end if;
  select bk.* into b from bookings bk join class_sessions c on c.id = bk.session_id
   where bk.id = p_booking and (c.instructor_id = auth.uid() or is_staff());
  if b.id is null then raise exception 'To nie jest zapis na Twoje zajęcia.'; end if;
  update bookings set status = p_status, cancelled_at = case when p_status = 'cancelled' then now() else null end where id = b.id;
end $$;

-- ============ ADMIN: zarządzanie personelem (konto musi istnieć w Authentication → Users) ============
create or replace function public.admin_set_staff(p_email text, p_role text, p_name text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare u uuid;
begin
  if not is_admin() then raise exception 'Tylko administrator może zmieniać personel.'; end if;
  if p_role not in ('admin','recepcja','instruktor') then raise exception 'Nieznana rola.'; end if;
  select id into u from auth.users where lower(email) = lower(btrim(p_email));
  if u is null then raise exception 'Nie ma konta % – najpierw załóż je w Supabase: Authentication → Users → Add user.', p_email; end if;
  if u = auth.uid() and p_role <> 'admin' then raise exception 'Nie możesz odebrać sobie roli administratora.'; end if;
  insert into staff(user_id,email,role,display_name) values (u, lower(btrim(p_email)), p_role, btrim(coalesce(p_name,'')))
  on conflict (user_id) do update set role = excluded.role, display_name = excluded.display_name, email = excluded.email;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_remove_staff(p_user uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Tylko administrator może zmieniać personel.'; end if;
  if p_user = auth.uid() then raise exception 'Nie możesz usunąć własnego konta.'; end if;
  update class_sessions set instructor_id = null where instructor_id = p_user;
  delete from staff where user_id = p_user;
end $$;

-- RODO: anonimizacja obejmuje też karty klientów bez wizyt od 12 mies. (poza członkami Klubu)
create or replace function public.anonymize_old(p_months int default 12) returns int
language plpgsql volatile security definer set search_path = public as $$
declare n int; k int;
begin
  if not is_staff() and current_user not in ('postgres','service_role') then raise exception 'Brak uprawnień.'; end if;
  update bookings set name = 'Zanonimizowano', phone = '0000000', email = 'anonim@spaodnova.pl', note = ''
   where ends_at < now() - make_interval(months => p_months) and email <> 'anonim@spaodnova.pl'
     and (customer_id is null or customer_id not in (select id from customers where klub));
  get diagnostics n = row_count;
  delete from customers c where not c.klub and c.last_booking_at < now() - make_interval(months => p_months)
     and not exists (select 1 from bookings b where b.customer_id = c.id and b.ends_at >= now() - make_interval(months => p_months));
  get diagnostics k = row_count;
  return n + k;
end $$;

-- ============ BEZPIECZEŃSTWO ============
alter table public.customers enable row level security;
drop policy if exists staff_all on public.customers;
create policy staff_all on public.customers for all to authenticated using (public.is_staff()) with check (public.is_staff());

-- instruktor widzi tylko swoje zajęcia i zapisy na nie (bez bazy klientów)
drop policy if exists instr_sessions on public.class_sessions;
create policy instr_sessions on public.class_sessions for select to authenticated using (instructor_id = auth.uid());
drop policy if exists instr_bookings on public.bookings;
create policy instr_bookings on public.bookings for select to authenticated
  using (session_id in (select id from public.class_sessions where instructor_id = auth.uid()));
-- personel widzi listę personelu (do przypisywania prowadzących), admin zarządza
drop policy if exists staff_list on public.staff;
create policy staff_list on public.staff for select to authenticated using (public.is_staff());

revoke all on function public._booking_customer(), public._booking_amount(), public._booking_amount_ins() from public, anon, authenticated;
revoke all on function public.my_role(), public.is_admin(), public.is_instructor(), public.instructor_add_booking(jsonb), public.instructor_set_status(uuid,text),
  public.admin_set_staff(text,text,text), public.admin_remove_staff(uuid), public.create_booking(jsonb), public.staff_create_booking(jsonb), public.anonymize_old(int) from public, anon;
grant execute on function public.create_booking(jsonb) to anon, authenticated;
grant execute on function public.my_role(), public.is_admin(), public.is_instructor(), public.instructor_add_booking(jsonb), public.instructor_set_status(uuid,text),
  public.admin_set_staff(text,text,text), public.admin_remove_staff(uuid), public.staff_create_booking(jsonb), public.anonymize_old(int) to authenticated;
grant select on public.customer_stats to authenticated;
revoke all on public.customer_stats from anon;

select 'OK – baza klientów i role personelu' as wynik, (select count(*) from public.customers) as klientow, (select string_agg(email||' = '||role, ', ') from public.staff) as personel;
