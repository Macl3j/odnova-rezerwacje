-- Poprawka: w Supabase pgcrypto (gen_random_bytes) jest w schemacie "extensions"
alter function public.create_booking(jsonb)       set search_path = public, extensions;
alter function public.staff_create_booking(jsonb) set search_path = public, extensions;
select 'OK – poprawka zastosowana' as wynik;
