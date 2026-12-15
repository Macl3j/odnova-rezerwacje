// Wysyłka e-maili: potwierdzenie i odwołanie rezerwacji (klient + kopia do recepcji).
// Hasło SMTP ustawia właściciel w Vercel → Settings → Environment Variables (SMTP_PASS).
import nodemailer from 'nodemailer';

const SUPABASE_URL = process.env.SUPABASE_URL || 'https://nnipwvkbalksesipfjbk.supabase.co';
const SUPABASE_KEY = process.env.SUPABASE_KEY || 'sb_publishable_PE1c3jDZitz_jW-21LK6cA_m3cNvKW4';
const RECEPCJA = process.env.RECEPCJA_EMAIL || 'recepcja@spaodnova.pl';
const SITE = process.env.SITE_URL || 'https://rezerwacje.spaodnova.pl';
const TZ = 'Europe/Warsaw';

const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const fmt = (d, o) => new Intl.DateTimeFormat('pl-PL', { timeZone: TZ, ...o }).format(new Date(d));

async function getBooking(code, token) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/get_booking`, {
    method: 'POST',
    headers: { apikey: SUPABASE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ p_code: code, p_token: token })
  });
  if (!r.ok) return null;
  return r.json();
}

function ics(b) {
  const f = d => new Date(d).toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '');
  return ['BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//odnova//rezerwacje//PL', 'METHOD:PUBLISH', 'BEGIN:VEVENT',
    `UID:${b.code}@spaodnova.pl`, `DTSTAMP:${f(new Date())}`, `DTSTART:${f(b.starts_at)}`, `DTEND:${f(b.ends_at)}`,
    `SUMMARY:odnova – ${b.what}`, 'LOCATION:odnova SPA\\, Rynek 25 (wejście od ul. Grunwaldzkiej)\\, 63-900 Rawicz',
    `DESCRIPTION:Kod rezerwacji: ${b.code}`, 'END:VEVENT', 'END:VCALENDAR'].join('\r\n');
}

function html(b, link, cancelled) {
  const when = `${fmt(b.starts_at, { weekday: 'long', day: 'numeric', month: 'long' })}, ${fmt(b.starts_at, { hour: '2-digit', minute: '2-digit' })}–${fmt(b.ends_at, { hour: '2-digit', minute: '2-digit' })}`;
  return `<!doctype html><html lang="pl"><body style="margin:0;background:#f8f4ef;font-family:Arial,Helvetica,sans-serif;color:#2b231e">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="560" cellpadding="0" cellspacing="0" style="max-width:560px;background:#fffdf9;border:1px solid #e2d6ca;border-radius:16px">
