// Zakładanie kont personelu i reset hasła z poziomu panelu.
// Wymaga zmiennej SUPABASE_SECRET_KEY (Supabase → Project Settings → API Keys → secret key), ustawianej przez właściciela w Vercel.
import nodemailer from 'nodemailer';
import { createClient } from '@supabase/supabase-js';

const URL_ = process.env.SUPABASE_URL || 'https://nnipwvkbalksesipfjbk.supabase.co';
const PUB = process.env.SUPABASE_KEY || 'sb_publishable_PE1c3jDZitz_jW-21LK6cA_m3cNvKW4';
const SECRET = process.env.SUPABASE_SECRET_KEY || process.env.SUPABASE_SERVICE_ROLE_KEY;
const SITE = process.env.SITE_URL || 'https://odnova-rezerwacje.vercel.app';
const RECEPCJA = process.env.RECEPCJA_EMAIL || 'recepcja@spaodnova.pl';
const ROLES = { admin: 'administrator', recepcja: 'recepcja', instruktor: 'instruktor' };
const emailOk = e => /^[^@\s]+@[^@\s]+\.[a-z]{2,}$/i.test(e || '');
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

function mailer() {
  return nodemailer.createTransport({
    host: process.env.SMTP_HOST || 's68.cyber-folks.pl', port: Number(process.env.SMTP_PORT || 465),
    secure: Number(process.env.SMTP_PORT || 465) === 465,
    auth: { user: process.env.SMTP_USER || RECEPCJA, pass: process.env.SMTP_PASS }
  });
}
function html(title, intro, link, btn) {
  return `<!doctype html><html lang="pl"><body style="margin:0;background:#f8f4ef;font-family:Arial,Helvetica,sans-serif;color:#2b231e">
<table role="presentation" width="100%"><tr><td align="center" style="padding:28px 12px"><table role="presentation" width="540" style="max-width:540px;background:#fffdf9;border:1px solid #e2d6ca;border-radius:16px">
<tr><td style="padding:28px"><img src="${SITE}/odnova-logo.png" alt="odnova" width="140" style="display:block;margin-bottom:18px">
<h1 style="font-family:Georgia,serif;font-weight:400;font-size:26px;margin:0 0 10px">${title}</h1><p style="font-size:15px;line-height:1.6;margin:0 0 18px">${intro}</p>
<a href="${link}" style="display:inline-block;background:#7a6352;color:#fffaf4;text-decoration:none;padding:12px 22px;border-radius:999px">${btn}</a>
<p style="font-size:13px;color:#6b6159;line-height:1.6;margin:20px 0 0">Link jest jednorazowy i ważny przez ograniczony czas. Jeśli to nie Ty, zignoruj tę wiadomość.<br>Panel: ${SITE}/recepcja.html</p>
</td></tr></table></td></tr></table></body></html>`;
}

export default async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ ok: false });
  if (!SECRET) return res.status(200).json({ ok: false, error: 'Brak klucza SUPABASE_SECRET_KEY w ustawieniach Vercel – konta zakładaj na razie w Supabase.' });
  const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body || {});
  const action = body.action;
  const email = String(body.email || '').trim().toLowerCase();
  if (!emailOk(email)) return res.status(400).json({ ok: false, error: 'Podaj poprawny adres e-mail.' });
  const admin = createClient(URL_, SECRET, { auth: { persistSession: false, autoRefreshToken: false } });
  const redirectTo = `${SITE}/recepcja.html`;

  try {
    // ---- „Nie pamiętam hasła” – tylko dla osób z personelu; odpowiedź zawsze taka sama (bez zdradzania, czy konto istnieje)
    if (action === 'forgot') {
      const { data: st } = await admin.from('staff').select('user_id,display_name').eq('email', email).maybeSingle();
      if (st) {
        const { data, error } = await admin.auth.admin.generateLink({ type: 'recovery', email, options: { redirectTo } });
        if (!error && process.env.SMTP_PASS) {
          await mailer().sendMail({ from: `odnova – panel <${RECEPCJA}>`, to: email, subject: 'Ustaw nowe hasło do panelu odnova',
            html: html('Nowe hasło do panelu', `Dzień dobry${st.display_name ? ' ' + esc(st.display_name.split(' ')[0]) : ''}, kliknij przycisk, aby ustawić nowe hasło do panelu rezerwacji odnova.`, data.properties.action_link, 'Ustaw nowe hasło') });
          console.log('staff forgot sent', email);
        } else if (error) console.error('staff forgot error', error.message);
      }
      return res.status(200).json({ ok: true });
    }

    // ---- pozostałe akcje tylko dla administratora (sprawdzamy token zalogowanej osoby)
    const token = (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    if (!token) return res.status(401).json({ ok: false, error: 'Zaloguj się ponownie.' });
    const asUser = createClient(URL_, PUB, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false } });
    const { data: isAdmin, error: e1 } = await asUser.rpc('is_admin');
    if (e1 || !isAdmin) return res.status(403).json({ ok: false, error: 'Tylko administrator może zapraszać personel.' });

    if (action === 'invite') {
      const role = String(body.role || '');
      const name = String(body.name || '').trim().slice(0, 80);
      if (!ROLES[role]) return res.status(400).json({ ok: false, error: 'Wybierz rolę.' });
      if (name.length < 3) return res.status(400).json({ ok: false, error: 'Podaj imię i nazwisko.' });
      // nowe konto → link „invite”; istniejące konto → link „recovery” (ustawienie hasła)
      let { data, error } = await admin.auth.admin.generateLink({ type: 'invite', email, options: { redirectTo, data: { name } } });
      let existing = false;
      if (error) {
        ({ data, error } = await admin.auth.admin.generateLink({ type: 'recovery', email, options: { redirectTo } }));
        existing = true;
      }
      if (error) return res.status(400).json({ ok: false, error: 'Nie udało się utworzyć konta: ' + error.message });
      const userId = data.user.id;
      const { error: e2 } = await admin.from('staff').upsert({ user_id: userId, email, role, display_name: name }, { onConflict: 'user_id' });
      if (e2) return res.status(400).json({ ok: false, error: 'Konto jest, ale nie udało się nadać roli: ' + e2.message });
      let sent = false;
      if (process.env.SMTP_PASS) {
        await mailer().sendMail({ from: `odnova – panel <${RECEPCJA}>`, to: email, replyTo: RECEPCJA,
          subject: 'Zaproszenie do panelu odnova',
          html: html('Witaj w zespole odnova!', `Dzień dobry ${esc(name.split(' ')[0])}, masz dostęp do panelu rezerwacji odnova jako <b>${ROLES[role]}</b>. Kliknij przycisk, ustaw swoje hasło i gotowe. Logujesz się adresem ${esc(email)}.`, data.properties.action_link, 'Ustaw hasło i zaloguj się') });
        sent = true;
      }
      console.log('staff invite', email, role, existing ? 'existing' : 'new', sent ? 'mail sent' : 'no mail');
      return res.status(200).json({ ok: true, existing, sent, link: sent ? undefined : data.properties.action_link });
    }
    return res.status(400).json({ ok: false, error: 'Nieznana akcja.' });
  } catch (e) {
    console.error('staff error', e && e.message);
    return res.status(500).json({ ok: false, error: 'Błąd serwera. Spróbuj ponownie.' });
  }
}
