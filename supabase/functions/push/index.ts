// 푸시 알림 보내기 (Supabase Edge Function "push")
// 앱이 댓글·기도·공지 같은 일을 한 뒤 이 함수를 부르면, 서버에 쌓인 알림(push_queue)을 Firebase로 보내요.
// 필요한 비밀 값(Supabase > Edge Functions > Secrets): FIREBASE_SERVICE_ACCOUNT (Firebase 서비스 계정 JSON 전체)
// SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY 는 Supabase가 자동으로 넣어 줘요.

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type' };
const b64url = (b: ArrayBuffer | Uint8Array | string) => {
  const bytes = typeof b === 'string' ? new TextEncoder().encode(b) : new Uint8Array(b as ArrayBuffer);
  let s = ''; bytes.forEach((x) => s += String.fromCharCode(x));
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};

let cached: { token: string; exp: number } | null = null;
async function googleToken(sa: { client_email: string; private_key: string }) {
  const now = Math.floor(Date.now() / 1000);
  if (cached && cached.exp > now + 60) return cached.token;
  const head = b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const body = b64url(JSON.stringify({ iss: sa.client_email, scope: 'https://www.googleapis.com/auth/firebase.messaging', aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 3600 }));
  const pem = sa.private_key.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '');
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(head + '.' + body));
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: head + '.' + body + '.' + b64url(sig) }),
  });
  const j = await r.json();
  if (!j.access_token) throw new Error('구글 인증 실패: ' + JSON.stringify(j));
  cached = { token: j.access_token, exp: now + (j.expires_in || 3600) };
  return cached.token;
}

async function rpc(fn: string, args: Record<string, unknown>) {
  const url = Deno.env.get('SUPABASE_URL')!, key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
  const r = await fetch(url + '/rest/v1/rpc/' + fn, { method: 'POST', headers: { apikey: key, Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' }, body: JSON.stringify(args) });
  if (!r.ok) throw new Error(fn + ' 실패: ' + await r.text());
  const t = await r.text(); return t ? JSON.parse(t) : null;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const raw = Deno.env.get('FIREBASE_SERVICE_ACCOUNT');
    if (!raw) return new Response(JSON.stringify({ sent: 0, note: 'FIREBASE_SERVICE_ACCOUNT 비밀 값이 아직 없어요' }), { headers: { ...cors, 'Content-Type': 'application/json' } });
    const sa = JSON.parse(raw);
    const items: { id: number; token: string; platform: string; title: string; body: string; link: string }[] = await rpc('push_claim', { p_limit: 200 }) || [];
    if (!items.length) return new Response(JSON.stringify({ sent: 0 }), { headers: { ...cors, 'Content-Type': 'application/json' } });
    const at = await googleToken(sa), bad: string[] = [];
    let sent = 0;
    await Promise.all(items.map(async (m) => {
      const r = await fetch('https://fcm.googleapis.com/v1/projects/' + sa.project_id + '/messages:send', {
        method: 'POST', headers: { Authorization: 'Bearer ' + at, 'Content-Type': 'application/json' },
        body: JSON.stringify({ message: {
          token: m.token,
          notification: { title: m.title, body: m.body },
          data: { link: m.link || '' },
          android: { priority: 'high', notification: { channel_id: 'pray', icon: 'ic_stat_notify', color: '#16244F' } },
          apns: { payload: { aps: { sound: 'default' } } },
        } }),
      });
      if (r.ok) { sent++; return; }
      const t = await r.text();
      if (r.status === 404 || /UNREGISTERED|INVALID_ARGUMENT/.test(t)) bad.push(m.token);
    }));
    if (bad.length) await rpc('push_drop_tokens', { p_tokens: bad });
    return new Response(JSON.stringify({ sent, dropped: bad.length }), { headers: { ...cors, 'Content-Type': 'application/json' } });
  } catch (e) {
    return new Response(JSON.stringify({ error: String(e && (e as Error).message || e) }), { status: 500, headers: { ...cors, 'Content-Type': 'application/json' } });
  }
});