<tr><td style="padding:28px 28px 8px"><img src="${SITE}/odnova-logo.png" alt="odnova" width="150" style="display:block"></td></tr>
<tr><td style="padding:8px 28px 0"><h1 style="font-family:Georgia,serif;font-weight:400;font-size:28px;margin:8px 0">${cancelled ? 'Rezerwacja odwołana' : 'Rezerwacja potwierdzona'}</h1>
<p style="color:#6b6159;margin:0 0 18px">${cancelled ? 'Odwołaliśmy Twoją rezerwację. Do zobaczenia innym razem!' : `Dzień dobry ${esc(b.name.split(' ')[0])}, czekamy na Ciebie w odnova.`}</p></td></tr>
<tr><td style="padding:0 28px"><table role="presentation" width="100%" style="background:#efe5da;border-radius:12px"><tr><td style="padding:16px 18px;font-size:15px;line-height:1.7">
<b>Kod:</b> <span style="font-size:20px;letter-spacing:3px">${esc(b.code)}</span><br><b>Co:</b> ${esc(b.what)}<br><b>Kiedy:</b> ${when}<br><b>Osoby:</b> ${b.guests}
</td></tr></table></td></tr>
${cancelled ? '' : `<tr><td style="padding:18px 28px 0;font-size:15px;line-height:1.6;color:#2b231e">
Płatność na miejscu, w recepcji. Przyjdź 10 minut wcześniej. Ręcznik odnova i woda są w cenie wejścia.<br>
Bezpłatnie odwołasz rezerwację do ${b.cancel_hours} h przed wizytą:<br>
<a href="${link}" style="display:inline-block;margin-top:12px;background:#7a6352;color:#fffaf4;text-decoration:none;padding:12px 20px;border-radius:999px">Zarządzaj rezerwacją</a></td></tr>`}
<tr><td style="padding:22px 28px 28px;font-size:13px;color:#6b6159;line-height:1.6">odnova – SPA i studio ruchu · Rynek 25, wejście od ul. Grunwaldzkiej, 63-900 Rawicz · ${RECEPCJA}<br>
ODNOVA sp. z o.o., KRS 0001281586, NIP 6991980220. Dane przetwarzamy w celu obsługi rezerwacji – szczegóły w polityce prywatności na spaodnova.pl.</td></tr>
</table></td></tr></table></body></html>`;
}

export default async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ sent: false });
  try {
    const { code, token, event } = typeof req.body === 'string' ? JSON.parse(req.body) : (req.body || {});
    if (!code || !token) return res.status(400).json({ sent: false });
    const b = await getBooking(String(code), String(token));
    if (!b) return res.status(404).json({ sent: false });
    const cancelled = event === 'cancelled';
    // wysyłamy tylko tuż po utworzeniu/odwołaniu – link nie posłuży do zasypywania skrzynki
    const ref = cancelled ? b.cancelled_at : b.created_at;
    if ((cancelled && b.status !== 'cancelled') || !ref || Date.now() - new Date(ref).getTime() > 15 * 60 * 1000)
      { console.log('notify skipped (expired)', b.code); return res.status(200).json({ sent: false, reason: 'expired' }); }
    if (!process.env.SMTP_PASS) { console.log('notify skipped (no SMTP_PASS)'); return res.status(200).json({ sent: false, reason: 'smtp-not-configured' }); }

    const tr = nodemailer.createTransport({
      host: process.env.SMTP_HOST || 's68.cyber-folks.pl',
      port: Number(process.env.SMTP_PORT || 465),
      secure: Number(process.env.SMTP_PORT || 465) === 465,
      auth: { user: process.env.SMTP_USER || RECEPCJA, pass: process.env.SMTP_PASS }
    });
    const link = `${SITE}/anuluj.html?c=${encodeURIComponent(b.code)}&t=${encodeURIComponent(token)}`;
    const from = process.env.MAIL_FROM || `odnova SPA <${RECEPCJA}>`;
    const when = `${fmt(b.starts_at, { day: 'numeric', month: 'numeric' })} ${fmt(b.starts_at, { hour: '2-digit', minute: '2-digit' })}`;
    await tr.sendMail({
      from, to: b.email, replyTo: RECEPCJA,
      subject: cancelled ? `Rezerwacja ${b.code} odwołana – odnova` : `Rezerwacja ${b.code} potwierdzona – ${when}`,
      html: html(b, link, cancelled),
      text: `${cancelled ? 'Rezerwacja odwołana' : 'Rezerwacja potwierdzona'}\nKod: ${b.code}\n${b.what}\n${when}, osoby: ${b.guests}\n${cancelled ? '' : 'Zarządzanie i odwołanie: ' + link}`,
      attachments: cancelled ? [] : [{ filename: 'odnova-rezerwacja.ics', content: ics(b), contentType: 'text/calendar; charset=utf-8' }]
    });
    await tr.sendMail({
      from, to: RECEPCJA,
      subject: `${cancelled ? 'ODWOŁANA' : 'Nowa'} rezerwacja online ${b.code}: ${when}, ${b.guests} os.`,
      text: `${b.what}\n${when}, osoby: ${b.guests}\n${b.name}, tel. ${b.phone}, ${b.email}\n${b.note ? 'Uwagi: ' + b.note : ''}\nPanel: ${SITE}/recepcja.html`
    }).catch(() => {});
    console.log('notify sent', b.code, cancelled ? 'cancelled' : 'confirmed');
    return res.status(200).json({ sent: true });
  } catch (e) {
    console.error('notify error', e && e.message);
    return res.status(200).json({ sent: false, reason: 'error' });
  }
}
