-- Zaostrzona weryfikacja danych kontaktowych (telefon, e-mail, imię i nazwisko)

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

alter function public.create_booking(jsonb)       set search_path = public, extensions;
alter function public.staff_create_booking(jsonb) set search_path = public, extensions;
revoke all on function public._norm_phone(text), public._valid_email(text) from public, anon, authenticated;
revoke all on function public.create_booking(jsonb), public.staff_create_booking(jsonb) from public;
grant execute on function public.create_booking(jsonb) to anon, authenticated;
grant execute on function public.staff_create_booking(jsonb) to authenticated;
select 'OK – weryfikacja danych zaktualizowana' as wynik;
