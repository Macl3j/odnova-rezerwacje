# odnova – rezerwacje online

System rezerwacji strefy SPA i zajęć dla **odnova – SPA i studio ruchu** (Rynek 25, Rawicz).

- **Baza:** Supabase (Postgres) – `supabase/migrations/*.sql`. Cała logika liczenia miejsc jest w funkcjach SQL
  (`spa_availability`, `class_availability`, `create_booking`, `cancel_booking`, `zone_now`), z blokadą przed nadkompletem.
- **Strona:** statyczne pliki w `public/` (Vercel): `index.html` – rezerwacja, `anuluj.html` – zarządzanie/odwołanie,
  `recepcja.html` – panel recepcji (logowanie Supabase Auth).
- **E-maile:** `api/notify.js` (Vercel Function, SMTP cyber_Folks).

## Zasady
- Bez płatności online, płatność na miejscu.
- Pula online, limit strefy, szafki, godziny, Happy Hour i ceny ustawia recepcja w panelu.
- Bezpłatne odwołanie online do 24 h przed wizytą (ustawialne).
- Rezerwacje recepcji / telefoniczne / hotelowe nie zużywają puli online, liczą się do limitu strefy.

## Zmienne środowiskowe (Vercel)
| Klucz | Opis |
|---|---|
| `SMTP_PASS` | hasło skrzynki recepcja@spaodnova.pl (ustawia właściciel) |
| `SMTP_HOST` | domyślnie `s68.cyber-folks.pl` |
| `SMTP_PORT` | domyślnie `465` |
| `SMTP_USER` | domyślnie `recepcja@spaodnova.pl` |
| `SITE_URL` | adres aplikacji, np. `https://rezerwacje.spaodnova.pl` |

## Wdrożenie bazy
SQL Editor w Supabase → wklej po kolei pliki z `supabase/migrations` → Run.
