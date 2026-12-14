-- 1) Konto recepcji jako personel (konto musi istnieć w Authentication → Users)
insert into public.staff(user_id, email)
select id, email from auth.users where lower(email) = 'recepcja@spaodnova.pl'
on conflict (user_id) do nothing;

-- 2) get_booking zwraca też czas utworzenia/odwołania (do ochrony wysyłki e-maili)
create or replace function public.get_booking(p_code text, p_token text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('code',b.code,'kind',b.kind,'status',b.status,'starts_at',b.starts_at,'ends_at',b.ends_at,'guests',b.guests,
     'name',b.name,'email',b.email,'phone',b.phone,'note',b.note,
     'what', coalesce(sv.name, cs.title || coalesce(' · ' || nullif(cs.instructor,''),'')),
     'can_cancel', b.status = 'confirmed' and b.starts_at - now() >= make_interval(hours => s.cancel_hours),
     'cancel_hours', s.cancel_hours, 'created_at', b.created_at, 'cancelled_at', b.cancelled_at)
  from bookings b cross join settings s left join services sv on sv.code = b.service_code left join class_sessions cs on cs.id = b.session_id
  where b.code = upper(btrim(p_code)) and b.cancel_token = p_token;
$$;
revoke all on function public.get_booking(text,text) from public;
grant execute on function public.get_booking(text,text) to anon, authenticated;

-- sprawdzenie: powinno zwrócić 1 wiersz z adresem recepcji
select email from public.staff;
